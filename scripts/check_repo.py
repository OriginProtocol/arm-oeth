#!/usr/bin/env python3
"""Mechanical repository & Solidity checks extracted from unstructured docs/skills.

Enforces invariants that previously lived only as prose:
  1. DeploymentTypes.sol JSON-decoded struct fields are alphabetically sorted
     (required by Foundry's vm.parseJson positional ABI decoding).
  2. Deployment scripts under script/deploy/mainnet/*.s.sol match the 3-way
     naming invariant: filename == $ContractName == AbstractDeployScript("name"),
     and any script deploying `new Proxy()` calls `.initialize(...)`.
  3. build/deployments-*.json adheres to schema and governance sentinel invariants.
  4. Core Solidity hygiene & upgrade-safety rules in src/contracts/:
     - SPDX license header present
     - No selfdestruct or tx.origin
     - Concrete AbstractARM subclasses call _disableInitializers(), guard
       initialize() with initializer, and do not bypass AbstractARM._deposit()
       (_mint) or AbstractARM.setCrossPrice() (direct crossPrice mutation)
     - AbstractARM preserves a private _gap storage array
     - Custom errors declare their inline 4-byte selector comment (// 0x12345678)
  5. No secret files (.env*, *.pem, *.key, *.p12, *.pfx, *secret*, *credential*)
     tracked in git.
  6. Optional (--check-docs): all local relative markdown links resolve and no
     stale `yarn` commands appear in docs (repo uses pnpm).
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Iterable

JSON_DECODED_STRUCTS = ("Execution", "Contract", "Root")
ADDRESS_RE = re.compile(r"^0x[0-9a-fA-F]{40}$")
UPPER_SNAKE_RE = re.compile(r"^[A-Z0-9_]+$")
DEPLOY_CONTRACT_RE = re.compile(
    r'contract\s+(\$\w+)\s+is\s+AbstractDeployScript\(\s*"([^"]+)"\s*\)'
)
STRUCT_RE_TEMPLATE = r"\bstruct\s+{name}\s*\{{([^}}]+)\}}"
FIELD_RE = re.compile(r"^\s*(?:[\w\[\]]+(?:\s+[\w\[\]]+)*?)\s+(\w+)\s*;", re.M)
CUSTOM_ERROR_LINE_RE = re.compile(r"^\s*error\s+\w+\s*\(")
ERROR_SELECTOR_COMMENT_RE = re.compile(r"//\s*0x[0-9a-fA-F]{8}\b")
SECRET_TRACKED_PATTERNS = (
    re.compile(r"(^|/)\.env(\..+)?$"),
    re.compile(r"\.(pem|p12|pfx|key)$", re.I),
    re.compile(r"(^|/)[^/]*(secret|credential)[^/]*$", re.I),
)


def strip_sol_comments(source: str) -> str:
    """Remove // and /* */ comments while preserving line count."""
    source = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), source, flags=re.S)
    return re.sub(r"//[^\n]*", "", source)


def check_deployment_types_alpha(root: Path) -> list[str]:
    errors: list[str] = []
    path = root / "script/deploy/helpers/DeploymentTypes.sol"
    if not path.is_file():
        return [f"missing required file: {path.relative_to(root)}"]

    clean = strip_sol_comments(path.read_text(encoding="utf-8"))
    for struct_name in JSON_DECODED_STRUCTS:
        m = re.search(STRUCT_RE_TEMPLATE.format(name=struct_name), clean)
        if not m:
            errors.append(f"DeploymentTypes.sol: missing struct {struct_name}")
            continue
        fields = FIELD_RE.findall(m.group(1))
        if not fields:
            errors.append(f"DeploymentTypes.sol: struct {struct_name} has no parsed fields")
            continue
        expected = sorted(fields)
        if fields != expected:
            errors.append(
                f"DeploymentTypes.sol: struct {struct_name} fields {fields} are not "
                f"alphabetically sorted (expected {expected}) — Foundry vm.parseJson decodes alphabetically"
            )
    return errors


def check_deploy_script_naming(root: Path) -> list[str]:
    errors: list[str] = []
    folder = root / "script/deploy/mainnet"
    if not folder.is_dir():
        return errors

    for script_path in sorted(folder.glob("*.s.sol")):
        rel = script_path.relative_to(root).as_posix()
        stem = script_path.name[:-6]  # strip .s.sol
        if not re.match(r"^\d{3}_[A-Za-z0-9_]+$", stem):
            errors.append(
                f"{rel}: filename must match NNN_DescriptiveName.s.sol (got {script_path.name})"
            )
            continue
        clean = strip_sol_comments(script_path.read_text(encoding="utf-8"))
        m = DEPLOY_CONTRACT_RE.search(clean)
        if not m:
            errors.append(
                f"{rel}: missing `contract ${stem} is AbstractDeployScript(\"{stem}\")`"
            )
            continue
        contract_name, ctor_arg = m.group(1), m.group(2)
        expected_contract = f"${stem}"
        if contract_name != expected_contract or ctor_arg != stem:
            errors.append(
                f"{rel}: 3-way naming mismatch: file={stem}, contract={contract_name} "
                f"(expected {expected_contract}), constructor arg=\"{ctor_arg}\" (expected \"{stem}\")"
            )
        if "new Proxy(" in clean and ".initialize(" not in clean:
            errors.append(
                f"{rel}: deploys `new Proxy()` without calling `.initialize(...)` (leaves proxy uninitialized)"
            )
    return errors


