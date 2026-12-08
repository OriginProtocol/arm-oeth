// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "contracts/Interfaces.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {
    MorphoBlueMarket,
    MorphoMarketId,
    MorphoMarketParams,
    MorphoMarketState
} from "contracts/markets/MorphoBlueMarket.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {
    $046_DeployUSDCMorphoBlueMarketsScript
} from "script/deploy/mainnet/046_DeployUSDCMorphoBlueMarketsScript.s.sol";

contract Fork_MorphoBlueMarket_Smoke_Test is AbstractSmokeTest {
    MultiAssetARM internal arm;
    MorphoBlueMarket[9] internal markets;
    bytes32[9] internal expectedIds = [
        bytes32(0xb8fef900b383db2dbbf4458c7f46acf5b140f26d603a6d1829963f241b82510e),
        0x3a85e619751152991742810df6ec69ce473daef99e28a64ab2340d7b7ccfee49,
        0x64d65c9a2d91c36d56fbc42d69e979335320169b3df63bf92789e2c8883fcc64,
        0xef2c308b5abecf5c8750a1aa82b47c558005feb7a03f4f8e1ad682d71ac8d0ba,
        0xb323495f7e4148be5643a4ea4a8221eef163e4bccfdedc2a6f4696baacbc86cc,
        0x94b823e6bd8ea533b4e33fbc307faea0b307301bc48763acc4d4aa4def7636cd,
        0x2a0b893471c785a1f0fda00df7fca578b703eef7ae7186d2429c2824b5212467,
        0x002278ea242ec722813b4fe3c8eeaa07dbc331c731cc0b4248a1bf0771f933ea,
        0x755f954513d31d5f24aaf3d0cdc5e913a28383f8ea8ff85be9ffffa7371fb64d
    ];

    function setUp() public override {
        super.setUp();
        arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        markets[0] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_OETH"));
        markets[1] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_WBTC"));
        markets[2] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_CBBTC_64D65C9A"));
        markets[3] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_MF_ONE"));
        markets[4] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_WSTETH"));
        markets[5] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_WETH"));
        markets[6] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_WFALCONX"));
        markets[7] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_PST"));
        markets[8] = MorphoBlueMarket(resolver.resolve("USDC_ARM_MORPHO_BLUE_PRIME"));
    }

    function test_deployedConfiguration() external view {
        for (uint256 i; i < markets.length; ++i) {
            MorphoBlueMarket market = markets[i];
            assertTrue(arm.supportedMarkets(address(market)), "registered market");
            assertEq(market.arm(), address(arm));
            assertEq(market.asset(), Mainnet.USDC);
            assertEq(address(market.morpho()), Mainnet.MORPHO_BLUE);
            assertEq(MorphoMarketId.unwrap(market.marketId()), expectedIds[i]);
            assertEq(market.owner(), Mainnet.MULTISIG_5_OF_8);
            assertEq(market.harvester(), Mainnet.BUYBACK_OPERATOR);
            assertEq(address(market.merkleDistributor()), Mainnet.MERKLE_DISTRIBUTOR);
            for (uint256 j; j < i; ++j) {
                assertNotEq(
                    Proxy(payable(address(market))).implementation(),
                    Proxy(payable(address(markets[j]))).implementation()
                );
            }
        }
    }

    function test_registrationCanBeReplayed() external {
        _assertRegistrationCanBeReplayed();
    }

    function test_registrationCanBeReplayedWithActiveMarket() external {
        _prepareAllocation();
        vm.prank(arm.operator());
        arm.setActiveMarket(address(markets[markets.length - 1]));
        _assertRegistrationCanBeReplayed();
    }

    function test_armAllocatesAndExitsEveryMarket() external {
        _assertAllocationAndExit();
    }

    function test_armAllocatesAndExitsEveryMarketWithFirstMarketAlreadyActive() external {
        _prepareAllocation();
        vm.prank(arm.operator());
        arm.setActiveMarket(address(markets[0]));
        assertGt(markets[0].balanceOf(address(arm)), 0, "pre-existing market position");
        _assertAllocationAndExit();
    }

    function _assertRegistrationCanBeReplayed() internal {
        address activeMarketBefore = arm.activeMarket();
        // DeployManager replays _fork() while the manual multisig action is pending.
        $046_DeployUSDCMorphoBlueMarketsScript deployment = new $046_DeployUSDCMorphoBlueMarketsScript();
        deployment.runFork();
        for (uint256 i; i < markets.length; ++i) {
            address market = address(markets[i]);
            if (market == activeMarketBefore) continue;
            vm.prank(arm.owner());
            arm.removeMarket(market);
        }
        deployment.runFork();
        for (uint256 i; i < markets.length; ++i) {
            assertTrue(arm.supportedMarkets(address(markets[i])));
        }
        assertEq(arm.activeMarket(), activeMarketBefore, "registration preserves active market");
    }

    function _assertAllocationAndExit() internal {
        _prepareAllocation();
        for (uint256 i; i < markets.length; ++i) {
            MorphoBlueMarket market = markets[i];
            uint256 sharesBefore = market.balanceOf(address(arm));
            // The ARM starts valuing any existing shares when this market becomes active.
            uint256 assetsBefore = arm.totalAssets() + market.convertToAssets(sharesBefore);
            vm.prank(arm.operator());
            arm.setActiveMarket(address(market));
            uint256 shares = market.balanceOf(address(arm));
            assertGt(shares, sharesBefore, "allocated through ARM");
            assertApproxEqAbs(arm.totalAssets(), assetsBefore, 2, "allocation valuation");

            // Compare the wrapper's projection against actual Morpho accrual on mainnet code.
            vm.warp(block.timestamp + 1 days);
            uint256 projected = market.convertToAssets(shares);
            market.accrueInterest();
            assertEq(market.convertToAssets(shares), projected, "pending interest projection");

            _deactivateMarket();
            assertEq(market.balanceOf(address(arm)), 0, "complete exit");
            assertGe(arm.totalAssets() + 2, assetsBefore, "round trip preserves assets");
        }
    }

    function _prepareAllocation() internal {
        _deactivateMarket();
        // Leave 10,000 USDC (10,000e6) above the withdrawal reserve and allocation threshold.
        uint256 minBalance = uint256(arm.reservedWithdrawLiquidity()) + uint256(arm.allocateThreshold()) + 10_000e6;
        uint256 balance = IERC20(Mainnet.USDC).balanceOf(address(arm));
        deal(Mainnet.USDC, address(arm), Math.max(balance, minBalance));
        vm.prank(arm.owner());
        arm.setARMBuffer(0);
    }

    function _deactivateMarket() internal {
        address activeMarket = arm.activeMarket();
        if (activeMarket == address(0)) return;

        for (uint256 i; i < markets.length; ++i) {
            if (address(markets[i]) == activeMarket) {
                _ensureExitLiquidity(markets[i]);
                break;
            }
        }
        vm.prank(arm.operator());
        arm.setActiveMarket(address(0));
    }

    function _ensureExitLiquidity(MorphoBlueMarket market) internal {
        uint256 shares = market.balanceOf(address(arm));
        if (shares == 0) return;

        market.accrueInterest();
        MorphoMarketState memory state = market.morpho().market(market.marketId());
        uint256 liquidity = uint256(state.totalSupplyAssets) - state.totalBorrowAssets;
        uint256 assets = market.convertToAssets(shares);
        if (assets <= liquidity) return;

        // Supply the shortfall plus one USDC base unit for share rounding.
        uint256 topUp = assets - liquidity + 1;
        MorphoMarketParams memory params;
        (params.loanToken, params.collateralToken, params.oracle, params.irm, params.lltv) = market.marketParams();
        deal(Mainnet.USDC, address(this), topUp);
        IERC20(Mainnet.USDC).approve(address(market.morpho()), topUp);
        market.morpho().supply(params, topUp, 0, address(this), "");
    }
}
