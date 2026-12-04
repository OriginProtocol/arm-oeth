// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {AbstractEthenaUSDCAssetAdapter} from "contracts/adapters/AbstractEthenaUSDCAssetAdapter.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";

/// @notice Deploy USDe and sUSDe adapters for the USDC ARM. Each proxy needs Ethena whitelisting.
/// @dev The ARM owner's upgrade and registration transactions are simulated in _fork(). Both swap limits start at zero.
///      Deployment does not migrate funds or disable the legacy Ethena ARM.
contract $045_DeployUSDCEthenaAdaptersScript is AbstractDeployScript("045_DeployUSDCEthenaAdaptersScript") {
    /// @dev Maximum RFQ discount including gas: 10 = 0.1%. Owner can tune this before activation.
    uint256 internal constant MAX_REDEEM_FEE_BPS = 10;
    /// @dev Initial expected proportional fee: 0 = 0%. Tune to the adapter's applicable USDC fee schedule.
    uint256 internal constant EXPECTED_REDEEM_FEE_BPS = 0;
    /// @dev Initial fixed gas estimate: 1e6 = 1 USDC per request. This is an estimate, not a quoted fee.
    uint256 internal constant EXPECTED_REDEEM_GAS_USDC = 1e6;

    function _execute() internal override {
        address arm = resolver.resolve("USDC_ARM");
        MultiAssetARM current = MultiAssetARM(payable(arm));
        MultiAssetARM implementation = new MultiAssetARM(
            current.liquidityAsset(), current.claimDelay(), current.minSharesToRedeem(), current.allocateThreshold()
        );
        _recordDeployment("USDC_ARM_IMPL", address(implementation));
        address owner = current.owner();
        address usdeImpl = address(new USDeAssetAdapter(arm, Mainnet.USDE, Mainnet.USDC, Mainnet.ETHENA_MINTING));
        _deployAdapter("USDC_ARM_USDE_ADAPTER", usdeImpl, owner);
        address susdeImpl =
            address(new SUSDeAssetAdapter(arm, Mainnet.USDE, Mainnet.USDC, Mainnet.ETHENA_MINTING, Mainnet.SUSDE));
        _deployAdapter("USDC_ARM_SUSDE_ADAPTER", susdeImpl, owner);
    }

    function _deployAdapter(string memory name, address implementation, address owner) internal {
        Proxy proxy = new Proxy();
        _recordDeployment(name, address(proxy));
        _recordDeployment(string.concat(name, "_IMPL"), implementation);
        proxy.initialize(
            implementation,
            owner,
            abi.encodeCall(
                AbstractEthenaUSDCAssetAdapter.initialize,
                (Mainnet.ARM_TALOS_RELAYER, MAX_REDEEM_FEE_BPS, EXPECTED_REDEEM_FEE_BPS, EXPECTED_REDEEM_GAS_USDC)
            )
        );
    }

    function _fork() internal override {
        MultiAssetARM arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        Proxy proxy = Proxy(payable(address(arm)));
        address implementation = resolver.resolve("USDC_ARM_IMPL");
        if (proxy.implementation() != implementation) {
            vm.prank(proxy.owner());
            proxy.upgradeTo(implementation);
        }
        _register(arm, Mainnet.USDE, resolver.resolve("USDC_ARM_USDE_ADAPTER"), true);
        _register(arm, Mainnet.SUSDE, resolver.resolve("USDC_ARM_SUSDE_ADAPTER"), false);
    }

    function _register(MultiAssetARM arm, address base, address adapter, bool pegged) internal {
        // Idempotent when the deployment runner replays pending Safe actions.
        (,,,,,,,, address existingAdapter) = arm.baseAssetConfigs(base);
        if (existingAdapter != address(0)) {
            require(existingAdapter == adapter, "Unexpected adapter");
            return;
        }
        vm.prank(arm.owner());
        arm.addBaseAsset(base, adapter, 0.998e36, 1e36, 0, 0, 1e36, pegged);
    }
}
