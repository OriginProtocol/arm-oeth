#!/usr/bin/env python3
"""Unit tests for scripts/check_repo.py."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import check_repo


class CheckRepoTests(unittest.TestCase):
    def test_real_repo_code_checks_pass(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent
        errors = check_repo.run_all_checks(repo_root, include_docs=False)
        self.assertEqual(errors, [])

    def test_catches_unsorted_deployment_types(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dt = root / "script/deploy/helpers/DeploymentTypes.sol"
            dt.parent.mkdir(parents=True)
            dt.write_text(
                """
                struct Execution {
                    uint256 proposalId;
                    string name;
                    uint256 tsDeployment;
                    uint256 tsGovernance;
                }
                struct Contract {
                    address implementation;
                    string name;
                }
                struct Root {
                    Contract[] contracts;
                    Execution[] executions;
                }
                """,
                encoding="utf-8",
            )
            errors = check_repo.check_deployment_types_alpha(root)
            self.assertEqual(len(errors), 1)
            self.assertIn("Execution", errors[0])

    def test_catches_deploy_script_naming_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root / "script/deploy/mainnet/099_UpgradeFoo.s.sol"
            p.parent.mkdir(parents=True)
            p.write_text(
                'contract $099_WrongName is AbstractDeployScript("099_UpgradeFoo") {}\n',
                encoding="utf-8",
            )
            errors = check_repo.check_deploy_script_naming(root)
            self.assertEqual(len(errors), 1)
            self.assertIn("3-way naming mismatch", errors[0])

    def test_accepts_valid_deploy_script_naming(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root / "script/deploy/mainnet/099_UpgradeFoo.s.sol"
            p.parent.mkdir(parents=True)
            p.write_text(
                'contract $099_UpgradeFoo is AbstractDeployScript("099_UpgradeFoo") {}\n',
                encoding="utf-8",
            )
            self.assertEqual(check_repo.check_deploy_script_naming(root), [])

    def test_catches_uninitialized_proxy_in_deploy_script(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root / "script/deploy/mainnet/099_DeployBadProxy.s.sol"
            p.parent.mkdir(parents=True)
            p.write_text(
                'contract $099_DeployBadProxy is AbstractDeployScript("099_DeployBadProxy") {\n'
                "    function _execute() internal override { Proxy p = new Proxy(); }\n"
                "}\n",
                encoding="utf-8",
            )
            errors = check_repo.check_deploy_script_naming(root)
            self.assertEqual(len(errors), 1)
            self.assertIn("without calling `.initialize(...)`", errors[0])

    def test_catches_invalid_deployment_json_sentinel(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root / "build/deployments-1.json"
            p.parent.mkdir(parents=True)
            p.write_text(
                json.dumps(
                    {
                        "contracts": [{"implementation": "0x123", "name": "badName"}],
                        "executions": [
                            {
                                "name": "001_Test",
                                "proposalId": 0,
                                "tsDeployment": 100,
                                "tsGovernance": 200,
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            errors = check_repo.check_deployment_json_schema(root)
            self.assertEqual(len(errors), 3)

    def test_catches_solidity_hygiene_violations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdir = root / "src/contracts"
            cdir.mkdir(parents=True)
            (cdir / "AbstractARM.sol").write_text(
                "// SPDX-License-Identifier: BUSL-1.1\nabstract contract AbstractARM {}\n",
                encoding="utf-8",
            )
            (cdir / "BadARM.sol").write_text(
                "pragma solidity ^0.8.23;\n"
                "contract BadARM is AbstractARM {\n"
                "    error MissingSelector();\n"
                "    function nuke() external { if (tx.origin == msg.sender) selfdestruct(payable(msg.sender)); }\n"
                "    function bypass(address to, uint256 x) external { _mint(to, x); crossPrice = x; }\n"
                "}\n",
                encoding="utf-8",
            )
            errors = check_repo.check_solidity_hygiene(root)
            joined = "\n".join(errors)
            self.assertIn("SPDX-License-Identifier", joined)
            self.assertIn("4-byte selector comment", joined)
            self.assertIn("selfdestruct", joined)
            self.assertIn("tx.origin", joined)
            self.assertIn("_disableInitializers()", joined)
            self.assertIn("initializer modifier", joined)
            self.assertIn("must not call _mint() directly", joined)
            self.assertIn("must not mutate crossPrice directly", joined)
            self.assertIn("_gap", joined)

    def test_accepts_custom_error_with_selector_comment(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdir = root / "src/contracts"
            cdir.mkdir(parents=True)
            (cdir / "GoodErrors.sol").write_text(
                "// SPDX-License-Identifier: BUSL-1.1\n"
                "pragma solidity ^0.8.23;\n"
                "interface GoodErrors {\n"
                "    error ValidError(uint256 x); // 0x12345678\n"
                "}\n",
                encoding="utf-8",
            )
            self.assertEqual(check_repo.check_solidity_hygiene(root), [])

    def test_catches_tracked_secrets_but_allows_env_example(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            errors = check_repo.check_no_tracked_secrets(
                Path(tmp),
                tracked_files=[".env.example", ".env", "keys/prod.pem", "src/keyManager.sol"],
            )
            self.assertEqual(len(errors), 2)
            self.assertTrue(any(".env" in e for e in errors))
            self.assertTrue(any("prod.pem" in e for e in errors))

    def test_catches_broken_md_link_and_stale_yarn(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            md = root / "README.md"
            md.write_text(
                "See [missing](./nope.svg)\n\n```bash\nyarn hardhat test\n```\n",
                encoding="utf-8",
            )
            errors = check_repo.check_markdown_docs(root, md_files=[md])
            self.assertEqual(len(errors), 2)
            self.assertIn("broken local link", errors[0])
            self.assertIn("stale `yarn`", errors[1])


if __name__ == "__main__":
    unittest.main()
