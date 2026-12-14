// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Contracts
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {LidoARM} from "contracts/LidoARM.sol";
import {EthenaARM} from "contracts/EthenaARM.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";
import {GovHelper, GovProposal} from "script/deploy/helpers/GovHelper.sol";

/// @notice Upgrades LidoARM and EthenaARM to the AbstractARM implementation that adds the pause mechanism
/// (pause/unpause + whenNotPaused on deposit/requestRedeem) and lets
/// the operator claim withdrawal requests on behalf of users.
contract $028_UpgradeARMsPauseScript is AbstractDeployScript("028_UpgradeARMsPauseScript") {
    using GovHelper for GovProposal;

    LidoARM public lidoARMImpl;
    EthenaARM public ethenaARMImpl;

    function _execute() internal override {
        uint256 claimDelay = 10 minutes;

        // 1. LidoARM
        lidoARMImpl = new LidoARM(
            Mainnet.WETH,
            claimDelay,
            1e7, // minSharesToRedeem
            1e18 // allocateThreshold
        );
        _recordDeployment("LIDO_ARM_IMPL", address(lidoARMImpl));

        // 2. EthenaARM
        ethenaARMImpl = new EthenaARM(
            Mainnet.USDE,
            claimDelay,
            1e18, // minSharesToRedeem
            100e18 // allocateThreshold
        );
        _recordDeployment("ETHENA_ARM_IMPL", address(ethenaARMImpl));
    }

    function _buildGovernanceProposal() internal override {
        // Reconstruct the submitted proposal when replaying the recorded deployment.
        bool includeEtherFi = resolver.executionExists(name);
        govProposal.setDescription(
            includeEtherFi
                ? "Upgrade LidoARM and EtherFiARM to add pause mechanism and operator claims"
                : "Upgrade LidoARM to add pause mechanism and operator claims"
        );

        govProposal.action(
            resolver.resolve("LIDO_ARM"), "upgradeTo(address)", abi.encode(resolver.resolve("LIDO_ARM_IMPL"))
        );

        if (includeEtherFi) {
            govProposal.action(
                resolver.resolve("ETHER_FI_ARM"), "upgradeTo(address)", abi.encode(resolver.resolve("ETHERFI_ARM_IMPL"))
            );
        }
    }

    /// @notice EthenaARM is owned by the multisig directly, so we upgrade it
    /// via a prank in fork simulation. On real deployment, the multisig will execute the upgrade.
    function _fork() internal override {
        // EthenaARM
        Proxy ethenaProxy = Proxy(payable(resolver.resolve("ETHENA_ARM")));
        address ethenaImpl = resolver.resolve("ETHENA_ARM_IMPL");
        if (ethenaProxy.implementation() != ethenaImpl) {
            vm.startPrank(ethenaProxy.owner());
            ethenaProxy.upgradeTo(ethenaImpl);
            vm.stopPrank();
        }
    }
}