def _parse_uint_field(val: object, field_name: str, ctx: str, errors: list[str]) -> int | None:
    if isinstance(val, int) and not isinstance(val, bool) and val >= 0:
        return val
    if isinstance(val, str) and val.isdigit():
        return int(val)
    errors.append(f"{ctx}: invalid uint field {field_name}={val!r}")
    return None


def check_deployment_json_schema(root: Path) -> list[str]:
    errors: list[str] = []
    build_dir = root / "build"
    if not build_dir.is_dir():
        return errors

    for json_path in sorted(build_dir.glob("deployments-*.json")):
        if "deployments-fork" in json_path.name:
            continue
        rel = json_path.relative_to(root).as_posix()
        try:
            data = json.loads(json_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"{rel}: invalid JSON: {exc}")
            continue

        if not isinstance(data, dict) or set(data.keys()) != {"contracts", "executions"}:
            errors.append(f"{rel}: top-level keys must be exactly {{'contracts', 'executions'}}")
            continue

        seen_contracts: set[str] = set()
        for idx, entry in enumerate(data["contracts"]):
            ctx = f"{rel}:contracts[{idx}]"
            if not isinstance(entry, dict) or set(entry.keys()) != {"implementation", "name"}:
                errors.append(f"{ctx}: must have exact keys {{'implementation', 'name'}}")
                continue
            name, impl = entry["name"], entry["implementation"]
            if not isinstance(name, str) or not UPPER_SNAKE_RE.match(name):
                errors.append(f"{ctx}: contract name must be UPPER_SNAKE_CASE (got {name!r})")
            elif name in seen_contracts:
                errors.append(f"{ctx}: duplicate contract name {name!r}")
            else:
                seen_contracts.add(name)
            if not isinstance(impl, str) or not ADDRESS_RE.match(impl):
                errors.append(f"{ctx}: invalid address {impl!r}")

        seen_execs: set[str] = set()
        for idx, entry in enumerate(data["executions"]):
            ctx = f"{rel}:executions[{idx}]"
            expected_keys = {"name", "proposalId", "tsDeployment", "tsGovernance"}
            if not isinstance(entry, dict) or set(entry.keys()) != expected_keys:
                errors.append(f"{ctx}: must have exact keys {sorted(expected_keys)}")
                continue
            name = entry["name"]
            if not isinstance(name, str) or not name:
                errors.append(f"{ctx}: invalid execution name {name!r}")
            elif name in seen_execs:
                errors.append(f"{ctx}: duplicate execution name {name!r}")
            else:
                seen_execs.add(name)

            pid = _parse_uint_field(entry["proposalId"], "proposalId", ctx, errors)
            _parse_uint_field(entry["tsDeployment"], "tsDeployment", ctx, errors)
            ts_gov = _parse_uint_field(entry["tsGovernance"], "tsGovernance", ctx, errors)
            if pid == 0 and ts_gov not in (None, 0):
                errors.append(
                    f"{ctx}: proposalId==0 (pending) requires tsGovernance==0 (got {ts_gov})"
                )
    return errors


