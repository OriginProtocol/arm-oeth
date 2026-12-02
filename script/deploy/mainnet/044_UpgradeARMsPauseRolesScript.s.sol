// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Contracts
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {AbstractARM} from "contracts/AbstractARM.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";
import {GovHelper, GovProposal} from "script/deploy/helpers/GovHelper.sol";
import {State} from "script/deploy/helpers/DeploymentTypes.sol";

/// @title Split the ARM pause and unpause roles
/// @notice Upgrades the WETH and USDC ARMs to the AbstractARM implementation that separates pausing
///         from unpausing, then wires the two new roles:
///           - `guardian` = 2/8 multisig, which hosts the threat-detection module. Can pause only.
///           - `adminMultisig` = 5/8 multisig. Can pause and unpause.
///         `owner` keeps doing upgrades and stays a valid caller on both, so governance is always a
///         fallback but never on the fast path. The result is that no single 2/8 key can both
///         re-open a paused ARM and change its code.
/// @dev Scope. Only the ARMs that can safely receive a current-source implementation are included:
///
///      - LIDO_ARM / ETHER_FI_ARM: their current source exceeds the EIP-170 runtime limit, so no new
///        implementation can be deployed for them at all.
///      - ETHENA_ARM: EXCLUDED because the deployed implementation's storage layout does not match
///        the current source. The deployed AbstractARM still carries the `_deprecatedTraderate0/1`,
///        `_deprecatedCrossPrice`, `_deprecatedWithdrawsQueued/Claimed` and
///        `_deprecatedLastAvailableAssets` placeholders, so on-chain `feeCollector` sits at slot 57,
///        `activeMarket` at 59 and `armBuffer` at 61. The current source places them at 59, 53 and 55.
///        Upgrading would therefore corrupt live state. This predates this change; script 034 only
///        avoids it because its idempotency check short-circuits before upgrading.
///      - OETH_ARM (legacy, no pause) and ETH_ARM (unused, holds only the dead-shares seed).
///
///      WETH_ARM is Timelock-owned and upgraded through governance. USDC_ARM is owned by the
///      5/8 multisig, whose upgrade is simulated in _fork().
contract $044_UpgradeARMsPauseRolesScript is AbstractDeployScript("044_UpgradeARMsPauseRolesScript") {
    using GovHelper for GovProposal;

    MultiAssetARM public wethARMImpl;
    MultiAssetARM public usdcARMImpl;

    function _execute() internal override {
        uint256 claimDelay = 10 minutes;

        // Constructor args are unchanged from the scripts that deployed the current implementations
        // (038 for WETH, 039 for USDC) so the pause roles are the only behavioural change.

        wethARMImpl = new MultiAssetARM({
            _liquidityAsset: Mainnet.WETH, _claimDelay: claimDelay, _minSharesToRedeem: 1e7, _allocateThreshold: 1 ether
        });
        _recordDeployment("WETH_ARM_IMPL", address(wethARMImpl));

        usdcARMImpl = new MultiAssetARM({
            _liquidityAsset: Mainnet.USDC, _claimDelay: claimDelay, _minSharesToRedeem: 1e6, _allocateThreshold: 100e6
        });
        _recordDeployment("USDC_ARM_IMPL", address(usdcARMImpl));
    }

    function _buildGovernanceProposal() internal override {
        address wethARM = resolver.resolve("WETH_ARM");
        require(Proxy(payable(wethARM)).owner() == Mainnet.TIMELOCK, "Unexpected WETH ARM owner");
        // A submitted proposal may already be executed while its metadata is still pending.
        if (Proxy(payable(wethARM)).implementation() != resolver.resolve("WETH_ARM_IMPL")) {
            _assertRoleSlotsFree(wethARM);
        }

        govProposal.setDescription("Upgrade WETH ARM and configure fast pause and unpause roles");
        govProposal.action(
            wethARM, "upgradeToAndCall(address,bytes)", abi.encode(resolver.resolve("WETH_ARM_IMPL"), _pauseRolesData())
        );
    }

    /// @dev Replaying a pending proposal must also simulate the separate USDC Safe transaction.
    function handleGovernanceProposal() external override {
        _buildGovernanceProposal();
        GovHelper.simulate(log, govProposal);
        State executionState = resolver.getState();
        if (executionState == State.FORK_TEST || executionState == State.FORK_DEPLOYING) _fork();
    }

    /// @notice Governance upgrades WETH before this hook. The 5/8 multisig must separately call
    ///         USDC_ARM.upgradeToAndCall(USDC_ARM_IMPL, setPauseRoles calldata), atomically setting
    ///         the roles alongside the upgrade. This hook simulates that Safe transaction.
    function _fork() internal override {
        _upgradeAndSetRoles("USDC_ARM", "USDC_ARM_IMPL");

        // Behavioural assertions (2/8 can pause but not unpause, 5/8 can unpause) live in the smoke
        // tests. They must not run here: _fork() executes inside the test's setUp(), so anything
        // that mutates ARM state or arms a vm.expectRevert would leak into the test body.
        _assertRolesSet("WETH_ARM");
        _assertRolesSet("USDC_ARM");
    }

    function _upgradeAndSetRoles(string memory proxyName, string memory implementationName) internal {
        Proxy armProxy = Proxy(payable(resolver.resolve(proxyName)));
        address armImpl = resolver.resolve(implementationName);

        // Idempotent: the deployment runner can replay pending multisig actions on forks.
        if (armProxy.implementation() == armImpl) return;

        require(armProxy.owner() == Mainnet.MULTISIG_5_OF_8, "Unexpected USDC ARM owner");
        _assertRoleSlotsFree(address(armProxy));

        vm.prank(Mainnet.MULTISIG_5_OF_8);
        armProxy.upgradeToAndCall(armImpl, _pauseRolesData());
    }

    /// @dev The new roles occupy slots 62 and 63, taken from the AbstractARM gap.
    function _assertRoleSlotsFree(address arm) internal view {
        require(vm.load(arm, bytes32(uint256(62))) == 0, "slot 62 not free");
        require(vm.load(arm, bytes32(uint256(63))) == 0, "slot 63 not free");
    }

    function _pauseRolesData() internal pure returns (bytes memory) {
        return abi.encodeCall(AbstractARM.setPauseRoles, (Mainnet.MULTISIG_2_OF_8, Mainnet.MULTISIG_5_OF_8));
    }

    /// @dev Confirm the roles landed. Read-only: this must not mutate ARM state, because the smoke
    ///      tests run against whatever state _fork() leaves behind.
    function _assertRolesSet(string memory proxyName) internal view {
        AbstractARM arm = AbstractARM(payable(resolver.resolve(proxyName)));

        require(arm.guardian() == Mainnet.MULTISIG_2_OF_8, "guardian not set");
        require(arm.adminMultisig() == Mainnet.MULTISIG_5_OF_8, "adminMultisig not set");
    }
}
