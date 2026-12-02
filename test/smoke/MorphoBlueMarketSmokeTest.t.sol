// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";
import {IERC20} from "contracts/Interfaces.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {MorphoBlueMarket, MorphoMarketId} from "contracts/markets/MorphoBlueMarket.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {
    $044_DeployUSDCMorphoBlueMarketsScript
} from "script/deploy/mainnet/044_DeployUSDCMorphoBlueMarketsScript.s.sol";

contract Fork_MorphoBlueMarket_Smoke_Test is AbstractSmokeTest {
    MultiAssetARM internal arm;
    MorphoBlueMarket[5] internal markets;
    bytes32[5] internal expectedIds = [
        bytes32(0xb8fef900b383db2dbbf4458c7f46acf5b140f26d603a6d1829963f241b82510e),
        0x3a85e619751152991742810df6ec69ce473daef99e28a64ab2340d7b7ccfee49,
        0xba3ba077d9c838696b76e29a394ae9f0d1517a372e30fd9a0fc19c516fb4c5a7,
        0x64d65c9a2d91c36d56fbc42d69e979335320169b3df63bf92789e2c8883fcc64,
        0xef2c308b5abecf5c8750a1aa82b47c558005feb7a03f4f8e1ad682d71ac8d0ba
    ];

    function setUp() public override {
        super.setUp();
        arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        markets[0] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_OETH"));
        markets[1] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_WBTC"));
        markets[2] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_CBBTC_BA3BA077"));
        markets[3] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_CBBTC_64D65C9A"));
        markets[4] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_MF_ONE"));
    }

    function test_deployedConfiguration() external view {
        for (uint256 i; i < markets.length; ++i) {
            MorphoBlueMarket market = markets[i];
            assertTrue(arm.supportedMarkets(address(market)), "registered market");
            assertNotEq(arm.activeMarket(), address(market), "deployment does not activate new markets");
            assertEq(market.arm(), address(arm));
            assertEq(market.asset(), Mainnet.USDC);
            assertEq(address(market.morpho()), Mainnet.MORPHO_BLUE);
            assertEq(MorphoMarketId.unwrap(market.marketId()), expectedIds[i]);
            assertEq(market.owner(), Mainnet.MULTISIG_5_OF_8);
            assertEq(market.harvester(), Mainnet.BUYBACK_OPERATOR);
            assertEq(address(market.merkleDistributor()), Mainnet.MERKLE_DISTRIBUTOR);
            assertEq(market.balanceOf(address(arm)), 0);
            for (uint256 j; j < i; ++j) {
                assertNotEq(
                    Proxy(payable(address(market))).implementation(),
                    Proxy(payable(address(markets[j]))).implementation()
                );
            }
        }
    }

    function test_registrationCanBeReplayed() external {
        address activeMarketBefore = arm.activeMarket();
        // DeployManager replays _fork() while the manual multisig action is pending.
        $044_DeployUSDCMorphoBlueMarketsScript deployment = new $044_DeployUSDCMorphoBlueMarketsScript();
        deployment.runFork();
        vm.prank(arm.owner());
        arm.removeMarket(address(markets[1]));
        vm.prank(arm.owner());
        arm.removeMarket(address(markets[4]));
        deployment.runFork();
        for (uint256 i; i < markets.length; ++i) {
            assertTrue(arm.supportedMarkets(address(markets[i])));
        }
        assertEq(arm.activeMarket(), activeMarketBefore, "registration preserves active market");
    }

    function test_armAllocatesAndExitsEveryMarket() external {
        IERC20 usdc = IERC20(Mainnet.USDC);
        // 10,000e6 = 10,000 USDC. With a zero buffer, all available cash can be supplied.
        deal(Mainnet.USDC, address(arm), usdc.balanceOf(address(arm)) + 10_000e6);
        vm.prank(arm.owner());
        arm.setARMBuffer(0);
        for (uint256 i; i < markets.length; ++i) {
            uint256 assetsBefore = arm.totalAssets();
            vm.prank(arm.operator());
            arm.setActiveMarket(address(markets[i]));
            uint256 shares = markets[i].balanceOf(address(arm));
            assertGt(shares, 0, "allocated through ARM");
            assertApproxEqAbs(arm.totalAssets(), assetsBefore, 2, "allocation valuation");

            // Compare the wrapper's projection against actual Morpho accrual on mainnet code.
            vm.warp(block.timestamp + 1 days);
            uint256 projected = markets[i].convertToAssets(shares);
            markets[i].accrueInterest();
            assertEq(markets[i].convertToAssets(shares), projected, "pending interest projection");

            vm.prank(arm.operator());
            arm.setActiveMarket(address(0));
            assertEq(markets[i].balanceOf(address(arm)), 0, "complete exit");
            assertGe(arm.totalAssets() + 2, assetsBefore, "round trip preserves assets");
        }
    }
}
