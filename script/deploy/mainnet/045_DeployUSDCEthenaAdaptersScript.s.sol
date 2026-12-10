// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";

/// @notice Deploy USDe and sUSDe adapters for the USDC ARM. Only the USDe proxy needs Ethena RFQ whitelisting.
/// @dev The ARM owner's registration transactions are simulated in _fork(). Both swap limits start at zero.
///      Deployment does not migrate funds or disable the legacy Ethena ARM.
contract $045_DeployUSDCEthenaAdaptersScript is AbstractDeployScript("045_DeployUSDCEthenaAdaptersScript") {
    /// @dev 0.999 values a 1 million USDe redemption at 999,000 USDC, a discount of 10 bps.
    uint256 internal constant INITIAL_CROSS_PRICE = 0.999e36;

    /// @dev Deploy fresh proxies for the unregistered Ethena bases.
    function _execute() internal override {
        address arm = resolver.resolve("USDC_ARM");
        MultiAssetARM usdcArm = MultiAssetARM(payable(arm));
        (,,,,,,,, address existingUSDe) = usdcArm.baseAssetConfigs(Mainnet.USDE);
        (,,,,,,,, address existingSUSDe) = usdcArm.baseAssetConfigs(Mainnet.SUSDE);
        require(existingUSDe == address(0) && existingSUSDe == address(0), "Ethena adapters already registered");

        address owner = usdcArm.owner();
        address usdeImpl = address(new USDeAssetAdapter(arm, Mainnet.USDE, Mainnet.USDC, Mainnet.ETHENA_MINTING));
        _deployAdapter(
            "USDC_ARM_USDE_ADAPTER",
            usdeImpl,
            owner,
            abi.encodeCall(USDeAssetAdapter.initialize, (Mainnet.ARM_TALOS_RELAYER))
        );
        address susdeImpl = address(new SUSDeAssetAdapter(arm, Mainnet.USDE, Mainnet.USDC, Mainnet.SUSDE));
        _deployAdapter(
            "USDC_ARM_SUSDE_ADAPTER",
            susdeImpl,
            owner,
            abi.encodeCall(SUSDeAssetAdapter.initialize, (Mainnet.ARM_TALOS_RELAYER))
        );
    }

    /// @dev Deploy and initialize an adapter proxy and record its addresses.
    /// @param name Deployment registry key for the proxy.
    /// @param implementation Adapter implementation.
    /// @param owner Initial proxy owner.
    /// @param init Encoded adapter initializer.
    function _deployAdapter(string memory name, address implementation, address owner, bytes memory init) internal {
        Proxy proxy = new Proxy();
        _recordDeployment(name, address(proxy));
        _recordDeployment(string.concat(name, "_IMPL"), implementation);
        proxy.initialize(implementation, owner, init);
    }

    /// @dev Rehearse both ARM registration transactions on the fork.
    function _fork() internal override {
        MultiAssetARM arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        _register(arm, Mainnet.USDE, resolver.resolve("USDC_ARM_USDE_ADAPTER"), true);
        _register(arm, Mainnet.SUSDE, resolver.resolve("USDC_ARM_SUSDE_ADAPTER"), false);
    }

    /// @dev Register an adapter with its swaps disabled.
    /// @param arm USDC ARM proxy.
    /// @param base Token being registered.
    /// @param adapter Adapter proxy for the token.
    /// @param pegged Whether the ARM should value the base at parity before applying its mark.
    function _register(MultiAssetARM arm, address base, address adapter, bool pegged) internal {
        // Idempotent when the deployment runner replays pending Safe actions.
        (,,,,,,,, address existingAdapter) = arm.baseAssetConfigs(base);
        if (existingAdapter != address(0)) {
            require(existingAdapter == adapter, "Unexpected adapter");
            return;
        }
        vm.prank(arm.owner());
        arm.addBaseAsset(base, adapter, 0.998e36, 1e36, 0, 0, INITIAL_CROSS_PRICE, pegged);
    }
}
