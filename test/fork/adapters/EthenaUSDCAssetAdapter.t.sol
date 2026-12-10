// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {AbstractARM} from "contracts/AbstractARM.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Resolver} from "script/deploy/helpers/Resolver.sol";
import {State} from "script/deploy/helpers/DeploymentTypes.sol";
import {$045_DeployUSDCEthenaAdaptersScript} from "script/deploy/mainnet/045_DeployUSDCEthenaAdaptersScript.s.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {IERC20, IStakedUSDe, IEthenaMinting, UserCooldown} from "contracts/Interfaces.sol";
import {Proxy} from "contracts/Proxy.sol";
import {EthenaUnstaker} from "contracts/EthenaUnstaker.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {AbstractEthenaUSDCAssetAdapter} from "contracts/adapters/AbstractEthenaUSDCAssetAdapter.sol";

interface IEthenaAdmin {
    function owner() external view returns (address);
    function grantRole(bytes32 role, address account) external;
    function addWhitelistedBenefactor(address benefactor) external;
    function setCooldownDuration(uint24 duration) external;
}

/// @notice Executes against real mainnet USDe, sUSDe and EthenaMinting code. Whitelisting and
///         privileged relayer execution are impersonated locally; no API calls or live orders are sent.
contract Fork_EthenaUSDCAssetAdapter_Test is Test {
    address internal constant LIVE_USDC_ARM = 0x9E3A7026E5767F2d7Ff5e83b0ed011005f45a170;

    struct ARMFlow {
        MultiAssetARM arm;
        AbstractEthenaUSDCAssetAdapter adapter;
        address base;
    }

    IEthenaMinting internal minting;
    USDeAssetAdapter internal usdeAdapter;
    SUSDeAssetAdapter internal susdeAdapter;

    function setUp() public {
        vm.createSelectFork("mainnet", 26_531_928);
        minting = IEthenaMinting(Mainnet.ETHENA_MINTING);
        usdeAdapter = USDeAssetAdapter(
            _proxy(address(new USDeAssetAdapter(address(this), Mainnet.USDE, Mainnet.USDC, address(minting))))
        );
        susdeAdapter = SUSDeAssetAdapter(
            _proxy(
                address(
                    new SUSDeAssetAdapter(address(this), Mainnet.USDE, Mainnet.USDC, address(minting), Mainnet.SUSDE)
                )
            )
        );
        IEthenaAdmin admin = IEthenaAdmin(address(minting));
        vm.startPrank(admin.owner());
        admin.grantRole(keccak256("REDEEMER_ROLE"), address(this));
        admin.addWhitelistedBenefactor(address(usdeAdapter));
        admin.addWhitelistedBenefactor(address(susdeAdapter));
        vm.stopPrank();
        deal(Mainnet.USDC, address(minting), 1_000_000e6);
    }

    function _proxy(address impl) internal returns (address) {
        Proxy proxy = new Proxy();
        proxy.initialize(
            impl, address(this), abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this)))
        );
        return address(proxy);
    }

    // The direct adapter tests use this fixture as the ARM. Full flows use the deployed ARM proxy.
    function baseAssetConfigs(address base) external view returns (AbstractARM.BaseAssetConfig memory config) {
        config.crossPrice = 0.999e36;
        config.adapter = base == Mainnet.USDE ? address(usdeAdapter) : address(susdeAdapter);
    }

    function _settle(AbstractEthenaUSDCAssetAdapter adapter, uint256 shares, uint256 usdeAmount) internal {
        IEthenaMinting.Order memory order = IEthenaMinting.Order(
            "RFQ-fork-only",
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            1,
            address(adapter),
            address(adapter),
            Mainnet.USDC,
            uint128(usdeAmount / 1e12),
            uint128(usdeAmount)
        );
        adapter.authorizeOrder(0, order);
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
        assertTrue(adapter.orderExecuted(0));
        uint256 beforeBalance = IERC20(Mainnet.USDC).balanceOf(address(this));
        (uint256 claimed,, uint256 received) = adapter.redeem(shares);
        assertEq(claimed, shares);
        assertEq(received, usdeAmount / 1e12);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(this)) - beforeBalance, received);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(adapter)), 0);
    }

    function test_DeploymentScript_RegistersAssetsWithZeroLimits() public {
        (MultiAssetARM arm, Resolver resolver, $045_DeployUSDCEthenaAdaptersScript deployment) = _deployARMAdapters();
        deployment.runFork(); // Registration remains idempotent on replay.
        _checkRegistration(
            arm,
            Mainnet.USDE,
            resolver.resolve("USDC_ARM_USDE_ADAPTER"),
            resolver.resolve("USDC_ARM_USDE_ADAPTER_IMPL"),
            true
        );
        _checkRegistration(
            arm,
            Mainnet.SUSDE,
            resolver.resolve("USDC_ARM_SUSDE_ADAPTER"),
            resolver.resolve("USDC_ARM_SUSDE_ADAPTER_IMPL"),
            false
        );
        _checkInitiallyDisabledSwaps(arm, IERC20(Mainnet.USDE));
        _checkInitiallyDisabledSwaps(arm, IERC20(Mainnet.SUSDE));
    }

    function test_OperatorCanUnwindEthenaHeadWithExistingARMImplementation() public {
        address existingImplementation = Proxy(payable(LIVE_USDC_ARM)).implementation();
        (MultiAssetARM arm, Resolver resolver,) = _deployARMAdapters();
        assertEq(Proxy(payable(address(arm))).implementation(), existingImplementation);
        address operator = arm.operator();
        USDeAssetAdapter adapter = USDeAssetAdapter(resolver.resolve("USDC_ARM_USDE_ADAPTER"));
        uint256 command = adapter.encodeUnwindClaim(0, bytes32(0));
        deal(Mainnet.USDE, address(arm), 1_000e18);
        vm.startPrank(operator);
        arm.requestBaseAssetRedeem(Mainnet.USDE, 1_000e18);
        (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived) =
            arm.claimBaseAssetRedeem(Mainnet.USDE, command);
        vm.stopPrank();
        assertEq(sharesClaimed, 1_000e18);
        assertEq(assetsExpected, 1_000e6);
        assertEq(assetsReceived, 0);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(arm)), 1_000e18);
        assertEq(adapter.nextPendingIndex(), 1);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(Mainnet.USDE);
        assertEq(pending, 0);
    }

    function _deployARMAdapters()
        internal
        returns (MultiAssetARM arm, Resolver resolver, $045_DeployUSDCEthenaAdaptersScript deployment)
    {
        resolver = Resolver(address(uint160(uint256(keccak256("Resolver")))));
        vm.etch(address(resolver), address(new Resolver()).code);
        resolver.setState(State.FORK_TEST);
        resolver.addContract("USDC_ARM", LIVE_USDC_ARM);
        deployment = new $045_DeployUSDCEthenaAdaptersScript();
        deployment.run();
        arm = MultiAssetARM(payable(LIVE_USDC_ARM));
    }

    function _checkRegistration(
        MultiAssetARM arm,
        address base,
        address adapter,
        address implementation,
        bool expectedPegged
    ) internal view {
        {
            (
                uint128 buyPrice,
                uint128 sellPrice,
                uint128 buyRemaining,
                uint128 sellRemaining,
                uint128 crossPrice,
                uint128 pending,
                bool pegged,,
                address registeredAdapter
            ) = arm.baseAssetConfigs(base);
            assertEq(buyPrice, 0.998e36);
            assertEq(sellPrice, 1e36);
            assertEq(buyRemaining, 0);
            assertEq(sellRemaining, 0);
            assertEq(crossPrice, 0.999e36);
            assertEq(pending, 0);
            assertEq(pegged, expectedPegged);
            assertEq(registeredAdapter, adapter);
        }
        assertEq(Proxy(payable(adapter)).implementation(), implementation);
        AbstractEthenaUSDCAssetAdapter ethenaAdapter = AbstractEthenaUSDCAssetAdapter(adapter);
        assertEq(ethenaAdapter.owner(), arm.owner());
        assertEq(ethenaAdapter.operator(), Mainnet.ARM_TALOS_RELAYER);
        assertEq(ethenaAdapter.asset(), Mainnet.USDC);
        assertEq(IERC20(base).allowance(address(arm), adapter), type(uint256).max);
    }

    function _checkInitiallyDisabledSwaps(MultiAssetARM arm, IERC20 base) internal {
        IERC20 usdc = IERC20(Mainnet.USDC);
        deal(address(usdc), address(arm), arm.reservedWithdrawLiquidity() + 1_000_000e6);
        deal(address(usdc), address(this), 100e6);
        deal(address(base), address(arm), 1_000e18);
        deal(address(base), address(this), 100e18);
        base.approve(address(arm), 100e18);
        usdc.approve(address(arm), 100e6);
        vm.expectRevert(AbstractARM.InsufficientLiquidity.selector);
        arm.swapExactTokensForTokens(base, usdc, 100e18, 0, address(this));
        vm.expectRevert(AbstractARM.InsufficientLiquidity.selector);
        arm.swapExactTokensForTokens(usdc, base, 100e6, 0, address(this));
    }

    function test_USDe_EthenaSettlement() public {
        deal(Mainnet.USDE, address(this), 100e18);
        IERC20(Mainnet.USDE).approve(address(usdeAdapter), 100e18);
        usdeAdapter.requestRedeem(100e18);
        _settle(usdeAdapter, 100e18, 100e18);
    }

    function test_SUSDe_ZeroDay_EthenaSettlement() public {
        vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
        IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(0);
        deal(Mainnet.SUSDE, address(this), 100e18);
        IERC20(Mainnet.SUSDE).approve(address(susdeAdapter), 100e18);
        IStakedUSDe susde = IStakedUSDe(Mainnet.SUSDE);
        uint256 underlying = susde.previewRedeem(100e18);
        // The pinned fork quotes a three-digit USDe amount with six places of RFQ precision.
        assertGe(underlying, 100e18);
        assertLt(underlying, 1_000e18);
        uint256 rounded = underlying / 1e12 * 1e12;
        uint256 previewShares = susde.previewWithdraw(rounded);
        uint256 beforeUSDe = IERC20(Mainnet.USDE).balanceOf(address(this));

        (uint256 shares, uint256 assetsExpected) = susdeAdapter.requestRedeem(100e18);

        assertEq(shares, previewShares, "actual shares burned");
        assertLt(shares, 100e18, "rounding keeps some sUSDe");
        assertEq(susde.balanceOf(address(this)), 100e18 - shares, "unused sUSDe retained");
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(this)), beforeUSDe, "no USDe remainder");
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(susdeAdapter)), rounded, "exact USDe received");
        assertEq(assetsExpected, rounded / 1e12, "queued USDC value");
        _settle(susdeAdapter, shares, rounded);
    }

    function test_SUSDe_NativeCooldown_EthenaSettlement() public {
        vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
        IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(1 days);
        (uint256 shares, uint256 amount) = _queueNativeCooldown();
        vm.warp(block.timestamp + 1 days);
        susdeAdapter.claimUnstake(0);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(susdeAdapter)), amount);
        _settle(susdeAdapter, shares, amount);
    }

    function test_SUSDe_NativeCooldown_ClonesMatureIndependently() public {
        vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
        IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(1 days);
        deal(Mainnet.SUSDE, address(this), 200e18);
        IERC20(Mainnet.SUSDE).approve(address(susdeAdapter), 200e18);

        susdeAdapter.requestRedeem(100e18);
        vm.warp(block.timestamp + 1 hours);
        susdeAdapter.requestRedeem(100e18);

        (,, uint256 firstAmount, address firstUnstaker,,,) = susdeAdapter.requests(0);
        (,, uint256 secondAmount, address secondUnstaker,,,) = susdeAdapter.requests(1);
        assertNotEq(firstUnstaker, secondUnstaker);
        assertEq(EthenaUnstaker(firstUnstaker).arm(), address(susdeAdapter));
        assertEq(EthenaUnstaker(secondUnstaker).arm(), address(susdeAdapter));
        IStakedUSDe susde = IStakedUSDe(Mainnet.SUSDE);
        UserCooldown memory first = susde.cooldowns(firstUnstaker);
        UserCooldown memory second = susde.cooldowns(secondUnstaker);
        assertEq(second.cooldownEnd, first.cooldownEnd + 1 hours);

        IERC20 usde = IERC20(Mainnet.USDE);
        vm.warp(first.cooldownEnd);
        susdeAdapter.claimUnstake(0);
        assertEq(usde.balanceOf(address(susdeAdapter)), firstAmount);
        vm.expectRevert(bytes4(keccak256("InvalidCooldown()")));
        susdeAdapter.claimUnstake(1);

        vm.warp(second.cooldownEnd);
        susdeAdapter.claimUnstake(1);
        assertEq(usde.balanceOf(address(susdeAdapter)), firstAmount + secondAmount);
    }

    function test_SUSDe_NativeCooldown_EthenaSettlementAfterCooldownIsDisabled() public {
        IEthenaAdmin admin = IEthenaAdmin(Mainnet.SUSDE);
        vm.prank(admin.owner());
        admin.setCooldownDuration(1 days);
        (uint256 shares, uint256 amount) = _queueNativeCooldown();

        vm.prank(admin.owner());
        admin.setCooldownDuration(0);
        susdeAdapter.claimUnstake(0);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(susdeAdapter)), amount);
        _settle(susdeAdapter, shares, amount);
    }

    function _queueNativeCooldown() internal returns (uint256 shares, uint256 amount) {
        IStakedUSDe susde = IStakedUSDe(Mainnet.SUSDE);
        deal(Mainnet.SUSDE, address(this), 100e18);
        susde.approve(address(susdeAdapter), 100e18);
        uint256 underlying = susde.previewRedeem(100e18);
        // The pinned fork quotes a three-digit USDe amount with six places of RFQ precision.
        assertGe(underlying, 100e18);
        assertLt(underlying, 1_000e18);
        uint256 rounded = underlying / 1e12 * 1e12;
        uint256 expectedShares = susde.previewWithdraw(rounded);

        (shares,) = susdeAdapter.requestRedeem(100e18);
        (uint256 queuedShares,, uint256 queuedAmount, address unstaker,,,) = susdeAdapter.requests(0);

        assertEq(shares, expectedShares);
        assertEq(queuedShares, shares);
        assertLt(shares, 100e18, "rounding keeps some sUSDe");
        assertEq(susde.balanceOf(address(this)), 100e18 - shares);
        assertEq(susde.balanceOf(unstaker), 0, "all transferred shares burned");
        assertEq(queuedAmount, rounded);
        assertEq(susde.cooldowns(unstaker).underlyingAmount, rounded);
        return (shares, rounded);
    }

    function test_SUSDe_ZeroDay_RejectsUnwindWithUnequalCrossPrices() public {
        _testSUSDeRejectsUnwind(1);
    }

    function test_SUSDe_NativeCooldown_RejectsUnwindWithUnequalCrossPrices() public {
        _testSUSDeRejectsUnwind(2);
    }

    function _testSUSDeRejectsUnwind(uint256 mode) internal {
        ARMFlow memory flow = _prepareARMFlow(mode, 1);
        vm.prank(flow.arm.owner());
        flow.arm.setCrossPrice(Mainnet.USDE, 1e36);
        IEthenaMinting.Order memory order = _authorize(flow, 0, 1);
        bytes32 orderHash = minting.hashOrder(order);
        uint256 expected = order.usde_amount / 1e12;
        assertEq(_pending(flow), expected);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(flow.adapter)), order.usde_amount);

        // Use the command format that the previous sUSDe implementation accepted.
        uint256 command =
            (uint256(1) << 255) | uint256(keccak256(abi.encode(address(flow.adapter), uint256(0), orderHash)));
        uint256 beforeAssets = flow.arm.totalAssets();
        uint256 beforeUSDe = IERC20(Mainnet.USDE).balanceOf(address(flow.arm));
        vm.prank(flow.arm.operator());
        vm.expectRevert("Adapter: order not executed");
        flow.arm.claimBaseAssetRedeem(Mainnet.SUSDE, command);
        assertEq(flow.arm.totalAssets(), beforeAssets);
        assertEq(_pending(flow), expected);
        assertEq(flow.adapter.nextPendingIndex(), 0);
        assertTrue(flow.adapter.approvedOrders(orderHash));
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(flow.adapter)), order.usde_amount);

        _execute(order);
        _claimAndCheck(flow, _requestedShares(flow, 0), expected, order.collateral_amount);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(flow.arm)), beforeUSDe);
        assertEq(_pending(flow), 0);
    }

    function test_USDe_FullARMFlow_RespectsCrossPrice() public {
        _testFullARMFlow(0);
    }

    function test_SUSDe_ZeroDay_FullARMFlow_RespectsCrossPrice() public {
        _testFullARMFlow(1);
    }

    function test_SUSDe_NativeCooldown_FullARMFlow_RespectsCrossPrice() public {
        _testFullARMFlow(2);
    }

    function _testFullARMFlow(uint256 mode) internal {
        ARMFlow memory flow = _prepareARMFlow(mode, 1);
        uint256 beforeAssets = flow.arm.totalAssets();
        uint256 beforeCash = IERC20(Mainnet.USDC).balanceOf(address(flow.arm));
        IEthenaMinting.Order memory order = _authorize(flow, 0, 1);
        _execute(order);
        assertTrue(flow.adapter.orderExecuted(0));
        // Settlement is held by the adapter until the ARM claims; its pending valuation is unchanged.
        assertEq(flow.arm.totalAssets(), beforeAssets);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.arm)), beforeCash);
        _claimAndCheck(flow, _requestedShares(flow, 0), order.usde_amount / 1e12, order.collateral_amount);
        assertEq(
            flow.arm.totalAssets(),
            beforeAssets + order.collateral_amount - (uint256(order.usde_amount) / 1e12) * 999 / 1_000
        );
        assertEq(_pending(flow), 0);
        assertEq(flow.adapter.nextPendingIndex(), 1);
        _assertRequestCleared(flow.adapter, 0);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(flow.adapter)), 0);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), 0);
        assertFalse(flow.adapter.approvedOrders(minting.hashOrder(order)));
    }

    function test_USDe_OutOfOrderSettlement_FIFOAndBatchClaims() public {
        _testFIFO(0);
    }

    function test_SUSDe_ZeroDay_OutOfOrderSettlement_FIFOAndBatchClaims() public {
        _testFIFO(1);
    }

    function test_SUSDe_NativeCooldown_OutOfOrderSettlement_FIFOAndBatchClaims() public {
        _testFIFO(2);
    }

    function _testFIFO(uint256 mode) internal {
        ARMFlow memory flow = _prepareARMFlow(mode, 3);
        IEthenaMinting.Order memory first = _authorize(flow, 0, 1);
        IEthenaMinting.Order memory second = _authorize(flow, 1, 2);
        IEthenaMinting.Order memory third = _authorize(flow, 2, 3);
        _execute(second);
        _execute(third);
        uint256 pending = _pending(flow);
        uint256 beforeAssets = flow.arm.totalAssets();
        uint256 beforeCash = IERC20(Mainnet.USDC).balanceOf(address(flow.arm));
        uint256 heldUSDC = uint256(second.collateral_amount) + third.collateral_amount;
        uint256 firstShares = _requestedShares(flow, 0);
        vm.prank(flow.arm.owner());
        vm.expectRevert("Adapter: order not executed");
        flow.arm.claimBaseAssetRedeem(flow.base, firstShares);
        assertEq(flow.adapter.nextPendingIndex(), 0);
        assertEq(_pending(flow), pending);
        assertEq(flow.arm.totalAssets(), beforeAssets);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.arm)), beforeCash);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), heldUSDC);

        _execute(first);
        // A partial second request must roll back even after redeem() processes the first request.
        vm.prank(flow.arm.owner());
        vm.expectRevert("Adapter: invalid redeem amount");
        flow.arm.claimBaseAssetRedeem(flow.base, firstShares + 1);
        assertEq(flow.adapter.nextPendingIndex(), 0);
        assertEq(_pending(flow), pending);
        assertTrue(flow.adapter.approvedOrders(minting.hashOrder(first)));
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), heldUSDC + first.collateral_amount);

        _claimAndCheck(flow, firstShares, first.usde_amount / 1e12, first.collateral_amount);
        assertEq(flow.adapter.nextPendingIndex(), 1);
        assertEq(_pending(flow), pending - first.usde_amount / 1e12);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), heldUSDC);
        _assertRequestCleared(flow.adapter, 0);
        assertTrue(flow.adapter.approvedOrders(minting.hashOrder(second)));
        assertTrue(flow.adapter.approvedOrders(minting.hashOrder(third)));

        uint256 remainingShares = _requestedShares(flow, 1) + _requestedShares(flow, 2);
        _claimAndCheck(flow, remainingShares, uint256(second.usde_amount) / 1e12 + third.usde_amount / 1e12, heldUSDC);
        assertEq(flow.adapter.nextPendingIndex(), 3);
        assertEq(_pending(flow), 0);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), 0);
        _assertRequestCleared(flow.adapter, 1);
        _assertRequestCleared(flow.adapter, 2);
        assertFalse(flow.adapter.approvedOrders(minting.hashOrder(second)));
        assertFalse(flow.adapter.approvedOrders(minting.hashOrder(third)));
        assertEq(flow.arm.totalAssets(), beforeAssets + first.collateral_amount + heldUSDC - pending * 999 / 1_000);
    }

    function test_USDe_CancellationExpiryAndReplay() public {
        _testCancellationExpiryAndReplay(0);
    }

    function test_SUSDe_ZeroDay_CancellationExpiryAndReplay() public {
        _testCancellationExpiryAndReplay(1);
    }

    function test_SUSDe_NativeCooldown_CancellationExpiryAndReplay() public {
        _testCancellationExpiryAndReplay(2);
    }

    function _testCancellationExpiryAndReplay(uint256 mode) internal {
        ARMFlow memory flow = _prepareARMFlow(mode, 1);
        IEthenaMinting.Order memory cancelled = _authorize(flow, 0, 1);
        bytes32 cancelledHash = minting.hashOrder(cancelled);
        vm.prank(flow.adapter.operator());
        flow.adapter.cancelOrder(0, cancelledHash);
        assertEq(flow.adapter.isValidSignature(minting.hashOrder(cancelled), ""), bytes4(0xffffffff));
        vm.expectRevert(bytes4(keccak256("InvalidEIP1271Signature()")));
        _execute(cancelled);
        minting.verifyNonce(address(flow.adapter), cancelled.nonce);
        assertFalse(flow.adapter.orderExecuted(0));

        IEthenaMinting.Order memory expired = _authorize(flow, 0, 2);
        uint256 shares = _requestedShares(flow, 0);
        bytes32 expiredHash = minting.hashOrder(expired);
        vm.warp(uint256(expired.expiry) + 1);
        vm.expectRevert(bytes4(keccak256("SignatureExpired()")));
        _execute(expired);
        minting.verifyNonce(address(flow.adapter), expired.nonce);
        assertFalse(flow.adapter.orderExecuted(0));
        assertTrue(flow.adapter.approvedOrders(minting.hashOrder(expired)));
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(flow.adapter)), expired.usde_amount);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), 0);
        assertEq(_pending(flow), expired.usde_amount / 1e12);
        assertEq(flow.adapter.nextPendingIndex(), 0);
        vm.prank(flow.arm.owner());
        vm.expectRevert("Adapter: order not executed");
        flow.arm.claimBaseAssetRedeem(flow.base, shares);

        vm.prank(flow.adapter.operator());
        flow.adapter.cancelOrder(0, expiredHash);
        IEthenaMinting.Order memory replacement = _authorize(flow, 0, 3);
        bytes32 replacementHash = minting.hashOrder(replacement);
        uint256 pending = _pending(flow);
        vm.prank(flow.adapter.operator());
        vm.expectRevert("Adapter: order changed");
        flow.adapter.cancelOrder(0, expiredHash);
        assertTrue(flow.adapter.approvedOrders(replacementHash));
        assertEq(_pending(flow), pending);
        _execute(replacement);
        assertTrue(flow.adapter.orderExecuted(0));
        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        _execute(replacement);
        vm.prank(flow.adapter.operator());
        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        flow.adapter.cancelOrder(0, replacementHash);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.adapter)), replacement.collateral_amount);
        _claimAndCheck(flow, shares, replacement.usde_amount / 1e12, replacement.collateral_amount);
        assertEq(_pending(flow), 0);
        _assertRequestCleared(flow.adapter, 0);
        vm.prank(flow.arm.owner());
        vm.expectRevert("Adapter: redeem exceeds claimable");
        flow.arm.claimBaseAssetRedeem(flow.base, 100e18);
    }

    function test_USDe_CrossPriceIncreaseInvalidatesAuthorizedQuote() public {
        _testCrossPriceIncrease(0);
    }

    function test_SUSDe_ZeroDay_CrossPriceIncreaseInvalidatesAuthorizedQuote() public {
        _testCrossPriceIncrease(1);
    }

    function test_SUSDe_NativeCooldown_CrossPriceIncreaseInvalidatesAuthorizedQuote() public {
        _testCrossPriceIncrease(2);
    }

    function _testCrossPriceIncrease(uint256 mode) internal {
        ARMFlow memory flow = _prepareARMFlow(mode, 1);
        IEthenaMinting.Order memory order = _authorize(flow, 0, 1);
        uint256 gross = order.usde_amount / 1e12;
        bytes32 hash = minting.hashOrder(order);
        vm.prank(flow.arm.owner());
        flow.arm.setCrossPrice(flow.base, 1e36);
        assertEq(flow.adapter.minimumRedeemUSDC(0), gross);
        assertEq(_pending(flow), gross);
        assertEq(flow.adapter.isValidSignature(hash, ""), bytes4(0xffffffff));
        vm.expectRevert(bytes4(keccak256("InvalidEIP1271Signature()")));
        _execute(order);

        vm.startPrank(flow.adapter.operator());
        flow.adapter.cancelOrder(0, hash);
        order.order_id = "RFQ-requoted-at-par";
        order.nonce = 2;
        order.collateral_amount = uint128(gross);
        flow.adapter.authorizeOrder(0, order);
        vm.stopPrank();
        _execute(order);
        uint256 beforeAssets = flow.arm.totalAssets();
        _claimAndCheck(flow, _requestedShares(flow, 0), gross, gross);
        assertEq(flow.arm.totalAssets(), beforeAssets);
        assertEq(_pending(flow), 0);
    }

    function test_USDe_ClaimRemainsAvailableAfterCrossPriceIncreases() public {
        ARMFlow memory flow = _prepareARMFlow(0, 1);
        IEthenaMinting.Order memory order = _authorize(flow, 0, 1);
        _execute(order);

        vm.prank(flow.arm.owner());
        flow.arm.setCrossPrice(flow.base, 1e36);
        uint256 beforeAssets = flow.arm.totalAssets();
        uint256 gross = order.usde_amount / 1e12;
        _claimAndCheck(flow, _requestedShares(flow, 0), gross, order.collateral_amount);
        assertEq(flow.arm.totalAssets(), beforeAssets + order.collateral_amount - gross);
        assertEq(_pending(flow), 0);
    }

    /// @dev Mode 0 uses USDe; modes 1 and 2 use zero-day and one-day native sUSDe withdrawals.
    function _prepareARMFlow(uint256 mode, uint256 count) internal returns (ARMFlow memory flow) {
        (MultiAssetARM arm, Resolver resolver,) = _deployARMAdapters();
        flow.arm = arm;
        flow.base = mode == 0 ? Mainnet.USDE : Mainnet.SUSDE;
        flow.adapter = AbstractEthenaUSDCAssetAdapter(
            resolver.resolve(mode == 0 ? "USDC_ARM_USDE_ADAPTER" : "USDC_ARM_SUSDE_ADAPTER")
        );
        vm.prank(IEthenaAdmin(address(minting)).owner());
        IEthenaAdmin(address(minting)).addWhitelistedBenefactor(address(flow.adapter));
        if (mode != 0) {
            vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
            IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
        }
        deal(flow.base, address(arm), 100e18 * count);
        uint256 beforeAssets = arm.totalAssets();
        uint256 expectedPending;
        for (uint256 i; i < count; ++i) {
            uint256 grossAssets = flow.adapter.convertToAssets(100e18);
            _requestAndCheckShares(flow, i, grossAssets);
            expectedPending += grossAssets;
            assertEq(_pending(flow), expectedPending);
            // Splitting sUSDe valuation into several requests can round by one USDC atomic unit per request.
            assertApproxEqAbs(arm.totalAssets(), beforeAssets, count);
        }
        if (mode == 0) assertEq(IERC20(flow.base).balanceOf(address(arm)), 0);
        if (mode == 2) {
            vm.warp(block.timestamp + 1 days);
            for (uint256 i; i < count; ++i) {
                vm.prank(flow.adapter.operator());
                SUSDeAssetAdapter(address(flow.adapter)).claimUnstake(i);
            }
        }
    }

    function _requestAndCheckShares(ARMFlow memory flow, uint256 id, uint256 expected) internal {
        IERC20 base = IERC20(flow.base);
        uint256 baseBalanceBefore = base.balanceOf(address(flow.arm));
        vm.prank(flow.arm.operator());
        (uint256 sharesRequested, uint256 assetsExpected) = flow.arm.requestBaseAssetRedeem(flow.base, 100e18);
        assertGt(sharesRequested, 0, "shares requested");
        assertLe(sharesRequested, 100e18, "requested share limit");
        assertEq(base.balanceOf(address(flow.arm)), baseBalanceBefore - sharesRequested);
        assertEq(_requestedShares(flow, id), sharesRequested, "queued shares");
        assertEq(assetsExpected, expected);
    }

    function _authorize(ARMFlow memory flow, uint256 id, uint128 nonce)
        internal
        returns (IEthenaMinting.Order memory order)
    {
        (,, uint256 amount,,,,) = flow.adapter.requests(id);
        order = IEthenaMinting.Order(
            string.concat("RFQ-fork-", vm.toString(nonce)),
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            nonce,
            address(flow.adapter),
            address(flow.adapter),
            Mainnet.USDC,
            uint128(amount * 9_995 / (10_000 * 1e12)), // 5 bps discount = 0.05%.
            uint128(amount)
        );
        vm.prank(flow.adapter.operator());
        flow.adapter.authorizeOrder(id, order);
    }

    function _execute(IEthenaMinting.Order memory order) internal {
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
    }

    function _requestedShares(ARMFlow memory flow, uint256 id) internal view returns (uint256 shares) {
        (shares,,,,,,) = flow.adapter.requests(id);
    }

    function _pending(ARMFlow memory flow) internal view returns (uint256 pending) {
        (,,,,, pending,,,) = flow.arm.baseAssetConfigs(flow.base);
    }

    function _claimAndCheck(ARMFlow memory flow, uint256 shares, uint256 expected, uint256 received) internal {
        uint256 beforeCash = IERC20(Mainnet.USDC).balanceOf(address(flow.arm));
        vm.prank(flow.arm.operator());
        (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived) =
            flow.arm.claimBaseAssetRedeem(flow.base, shares);
        assertEq(sharesClaimed, shares);
        assertEq(assetsExpected, expected);
        assertEq(assetsReceived, received);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(flow.arm)), beforeCash + received);
    }

    function _assertRequestCleared(AbstractEthenaUSDCAssetAdapter adapter, uint256 id) internal view {
        (
            uint256 shares,
            uint256 expected,
            uint256 amount,
            address unstaker,
            bytes32 hash,
            uint128 nonce,
            uint128 quote
        ) = adapter.requests(id);
        assertEq(shares, 0);
        assertEq(expected, 0);
        assertEq(amount, 0);
        assertEq(unstaker, address(0));
        assertEq(hash, bytes32(0));
        assertEq(nonce, 0);
        assertEq(quote, 0);
    }
}
