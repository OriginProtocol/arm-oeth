// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "@solmate/test/utils/mocks/MockERC20.sol";
import {IERC20} from "contracts/Interfaces.sol";
import {Proxy} from "contracts/Proxy.sol";
import {
    IMorphoBlue,
    MorphoBlueMarket,
    MorphoMarketId,
    MorphoMarketParams,
    MorphoMarketState
} from "contracts/markets/MorphoBlueMarket.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

interface IMorphoBlueFork is IMorphoBlue {
    function owner() external view returns (address);
    function feeRecipient() external view returns (address);
    function setFee(MorphoMarketParams memory marketParams, uint256 newFee) external;
    function createMarket(MorphoMarketParams memory marketParams) external;
    function supplyCollateral(
        MorphoMarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        bytes memory data
    ) external;
    function borrow(
        MorphoMarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed);
}

contract FixedMorphoOracle {
    function price() external pure returns (uint256) {
        // With six decimals on both assets, 1e36 quotes one USDC per collateral token.
        return 1e36;
    }
}

contract Fork_MorphoBlueMarket_Test is Test {
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint256 internal constant USDC_SUPPLIED = 1_000e6;
    uint256 internal constant USDC_BORROWED = 800e6;

    IMorphoBlueFork internal constant MORPHO = IMorphoBlueFork(Mainnet.MORPHO_BLUE);
    IERC20 internal constant USDC = IERC20(Mainnet.USDC);

    MorphoMarketParams internal params;
    MorphoBlueMarket internal wrapper;
    uint256 internal suppliedShares;

    function setUp() public {
        vm.createSelectFork("mainnet", 26_588_418);

        // Create a test market on the deployed singleton so its liquidity is independent of mainnet positions.
        MockERC20 collateral = new MockERC20("Test Collateral", "TC", 6);
        params = MorphoMarketParams({
            loanToken: Mainnet.USDC,
            collateralToken: address(collateral),
            oracle: address(new FixedMorphoOracle()),
            irm: ADAPTIVE_CURVE_IRM,
            lltv: 0.86e18
        });
        MORPHO.createMarket(params);

        MorphoBlueMarket implementation = new MorphoBlueMarket(address(MORPHO), address(this), params);
        Proxy proxy = new Proxy();
        proxy.initialize(
            address(implementation),
            address(this),
            abi.encodeCall(MorphoBlueMarket.initialize, (address(this), Mainnet.MERKLE_DISTRIBUTOR))
        );
        wrapper = MorphoBlueMarket(address(proxy));

        deal(Mainnet.USDC, address(this), USDC_SUPPLIED);
        USDC.approve(address(wrapper), USDC_SUPPLIED);
        suppliedShares = wrapper.deposit(USDC_SUPPLIED, address(this));

        address borrower = makeAddr("borrower");
        uint256 collateralAssets = 2_000e6;
        collateral.mint(borrower, collateralAssets);
        vm.startPrank(borrower);
        collateral.approve(address(MORPHO), collateralAssets);
        MORPHO.supplyCollateral(params, collateralAssets, borrower, "");
        MORPHO.borrow(params, USDC_BORROWED, 0, borrower, borrower);
        vm.stopPrank();
    }

    function test_projectionMatchesMorphoAccrualWithProtocolFee() external {
        MorphoMarketId id = wrapper.marketId();
        uint256 fee = 0.1e18; // 10% of interest.
        address feeRecipient = MORPHO.feeRecipient();
        uint256 feeSharesBefore = MORPHO.position(id, feeRecipient).supplyShares;
        vm.prank(MORPHO.owner());
        MORPHO.setFee(params, fee);

        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 projectedAssets = wrapper.convertToAssets(suppliedShares);
        uint256 projectedShares = wrapper.convertToShares(USDC_SUPPLIED);
        assertGt(projectedAssets, USDC_SUPPLIED, "projected net interest");

        wrapper.accrueInterest();

        MorphoMarketState memory state = MORPHO.market(id);
        assertEq(state.lastUpdate, block.timestamp, "Morpho interest accrued");
        assertEq(state.fee, fee, "nonzero protocol fee");
        assertGt(MORPHO.position(id, feeRecipient).supplyShares, feeSharesBefore, "protocol fee shares minted");
        assertEq(wrapper.convertToAssets(suppliedShares), projectedAssets, "asset projection");
        assertEq(wrapper.convertToShares(USDC_SUPPLIED), projectedShares, "share projection");
    }

    function test_redeemIsCappedByMorphoLiquidity() external {
        uint256 liquidAssets = USDC_SUPPLIED - USDC_BORROWED;
        assertEq(wrapper.maxWithdraw(address(this)), liquidAssets, "unborrowed USDC");
        uint256 redeemableShares = wrapper.maxRedeem(address(this));
        assertGt(redeemableShares, 0, "partial redemption available");
        assertLt(redeemableShares, suppliedShares, "full position is illiquid");

        vm.expectRevert("insufficient liquidity");
        wrapper.redeem(suppliedShares, address(this), address(this));

        uint256 usdcBefore = USDC.balanceOf(address(this));
        assertEq(wrapper.redeem(redeemableShares, address(this), address(this)), liquidAssets, "redeemed assets");
        assertEq(USDC.balanceOf(address(this)) - usdcBefore, liquidAssets, "USDC received");
        assertEq(wrapper.balanceOf(address(this)), suppliedShares - redeemableShares, "remaining market shares");
        assertEq(wrapper.maxRedeem(address(this)), 0, "market liquidity exhausted");
    }
}
