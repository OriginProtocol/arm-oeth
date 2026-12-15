// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "contracts/Interfaces.sol";
import {Proxy} from "contracts/Proxy.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Abstract4626MarketWrapper} from "contracts/markets/Abstract4626MarketWrapper.sol";
import {
    IMorphoBlue,
    MorphoBlueMarket,
    MorphoMarketId,
    MorphoMarketParams,
    MorphoMarketState
} from "contracts/markets/MorphoBlueMarket.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {
    $048_DeployWETHMorphoBlueMarketsScript
} from "script/deploy/mainnet/048_DeployWETHMorphoBlueMarketsScript.s.sol";

interface IMorphoBlueMarketParams {
    function idToMarketParams(MorphoMarketId id)
        external
        view
        returns (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv);
}

interface IMetaMorphoWithdrawQueue {
    function withdrawQueueLength() external view returns (uint256);
    function withdrawQueue(uint256 index) external view returns (MorphoMarketId);
}

/// @notice Fork checks for the direct Morpho Blue markets of the WETH ARM (deployment 048).
contract Fork_WETHMorphoBlueMarket_Smoke_Test is AbstractSmokeTest {
    /// @dev 1,000 WETH allocated by the ARM to each market in the lifecycle tests.
    uint256 internal constant ALLOCATION = 1_000 ether;
    /// @dev 10 WETH of idle liquidity kept in a market before the ARM supplies to it. That is far more than a
    ///      day of interest on ALLOCATION, so the ARM's full exit does not depend on borrowers repaying.
    uint256 internal constant MIN_IDLE_LIQUIDITY = 10 ether;
    /// @dev Margin added on top of a liquidity shortfall when the previous market must be fully redeemed.
    uint256 internal constant LIQUIDITY_MARGIN = 1 ether;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;

    MultiAssetARM internal arm;
    IERC20 internal weth = IERC20(Mainnet.WETH);
    IMorphoBlue internal morpho = IMorphoBlue(Mainnet.MORPHO_BLUE);
    address internal liquidityProvider;

    MorphoBlueMarket[3] internal markets;
    string[3] internal deploymentNames =
        ["WETH_ARM_MORPHO_BLUE_WSTETH_965", "WETH_ARM_MORPHO_BLUE_WSTETH_945", "WETH_ARM_MORPHO_BLUE_WEETH_945"];
    bytes32[3] internal expectedIds = [
        bytes32(0xb8fc70e82bc5bb53e773626fcc6a23f7eefa036918d7ef216ecfb1950a94a85e),
        0xd0e50cdac92fe2172043f5e0c36532c6369d24947e40968f34a5e8819ca9ec5d,
        0x37e7484d642d90f14451f1910ba4b7b8e4c3ccdd0ec28f8b2bdb35479e472ba7
    ];
    address[3] internal collaterals = [Mainnet.WSTETH, Mainnet.WSTETH, Mainnet.WEETH];
    address[3] internal oracles = [
        0xbD60A6770b27E084E8617335ddE769241B0e71D8,
        0xbD60A6770b27E084E8617335ddE769241B0e71D8,
        0xbDd2F2D473E8D63d1BFb0185B5bDB8046ca48a72
    ];
    /// @dev 0.965e18 = 96.5% LLTV, 0.945e18 = 94.5% LLTV
    uint256[3] internal lltvs = [uint256(0.965e18), 0.945e18, 0.945e18];

    function setUp() public override {
        super.setUp();
        arm = MultiAssetARM(payable(resolver.resolve("WETH_ARM")));
        for (uint256 i; i < markets.length; ++i) {
            markets[i] = MorphoBlueMarket(resolver.resolve(deploymentNames[i]));
        }
        liquidityProvider = makeAddr("liquidityProvider");
    }

    function test_marketsConfiguration() external view {
        for (uint256 i; i < markets.length; ++i) {
            MorphoBlueMarket market = markets[i];
            string memory name = deploymentNames[i];

            assertEq(
                Proxy(payable(address(market))).implementation(),
                resolver.resolve(string.concat(name, "_IMPL")),
                string.concat(name, ": implementation")
            );
            assertEq(market.owner(), Mainnet.TIMELOCK, string.concat(name, ": owner"));
            assertEq(market.arm(), address(arm), string.concat(name, ": arm"));
            assertEq(market.asset(), Mainnet.WETH, string.concat(name, ": asset"));
            assertEq(address(market.morpho()), Mainnet.MORPHO_BLUE, string.concat(name, ": morpho"));
            assertEq(MorphoMarketId.unwrap(market.marketId()), expectedIds[i], string.concat(name, ": market ID"));
            assertEq(market.harvester(), Mainnet.MULTISIG_2_OF_8, string.concat(name, ": harvester"));
            assertEq(
                address(market.merkleDistributor()),
                Mainnet.MERKLE_DISTRIBUTOR,
                string.concat(name, ": merkle distributor")
            );

            (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv) =
                market.marketParams();
            assertEq(loanToken, Mainnet.WETH, string.concat(name, ": loan token"));
            assertEq(collateralToken, collaterals[i], string.concat(name, ": collateral token"));
            assertEq(oracle, oracles[i], string.concat(name, ": oracle"));
            assertEq(irm, ADAPTIVE_CURVE_IRM, string.concat(name, ": IRM"));
            assertEq(lltv, lltvs[i], string.concat(name, ": LLTV"));

            assertTrue(arm.supportedMarkets(address(market)), string.concat(name, ": registered on the WETH ARM"));
        }
    }

    /// @notice DeployManager replays a pending proposal until its execution is recorded in the
    ///         deployment metadata. Replaying it once it has been executed must be a no-op.
    function test_registrationProposalCanBeReplayed() external {
        address activeMarketBefore = arm.activeMarket();

        $048_DeployWETHMorphoBlueMarketsScript deployment = new $048_DeployWETHMorphoBlueMarketsScript();
        deployment.handleGovernanceProposal();

        for (uint256 i; i < markets.length; ++i) {
            assertTrue(arm.supportedMarkets(address(markets[i])), deploymentNames[i]);
        }
        assertEq(arm.activeMarket(), activeMarketBefore, "active market unchanged");
    }

    /// @notice Collection is permissionless so it can be automated without a Safe module, but rewards
    ///         still land on the 2/8 harvester and WETH on the ARM, whoever the caller is.
    function test_anyoneCollectsRewardsToHarvester() external {
        address caller = makeAddr("caller");
        address[] memory tokens = new address[](2);
        tokens[0] = Mainnet.MORPHO;
        tokens[1] = Mainnet.WETH;

        for (uint256 i; i < markets.length; ++i) {
            MorphoBlueMarket market = markets[i];
            uint256 harvesterBefore = IERC20(Mainnet.MORPHO).balanceOf(Mainnet.MULTISIG_2_OF_8);
            uint256 armBefore = weth.balanceOf(address(arm));
            deal(Mainnet.MORPHO, address(market), 100 ether);
            deal(Mainnet.WETH, address(market), 1 ether);

            vm.prank(caller);
            market.collectRewards(tokens);

            assertEq(
                IERC20(Mainnet.MORPHO).balanceOf(Mainnet.MULTISIG_2_OF_8) - harvesterBefore,
                100 ether,
                string.concat(deploymentNames[i], ": MORPHO to the 2/8")
            );
            assertEq(
                weth.balanceOf(address(arm)) - armBefore,
                1 ether,
                string.concat(deploymentNames[i], ": WETH to the ARM")
            );
            assertEq(
                IERC20(Mainnet.MORPHO).balanceOf(caller), 0, string.concat(deploymentNames[i], ": caller gets nothing")
            );
        }
    }

    function test_lifecycle_wstETH_965() external {
        _assertLifecycle(markets[0]);
    }

    function test_lifecycle_wstETH_945() external {
        _assertLifecycle(markets[1]);
    }

    function test_lifecycle_weETH_945() external {
        _assertLifecycle(markets[2]);
    }

    /// @dev Switch the ARM to `market`, allocate a fixed amount, accrue a day of interest and exit fully.
    function _assertLifecycle(MorphoBlueMarket market) internal {
        // 1. Switch from the current market (the MetaMorpho wrapper today) with a 100% ARM buffer
        //    (1e18 = 100%), so setActiveMarket redeems the whole previous position and deposits nothing.
        _setARMBuffer(1e18);
        _switchTo(market);
        assertEq(market.balanceOf(address(arm)), 0, "nothing deposited on activation");

        // 2. Allocate exactly ALLOCATION: the ARM holds its withdrawal reserve plus ALLOCATION, with a 0% buffer.
        _ensureIdleLiquidity(market);
        deal(Mainnet.WETH, address(arm), uint256(arm.reservedWithdrawLiquidity()) + ALLOCATION);
        _setARMBuffer(0);
        uint256 totalAssetsBefore = arm.totalAssets();

        (, int256 deposited) = arm.allocate();
        assertEq(deposited, int256(ALLOCATION), "deposited through the ARM");
        uint256 shares = market.balanceOf(address(arm));
        assertGt(shares, 0, "Morpho supply shares");
        assertApproxEqAbs(market.convertToAssets(shares), ALLOCATION, 2, "position value after deposit");
        assertApproxEqAbs(arm.totalAssets(), totalAssetsBefore, 2, "allocation valuation");

        // 3. One day later, the wrapper's projected value must match Morpho's own interest accrual.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 projected = market.convertToAssets(shares);
        assertGt(projected, ALLOCATION, "interest accrued");
        market.accrueInterest();
        assertEq(market.convertToAssets(shares), projected, "projected interest");
        assertEq(market.maxWithdraw(address(arm)), projected, "position fully withdrawable");

        // 4. Full exit: deactivating the market redeems every share for the projected value.
        uint256 cashBefore = weth.balanceOf(address(arm));
        vm.prank(arm.operator());
        arm.setActiveMarket(address(0));
        assertEq(arm.activeMarket(), address(0), "market deactivated");
        assertEq(market.balanceOf(address(arm)), 0, "no shares left");
        assertEq(weth.balanceOf(address(arm)), cashBefore + projected, "WETH received by the ARM");
        assertGe(arm.totalAssets() + 2, totalAssetsBefore, "round trip preserves assets");
    }

    /// @dev Activate `market` from whatever market the ARM is in. setActiveMarket redeems all of the
    ///      previous position, so liquidity is added behind it first if borrowers hold too much of it.
    function _switchTo(MorphoBlueMarket market) internal {
        address previous = arm.activeMarket();
        if (previous == address(market)) {
            // Already active: exit first so the lifecycle starts from an empty position.
            _ensureWithdrawable(previous);
            vm.prank(arm.operator());
            arm.setActiveMarket(address(0));
            previous = address(0);
        }
        if (previous != address(0)) _ensureWithdrawable(previous);

        vm.prank(arm.operator());
        arm.setActiveMarket(address(market));

        assertEq(arm.activeMarket(), address(market), "active market");
        if (previous != address(0)) {
            assertEq(IERC4626(previous).balanceOf(address(arm)), 0, "previous market fully redeemed");
        }
    }

    /// @dev Make the ARM's whole position in `activeMarket` withdrawable by supplying the shortfall
    ///      (plus a margin) to the Morpho Blue markets behind it.
    function _ensureWithdrawable(address activeMarket) internal {
        IERC4626 previousMarket = IERC4626(activeMarket);
        uint256 position = previousMarket.convertToAssets(previousMarket.balanceOf(address(arm)));
        uint256 withdrawable = previousMarket.maxWithdraw(address(arm));
        if (withdrawable >= position) return;

        uint256 amount = position - withdrawable + LIQUIDITY_MARGIN;
        for (uint256 i; i < markets.length; ++i) {
            if (activeMarket == address(markets[i])) {
                _supply(_marketParams(markets[i]), amount);
                return;
            }
        }

        // A MetaMorpho wrapper: the vault withdraws from each market of its withdraw queue in turn.
        // Supplying the shortfall to every one of them covers it whatever the vault holds in each.
        IMetaMorphoWithdrawQueue vault = IMetaMorphoWithdrawQueue(Abstract4626MarketWrapper(activeMarket).market());
        uint256 length = vault.withdrawQueueLength();
        for (uint256 i; i < length; ++i) {
            (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv) =
                IMorphoBlueMarketParams(Mainnet.MORPHO_BLUE).idToMarketParams(vault.withdrawQueue(i));
            _supply(MorphoMarketParams(loanToken, collateralToken, oracle, irm, lltv), amount);
        }
    }

    /// @dev Keep at least MIN_IDLE_LIQUIDITY unborrowed in `market` before the ARM supplies to it.
    function _ensureIdleLiquidity(MorphoBlueMarket market) internal {
        MorphoMarketState memory state = morpho.market(market.marketId());
        uint256 idle = uint256(state.totalSupplyAssets) - uint256(state.totalBorrowAssets);
        if (idle < MIN_IDLE_LIQUIDITY) _supply(_marketParams(market), MIN_IDLE_LIQUIDITY - idle);
    }

    /// @dev Supply WETH to a Morpho Blue market from a third-party liquidity provider.
    function _supply(MorphoMarketParams memory params, uint256 amount) internal {
        deal(Mainnet.WETH, liquidityProvider, amount);
        vm.startPrank(liquidityProvider);
        weth.approve(Mainnet.MORPHO_BLUE, amount);
        morpho.supply(params, amount, 0, liquidityProvider, "");
        vm.stopPrank();
    }

    function _marketParams(MorphoBlueMarket market) internal view returns (MorphoMarketParams memory) {
        (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv) = market.marketParams();
        return MorphoMarketParams(loanToken, collateralToken, oracle, irm, lltv);
    }

    function _setARMBuffer(uint256 armBuffer) internal {
        vm.prank(arm.operator());
        arm.setARMBuffer(armBuffer);
    }
}