def check_solidity_hygiene(root: Path) -> list[str]:
    errors: list[str] = []
    contracts_dir = root / "src/contracts"
    if not contracts_dir.is_dir():
        return [f"missing contracts directory: {contracts_dir}"]

    for sol_path in sorted(contracts_dir.rglob("*.sol")):
        rel = sol_path.relative_to(root).as_posix()
        raw = sol_path.read_text(encoding="utf-8")
        lines = raw.splitlines()
        first_line = lines[0] if lines else ""
        if "SPDX-License-Identifier:" not in first_line:
            errors.append(f"{rel}: missing SPDX-License-Identifier on line 1")

        # Enforce 4-byte selector comments on custom error declarations (AGENTS.md convention)
        for lineno, line in enumerate(lines, 1):
            if CUSTOM_ERROR_LINE_RE.match(line) and not ERROR_SELECTOR_COMMENT_RE.search(line):
                errors.append(
                    f"{rel}:{lineno}: custom error declaration missing inline 4-byte selector comment (e.g. `// 0x12345678`)"
                )

        clean = strip_sol_comments(raw)
        if re.search(r"\bselfdestruct\s*\(", clean):
            errors.append(f"{rel}: forbidden selfdestruct() in contract")
        if re.search(r"\btx\.origin\b", clean):
            errors.append(f"{rel}: forbidden tx.origin usage in contract")

        # Concrete subclasses of AbstractARM must disable initializers in constructor,
        # guard initialize(...) with initializer, and never bypass AbstractARM's
        # _deposit() insolvency guard or setCrossPrice() invariants.
        if re.search(r"(?<!abstract\s)\bcontract\s+\w+\s+is\b[^{]*\bAbstractARM\b", clean):
            if "_disableInitializers()" not in clean:
                errors.append(
                    f"{rel}: concrete AbstractARM subclass must call _disableInitializers() in constructor"
                )
            if not re.search(r"\bfunction\s+initialize\s*\([^)]*\)[^{]*\binitializer\b", clean, re.S):
                errors.append(
                    f"{rel}: concrete AbstractARM subclass must guard initialize() with initializer modifier"
                )
            if re.search(r"\b_mint\s*\(", clean):
                errors.append(
                    f"{rel}: concrete AbstractARM subclass must not call _mint() directly (use AbstractARM._deposit to preserve insolvency guard)"
                )
            if re.search(r"\bcrossPrice\s*=", clean):
                errors.append(
                    f"{rel}: concrete AbstractARM subclass must not mutate crossPrice directly (use AbstractARM.setCrossPrice)"
                )

    abstract_arm = contracts_dir / "AbstractARM.sol"
    if abstract_arm.is_file():
        clean = strip_sol_comments(abstract_arm.read_text(encoding="utf-8"))
        if not re.search(r"\buint256\[\d+\]\s+private\s+_gap\s*;", clean):
            errors.append("src/contracts/AbstractARM.sol: missing private _gap storage gap")

    return errors


def check_no_tracked_secrets(root: Path, tracked_files: Iterable[str] | None = None) -> list[str]:
    errors: list[str] = []
    if tracked_files is None:
        try:
            out = subprocess.check_output(
                ["git", "ls-files"], cwd=root, text=True, stderr=subprocess.DEVNULL
            )
            tracked_files = [line for line in out.splitlines() if line]
        except (subprocess.CalledProcessError, FileNotFoundError):
            return errors

    for rel in tracked_files:
        if rel == ".env.example" or rel.endswith("/.env.example"):
            continue
        for pat in SECRET_TRACKED_PATTERNS:
            if pat.search(rel):
                errors.append(f"tracked secret-like file forbidden in git: {rel}")
                break
    return errors


def check_markdown_docs(root: Path, md_files: Iterable[Path] | None = None) -> list[str]:
    """Validate local relative links and package manager consistency in markdown docs."""
    errors: list[str] = []
    if md_files is None:
        try:
            out = subprocess.check_output(
                ["git", "ls-files", "*.md"], cwd=root, text=True, stderr=subprocess.DEVNULL
            )
            md_files = [root / line for line in out.splitlines() if line]
        except (subprocess.CalledProcessError, FileNotFoundError):
            md_files = sorted(root.rglob("*.md"))

    link_re = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
    for md_path in md_files:
        if not md_path.is_file():
            continue
        rel = md_path.relative_to(root).as_posix()
        text = md_path.read_text(encoding="utf-8")

        no_code = re.sub(r"```.*?```", "", text, flags=re.S)
        for m in link_re.finditer(no_code):
            target = m.group(1).strip().split()[0]
            if target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            file_part = target.split("#", 1)[0]
            if not file_part:
                continue
            resolved = (
                (root / file_part.lstrip("/")) if file_part.startswith("/") else (md_path.parent / file_part)
            ).resolve()
            if not resolved.exists():
                errors.append(f"{rel}: broken local link -> {target}")

        if re.search(r"\byarn\s+(hardhat|rollup|lint|prettier|install|test)\b", text):
            errors.append(f"{rel}: stale `yarn` command (repository uses `pnpm`)")
    return errors


def run_all_checks(root: Path, include_docs: bool = False) -> list[str]:
    errors: list[str] = []
    errors.extend(check_deployment_types_alpha(root))
    errors.extend(check_deploy_script_naming(root))
    errors.extend(check_deployment_json_schema(root))
    errors.extend(check_solidity_hygiene(root))
    errors.extend(check_no_tracked_secrets(root))
    if include_docs:
        errors.extend(check_markdown_docs(root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run mechanical repo & Solidity checks.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory",
    )
    parser.add_argument(
        "--check-docs",
        action="store_true",
        help="Also validate local markdown links and pnpm command consistency",
    )
    args = parser.parse_args(argv)

    errors = run_all_checks(args.root, include_docs=args.check_docs)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        print(f"\nFound {len(errors)} check failure(s).", file=sys.stderr)
        return 1

    print("All repo checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
