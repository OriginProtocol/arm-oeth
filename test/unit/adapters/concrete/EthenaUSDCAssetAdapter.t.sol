// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {MockERC20} from "@solmate/test/utils/mocks/MockERC20.sol";
import {IERC20, IEthenaMinting} from "contracts/Interfaces.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Proxy} from "contracts/Proxy.sol";
import {OwnableOperable} from "contracts/OwnableOperable.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {MockStakedUSDe} from "../mocks/MockStakedUSDe.sol";
import {MockEthenaMinting} from "../mocks/MockEthenaMinting.sol";

contract Unit_EthenaUSDCAssetAdapter_Test is Test {
    uint256 internal constant UNWIND_CLAIM_FLAG = 1 << 255;

    enum SettlementFailure {
        Paused,
        WhitelistRevoked,
        RelayerRevoked,
        InsufficientLiquidity
    }

    MockERC20 internal usde;
    MockERC20 internal usdc;
    MockStakedUSDe internal susde;
    MockEthenaMinting internal minting;
    MultiAssetARM internal arm;
    USDeAssetAdapter internal usdeAdapter;
    SUSDeAssetAdapter internal susdeAdapter;
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(1 days);
        usde = new MockERC20("USDe", "USDe", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        susde = new MockStakedUSDe(address(usde));
        minting = new MockEthenaMinting(address(usde));
        usdc.mint(address(minting), 1_000_000e6);
        usde.mint(address(susde), 1_000_000e18);
        susde.setRate(1.25e18);

        arm = _deployARM();

        usdeAdapter = USDeAssetAdapter(
            _proxy(address(new USDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting))))
        );
        susdeAdapter = SUSDeAssetAdapter(
            _susdeProxy(address(new SUSDeAssetAdapter(address(arm), address(usde), address(usdc), address(susde))))
        );
        arm.addBaseAsset(address(usde), address(usdeAdapter), 0.998e36, 1e36, 1_000_000e6, 1_000_000e18, 0.999e36, true);
        arm.addBaseAsset(
            address(susde), address(susdeAdapter), 0.998e36, 1e36, 1_000_000e6, 1_000_000e18, 0.999e36, false
        );
        minting.setWhitelisted(address(usdeAdapter));
    }

    function _deployARM() internal returns (MultiAssetARM newArm) {
        Proxy armProxy = new Proxy();
        MultiAssetARM armImpl = new MultiAssetARM(address(usdc), 10 minutes, 1e6, 100e6);
        usdc.mint(address(this), 100_000e6);
        usdc.approve(address(armProxy), type(uint256).max);
        armProxy.initialize(
            address(armImpl),
            address(this),
            abi.encodeCall(
                MultiAssetARM.initialize, ("USDC ARM", "ARM-USDC", address(this), 0, address(this), address(0))
            )
        );
        newArm = MultiAssetARM(payable(address(armProxy)));
        newArm.deposit(10_000e6);
    }

    function _proxy(address impl) internal returns (address) {
        Proxy proxy = new Proxy();
        proxy.initialize(impl, address(this), abi.encodeCall(USDeAssetAdapter.initialize, (address(this))));
        return address(proxy);
    }

    function _susdeProxy(address impl) internal returns (address) {
        Proxy proxy = new Proxy();
        proxy.initialize(impl, address(this), abi.encodeCall(SUSDeAssetAdapter.initialize, ()));
        return address(proxy);
    }

    function _order(USDeAssetAdapter adapter, uint128 amount, uint128 received, uint128 nonce)
        internal
        view
        returns (IEthenaMinting.Order memory)
    {
        return IEthenaMinting.Order(
            "RFQ-test",
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            nonce,
            address(adapter),
            address(adapter),
            address(usdc),
            received,
            amount
        );
    }

    function _execute(IEthenaMinting.Order memory order) internal {
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
    }

    function _settle(USDeAssetAdapter adapter, uint256 id, uint128 amount, uint128 received) internal {
        IEthenaMinting.Order memory order = _order(adapter, amount, received, uint128(id + 1));
        adapter.authorizeOrder(id, order);
        _execute(order);
        assertTrue(adapter.orderExecuted(id));
    }

    function test_OperatorUnwindsUnexecutedHeadAndClaimsSettledTail() public {
        usde.mint(address(arm), 300e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        (, uint256 tailExpected) = arm.requestBaseAssetRedeem(address(usde), 200e18);
        IEthenaMinting.Order memory head = _order(usdeAdapter, 100e18, 99.9e6, 1);
        bytes32 headHash = minting.hashOrder(head);
        usdeAdapter.authorizeOrder(0, head);
        _settle(usdeAdapter, 1, 200e18, 199.9e6);
        uint256 headCommand = UNWIND_CLAIM_FLAG | 0;

        address operator = makeAddr("ARM operator");
        arm.setOperator(operator);
        vm.prank(stranger);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        arm.claimBaseAssetRedeem(address(usde), headCommand);
        vm.prank(operator);
        vm.expectRevert("Adapter: only ARM");
        usdeAdapter.redeem(headCommand);

        vm.startPrank(operator);
        vm.expectRevert("Adapter: head changed");
        arm.claimBaseAssetRedeem(address(usde), UNWIND_CLAIM_FLAG | 1);
        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(address(usde), 300e18);

        uint256 assetsBefore = arm.totalAssets();
        arm.claimBaseAssetRedeem(address(usde), headCommand);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        assertEq(arm.totalAssets(), assetsBefore);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(usde));
        assertEq(pending, tailExpected);
        assertEq(usdeAdapter.nextPendingIndex(), 1);
        (uint256 headShares,,,) = usdeAdapter.requests(0);
        assertEq(headShares, 0);
        assertFalse(usdeAdapter.isValidSignature(headHash, "") == IERC1271.isValidSignature.selector);
        assertTrue(usdeAdapter.reservedNonces(1));

        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        arm.claimBaseAssetRedeem(address(usde), UNWIND_CLAIM_FLAG | 1);
        (,, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 200e18);
        assertEq(received, 199.9e6);
        vm.stopPrank();
    }

    function test_SUSDe_RequiresUSDeRegistrationBeforeRequestingWithdrawal() public {
        MultiAssetARM newArm = _deployARM();
        Proxy proxy = new Proxy();
        SUSDeAssetAdapter adapter = new SUSDeAssetAdapter(address(newArm), address(usde), address(usdc), address(susde));
        proxy.initialize(address(adapter), address(this), abi.encodeCall(SUSDeAssetAdapter.initialize, ()));
        adapter = SUSDeAssetAdapter(address(proxy));
        newArm.addBaseAsset(address(susde), address(adapter), 0.998e36, 1e36, 0, 0, 0.999e36, false);
        susde.mint(address(newArm), 80e18);
        uint256 nav = newArm.totalAssets();

        assertGt(susde.cooldownDuration(), 0);
        vm.expectRevert("Adapter: USDe not registered");
        newArm.requestBaseAssetRedeem(address(susde), 80e18);

        susde.setCooldownDuration(0);
        vm.expectRevert("Adapter: USDe not registered");
        newArm.requestBaseAssetRedeem(address(susde), 80e18);

        assertEq(adapter.totalRequests(), 0);
        assertEq(newArm.totalAssets(), nav);
        assertEq(susde.balanceOf(address(newArm)), 80e18);
        (,,,,, uint128 pending,,,) = newArm.baseAssetConfigs(address(susde));
        assertEq(pending, 0);

        address newUSDeAdapter =
            _proxy(address(new USDeAssetAdapter(address(newArm), address(usde), address(usdc), address(minting))));
        newArm.addBaseAsset(address(usde), newUSDeAdapter, 0.998e36, 1e36, 0, 0, 0.999e36, true);
        newArm.requestBaseAssetRedeem(address(susde), 80e18);
        assertEq(usde.balanceOf(address(newArm)), 100e18);
        assertEq(newArm.totalAssets(), nav);
    }

    function test_SUSDe_MatureClaimClearsPendingWhileUSDeQuoteIsBelowFloor() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        vm.expectRevert("Adapter: below cross price");
        usdeAdapter.authorizeOrder(0, _order(usdeAdapter, 100e18, 99.8e6, 1));

        susde.mint(address(arm), 80e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertFalse(susdeAdapter.isClaimable(0));
        vm.expectRevert("MockSUSDe: invalid cooldown");
        arm.claimBaseAssetRedeem(address(susde), 80e18);

        vm.warp(block.timestamp + 7 days);
        assertTrue(susdeAdapter.isClaimable(0));
        uint256 nav = arm.totalAssets();
        uint256 cash = usdc.balanceOf(address(arm));
        (uint256 shares, uint256 expected, uint256 received) = arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(shares, 80e18);
        assertEq(expected, 100e6);
        assertEq(received, 0);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        assertEq(usdc.balanceOf(address(arm)), cash);
        assertEq(arm.totalAssets(), nav);
        assertEq(susdeAdapter.nextPendingIndex(), 1);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(susde));
        assertEq(pending, 0);
        assertEq(usdeAdapter.nextPendingIndex(), 0);

        arm.requestBaseAssetRedeem(address(usde), 100e18);
        _settle(usdeAdapter, 0, 100e18, 99.9e6);
        _settle(usdeAdapter, 1, 100e18, 99.9e6);
        arm.claimBaseAssetRedeem(address(usde), 200e18);
        assertEq(usdc.balanceOf(address(arm)) - cash, 199.8e6);
    }

    function test_USDe_RequestSettleClaim_AtCrossPricePreservesNAV() public {
        usde.mint(address(arm), 100e18);
        uint256 beforeAssets = arm.totalAssets();
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(usde), 100e18);
        assertEq(shares, 100e18);
        assertEq(expected, 100e6);
        assertEq(arm.totalAssets(), beforeAssets);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 99.9e6, 1);
        bytes32 orderHash = minting.hashOrder(order);
        vm.expectEmit(true, true, false, true, address(usdeAdapter));
        emit USDeAssetAdapter.OrderAuthorized(
            0, orderHash, order.nonce, order.collateral_amount, order.expiry, order.order_id
        );
        _settle(usdeAdapter, 0, 100e18, 99.9e6);
        uint256 beforeCash = usdc.balanceOf(address(arm));
        (uint256 claimed, uint256 originalExpected, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 100e18);
        assertEq(claimed, 100e18);
        assertEq(originalExpected, 100e6);
        assertEq(received, 99.9e6);
        assertEq(usdc.balanceOf(address(arm)) - beforeCash, received);
        assertEq(arm.totalAssets(), beforeAssets);
        assertEq(usdeAdapter.nextPendingIndex(), 1);
        assertEq(usde.balanceOf(address(usdeAdapter)), 0);
        vm.expectRevert("Adapter: redeem exceeds claimable");
        arm.claimBaseAssetRedeem(address(usde), 100e18);
    }

    function test_SUSDe_ZeroDay_RedeemsToARMWithoutQueueing() public {
        susde.setCooldownDuration(0);
        susde.mint(address(arm), 80e18);
        uint256 nav = arm.totalAssets();
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertEq(shares, 80e18);
        assertEq(expected, 0);
        assertEq(susdeAdapter.totalRequests(), 0);
        assertEq(susde.balanceOf(address(arm)), 0);
        assertEq(usde.balanceOf(address(susdeAdapter)), 0);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(susde));
        assertEq(pending, 0);
        assertEq(arm.totalAssets(), nav);
    }

    function test_SUSDe_CooldownDisabled_ClaimsNativeAndRedeemsNewRequestsImmediately() public {
        susde.mint(address(arm), 160e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertFalse(susdeAdapter.isClaimable(0));
        susde.setCooldownDuration(0);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertEq(susdeAdapter.totalRequests(), 1);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        assertTrue(susdeAdapter.isClaimable(0));
        vm.expectRevert("Adapter: invalid redeem amount");
        arm.claimBaseAssetRedeem(address(susde), 40e18);
        assertEq(susdeAdapter.nextPendingIndex(), 0);
        (uint256 claimed, uint256 expected, uint256 received) = arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(claimed, 80e18);
        assertEq(expected, 100e6);
        assertEq(received, 0);
        assertEq(usde.balanceOf(address(arm)), 200e18);
        assertEq(susdeAdapter.nextPendingIndex(), 1);
    }

    function test_SUSDe_ParallelCooldowns_DoNotResetEarlierRequest() public {
        susde.mint(address(arm), 160e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        vm.warp(block.timestamp + 1 days);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        vm.warp(block.timestamp + 6 days);
        arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        assertFalse(susdeAdapter.isClaimable(1));
        vm.expectRevert("MockSUSDe: invalid cooldown");
        arm.claimBaseAssetRedeem(address(susde), 80e18);
    }

    function test_SUSDe_Cooldown_FreezesExpectedAtRequest() public {
        susde.mint(address(arm), 80e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        susde.setRate(2e18);
        vm.warp(block.timestamp + 7 days);
        (, uint256 expected,) = arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(expected, 100e6); // Frozen at request time, independent of later exchange rates.
    }

    function test_ClaimBatch_RequiresWholeRequests() public {
        usde.mint(address(arm), 300e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 200e18);
        _settle(usdeAdapter, 0, 100e18, 100e6);
        _settle(usdeAdapter, 1, 200e18, 200e6);
        vm.expectRevert("Adapter: invalid redeem amount");
        arm.claimBaseAssetRedeem(address(usde), 150e18);
        assertEq(usdeAdapter.nextPendingIndex(), 0);
        (uint256 claimed, uint256 expected, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 300e18);
        assertEq(claimed, 300e18);
        assertEq(expected, 300e6);
        assertEq(received, 300e6);
    }

    function test_Authorization_RejectsUnsafeOrders() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 100e6, 1);
        order.beneficiary = stranger;
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
        order.beneficiary = address(usdeAdapter);
        order.benefactor = stranger;
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
        order.benefactor = address(usdeAdapter);
        order.collateral_asset = address(usde);
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
        order.collateral_asset = address(usdc);
        order.usde_amount = 99e18;
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
        order.usde_amount = 100e18;
        order.collateral_amount = 99e6;
        vm.expectRevert("Adapter: below cross price");
        usdeAdapter.authorizeOrder(0, order);
        order.collateral_amount = 100e6;
        order.order_type = IEthenaMinting.OrderType.MINT;
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
    }

    function test_Nonces_RejectZeroAliasAndReuse() public {
        usde.mint(address(arm), 200e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 100e6, 0);
        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        usdeAdapter.authorizeOrder(0, order);
        order.nonce = uint128(type(uint64).max) + 2;
        vm.expectRevert("Adapter: invalid nonce");
        usdeAdapter.authorizeOrder(0, order);
        order.nonce = 1;
        usdeAdapter.authorizeOrder(0, order);
        vm.expectRevert("Adapter: invalid nonce");
        usdeAdapter.authorizeOrder(1, order);
    }

    function test_Cancel_ReplacesExpiredOrderAndRevokesSignature() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        IEthenaMinting.Order memory oldOrder = _order(usdeAdapter, 100e18, 100e6, 1);
        bytes32 oldHash = minting.hashOrder(oldOrder);
        usdeAdapter.authorizeOrder(0, oldOrder);
        usdeAdapter.cancelOrder(0, oldHash);
        assertEq(usdeAdapter.isValidSignature(minting.hashOrder(oldOrder), ""), bytes4(0xffffffff));
        vm.expectRevert("Minting: invalid signature");
        _execute(oldOrder);
        IEthenaMinting.Order memory replacement = _order(usdeAdapter, 100e18, 99.9e6, 2);
        bytes32 replacementHash = minting.hashOrder(replacement);
        usdeAdapter.authorizeOrder(0, replacement);
        _execute(replacement);
        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        usdeAdapter.cancelOrder(0, replacementHash);
        arm.claimBaseAssetRedeem(address(usde), 100e18);
        assertFalse(
            usdeAdapter.isValidSignature(minting.hashOrder(replacement), "") == IERC1271.isValidSignature.selector
        );
    }

    function test_Cancel_StaleHashPreservesReplacementAndOtherRequest() public {
        usde.mint(address(arm), 200e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        IEthenaMinting.Order memory oldOrder = _order(usdeAdapter, 100e18, 100e6, 1);
        IEthenaMinting.Order memory other = _order(usdeAdapter, 100e18, 100e6, 2);
        bytes32 oldHash = minting.hashOrder(oldOrder);
        bytes32 otherHash = minting.hashOrder(other);
        usdeAdapter.authorizeOrder(0, oldOrder);
        usdeAdapter.authorizeOrder(1, other);
        vm.expectRevert("Adapter: order changed");
        usdeAdapter.cancelOrder(0, otherHash);
        vm.expectRevert("Adapter: order changed");
        usdeAdapter.cancelOrder(0, bytes32(0));
        // Worker B cancels X and authorizes Y while worker A still intends to cancel X.
        usdeAdapter.cancelOrder(0, oldHash);
        vm.expectRevert("Adapter: no order");
        usdeAdapter.cancelOrder(0, oldHash);
        IEthenaMinting.Order memory replacement = _order(usdeAdapter, 100e18, 99.9e6, 3);
        bytes32 replacementHash = minting.hashOrder(replacement);
        usdeAdapter.authorizeOrder(0, replacement);
        bytes32 beforeState = _settlementState(usdeAdapter, address(usde), 0);
        vm.expectRevert("Adapter: order changed");
        usdeAdapter.cancelOrder(0, oldHash);
        assertEq(_settlementState(usdeAdapter, address(usde), 0), beforeState);
        assertFalse(usdeAdapter.isValidSignature(oldHash, "") == IERC1271.isValidSignature.selector);
        assertTrue(usdeAdapter.isValidSignature(replacementHash, "") == IERC1271.isValidSignature.selector);
        assertTrue(usdeAdapter.isValidSignature(otherHash, "") == IERC1271.isValidSignature.selector);
        // The replacement remains executable, and both FIFO requests can still be claimed.
        _execute(replacement);
        _execute(other);
        (uint256 claimed,, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 200e18);
        assertEq(claimed, 200e18);
        assertEq(received, 199.9e6);
    }

    function test_Donation_DoesNotMakeUnexecutedOrderClaimable() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        usdeAdapter.authorizeOrder(0, _order(usdeAdapter, 100e18, 100e6, 1));
        usdc.mint(address(usdeAdapter), 100e6);
        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(address(usde), 100e18);
        assertEq(usde.balanceOf(address(usdeAdapter)), 100e18);
    }

    function test_NonceCheck_UnexpectedFailureIsNotExecuted() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        usdeAdapter.authorizeOrder(0, _order(usdeAdapter, 100e18, 100e6, 1));
        minting.setFailNonceCheck(true);
        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(address(usde), 100e18);
    }

    function test_Settlement_Paused_PreservesPendingRequestsAndRecovers() public {
        _testSettlementFailure(SettlementFailure.Paused);
    }

    function test_Settlement_WhitelistRevoked_PreservesPendingRequestsAndRecovers() public {
        _testSettlementFailure(SettlementFailure.WhitelistRevoked);
    }

    function test_Settlement_RelayerRevoked_PreservesPendingRequestsAndRecovers() public {
        _testSettlementFailure(SettlementFailure.RelayerRevoked);
    }

    function test_Settlement_InsufficientLiquidity_RollsBackBurnAndNonceAndRecovers() public {
        _testSettlementFailure(SettlementFailure.InsufficientLiquidity);
    }

    function _testSettlementFailure(SettlementFailure failure) internal {
        USDeAssetAdapter adapter = usdeAdapter;
        address base = address(usde);
        uint256 shares = 100e18;
        uint256 id = adapter.totalRequests();
        usde.mint(address(arm), shares);
        uint256 beforeAssets = arm.totalAssets();
        uint256 beforeCash = usdc.balanceOf(address(arm));
        arm.requestBaseAssetRedeem(base, shares);
        IEthenaMinting.Order memory order = _order(adapter, 100e18, 99.9e6, uint128(id + 1));
        adapter.authorizeOrder(id, order);

        uint256 liquidity = usdc.balanceOf(address(minting));
        bytes memory expectedRevert;
        if (failure == SettlementFailure.Paused) {
            minting.setRedeemPaused(true);
            expectedRevert = abi.encodeWithSignature("Error(string)", "Minting: redeem paused");
        } else if (failure == SettlementFailure.WhitelistRevoked) {
            minting.removeWhitelisted(address(adapter));
            expectedRevert = abi.encodeWithSignature("Error(string)", "Minting: not whitelisted");
        } else if (failure == SettlementFailure.RelayerRevoked) {
            minting.setRelayerRevoked(true);
            expectedRevert = abi.encodeWithSignature("Error(string)", "Minting: only relayer");
        } else {
            usdc.burn(address(minting), liquidity);
            // Solmate's ERC20 reverts on balance underflow after the mock burns USDe and consumes the nonce.
            expectedRevert = abi.encodeWithSignature("Panic(uint256)", 0x11);
        }

        bytes32 pendingState = _settlementState(adapter, base, id);
        vm.expectRevert(expectedRevert);
        _execute(order);
        assertFalse(adapter.orderExecuted(id), "failed execution must not consume nonce");
        assertTrue(
            adapter.isValidSignature(minting.hashOrder(order), "") == IERC1271.isValidSignature.selector,
            "authorization remains retryable"
        );
        assertEq(_settlementState(adapter, base, id), pendingState, "settlement failure preserves state");

        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(base, shares);
        assertEq(_settlementState(adapter, base, id), pendingState, "failed ARM claim preserves state");

        if (failure == SettlementFailure.Paused) minting.setRedeemPaused(false);
        else if (failure == SettlementFailure.WhitelistRevoked) minting.setWhitelisted(address(adapter));
        else if (failure == SettlementFailure.RelayerRevoked) minting.setRelayerRevoked(false);
        else usdc.mint(address(minting), liquidity);

        // Retry the exact authorized order and claim the original request after recovery.
        _execute(order);
        assertTrue(adapter.orderExecuted(id));
        (uint256 claimed, uint256 expected, uint256 received) = arm.claimBaseAssetRedeem(base, shares);
        assertEq(claimed, shares);
        assertEq(expected, 100e6);
        assertEq(received, 99.9e6);
        assertEq(usdc.balanceOf(address(arm)), beforeCash + received);
        assertEq(arm.totalAssets(), beforeAssets);
        assertEq(adapter.nextPendingIndex(), id + 1);
        assertFalse(adapter.isValidSignature(minting.hashOrder(order), "") == IERC1271.isValidSignature.selector);
        assertEq(usde.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(base);
        assertEq(pending, 0);
    }

    /// @dev Include the request, FIFO cursor, ARM pending accounting, token balances and USDe supply.
    function _settlementState(USDeAssetAdapter adapter, address base, uint256 id) internal view returns (bytes32) {
        (bool ok, bytes memory request) = address(adapter).staticcall(abi.encodeWithSignature("requests(uint256)", id));
        assertTrue(ok);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(base);
        bytes32 accounting = keccak256(
            abi.encode(request, adapter.nextPendingIndex(), adapter.totalRequests(), pending, arm.totalAssets())
        );
        return keccak256(
            abi.encode(
                accounting,
                usdc.balanceOf(address(arm)),
                usdc.balanceOf(address(adapter)),
                usdc.balanceOf(address(minting)),
                usde.balanceOf(address(adapter)),
                usde.balanceOf(address(minting)),
                usde.totalSupply()
            )
        );
    }

    function test_AccessControl() public {
        vm.startPrank(stranger);
        vm.expectRevert("Adapter: only ARM");
        usdeAdapter.requestRedeem(100e18);
        vm.expectRevert("Adapter: only ARM");
        susdeAdapter.requestRedeem(100e18);
        vm.expectRevert("Adapter: only ARM");
        susdeAdapter.redeem(100e18);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        usdeAdapter.cancelOrder(0, bytes32(0));
        vm.stopPrank();
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 100e6, 1);
        vm.prank(stranger);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        usdeAdapter.authorizeOrder(0, order);
    }

    function test_Initialization_CannotBeRepeatedOrInitializeImplementation() public {
        vm.expectRevert();
        usdeAdapter.initialize(address(this));
        USDeAssetAdapter implementation =
            new USDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting));
        vm.expectRevert();
        implementation.initialize(address(this));
    }

    function test_Conversions_DecimalsAndRounding() public view {
        assertEq(usdeAdapter.convertToAssets(1e18 + 1), 1e6);
        assertEq(usdeAdapter.convertToShares(1e6), 1e18);
        assertEq(susdeAdapter.convertToAssets(80e18), 100e6);
        assertEq(susdeAdapter.convertToShares(100e6), 80e18);
    }

    function test_Swaps_UseUSDCDecimalsAndSUSDeExchangeRate() public {
        susde.mint(address(this), 80e18);
        susde.approve(address(arm), 80e18);
        address[] memory path = new address[](2);
        path[0] = address(susde);
        path[1] = address(usdc);
        uint256[] memory amounts = arm.swapExactTokensForTokens(80e18, 99.8e6, path, address(this), block.timestamp);
        assertEq(amounts[1], 99.8e6);
        assertEq(susde.balanceOf(address(arm)), 80e18);
        path[0] = address(usdc);
        path[1] = address(susde);
        amounts = arm.swapExactTokensForTokens(100e6, 80e18, path, address(this), block.timestamp);
        assertEq(amounts[1], 80e18);

        usde.mint(address(this), 100e18);
        usde.approve(address(arm), 100e18);
        path[0] = address(usde);
        path[1] = address(usdc);
        amounts = arm.swapExactTokensForTokens(100e18, 99.8e6, path, address(this), block.timestamp);
        assertEq(amounts[1], 99.8e6);
        path[0] = address(usdc);
        path[1] = address(usde);
        amounts = arm.swapExactTokensForTokens(100e6, 100e18, path, address(this), block.timestamp);
        assertEq(amounts[1], 100e18);
    }

    function test_ZeroAndDustRequestsRevert() public {
        vm.startPrank(address(arm));
        vm.expectRevert("Adapter: zero shares");
        usdeAdapter.requestRedeem(0);
        vm.expectRevert("Adapter: zero shares");
        susdeAdapter.requestRedeem(0);
        vm.stopPrank();
        usde.mint(address(arm), 1e12 - 1);
        vm.expectRevert("Adapter: amount too small");
        arm.requestBaseAssetRedeem(address(usde), 1e12 - 1);
        assertEq(usde.balanceOf(address(arm)), 1e12 - 1);
    }

    function test_USDe_CapsRFQAndLeavesExcessInARM() public {
        usde.mint(address(arm), 12_000_000e18);
        (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(address(usde), 12_000_000e18);
        assertEq(requested, 10_000_000e18);
        assertEq(expected, 10_000_000e6);
        assertEq(usde.balanceOf(address(arm)), 2_000_000e18);
        assertEq(usde.balanceOf(address(usdeAdapter)), requested);
    }

    function test_SUSDe_WithdrawsAboveUSDeRFQCap() public {
        susde.setCooldownDuration(0);
        usde.mint(address(susde), 20_000_000e18);
        susde.mint(address(arm), 12_000_000e18);
        (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(address(susde), 12_000_000e18);
        assertEq(requested, 12_000_000e18);
        assertEq(expected, 0);
        assertEq(usde.balanceOf(address(arm)), 15_000_000e18);
    }

    function test_USDe_RoundsRFQAmountAndPreservesRemainder() public {
        usde.mint(address(arm), 1_000.123459e18);
        (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(address(usde), 1_000.123459e18);
        assertEq(requested, 1_000.12345e18);
        assertEq(expected, 1_000.12345e6);
        assertEq(usde.balanceOf(address(arm)), 0.000009e18);
        _settle(usdeAdapter, 0, uint128(requested), uint128(expected));
        arm.claimBaseAssetRedeem(address(usde), requested);
    }

    function test_QuoteAtCrossPriceAndOneAtomicUnitBelow() public {
        usde.mint(address(arm), 1_000_000e18);
        (, uint256 gross) = arm.requestBaseAssetRedeem(address(usde), 1_000_000e18);
        assertEq(gross, 1_000_000e6);
        assertEq(usdeAdapter.minimumRedeemUSDC(0), 999_000e6);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 1_000_000e18, 999_000e6 - 1, 1);
        vm.expectRevert("Adapter: below cross price");
        usdeAdapter.authorizeOrder(0, order);
        _settle(usdeAdapter, 0, 1_000_000e18, 999_000e6);
        arm.claimBaseAssetRedeem(address(usde), 1_000_000e18);
    }

    function test_FloorTolerance_OwnerDiscountsTheFloorWithinTheCap() public {
        vm.prank(stranger);
        vm.expectRevert(bytes4(keccak256("OnlyOwner()")));
        usdeAdapter.setFloorTolerance(1);
        vm.expectRevert("Adapter: tolerance too high");
        usdeAdapter.setFloorTolerance(21);

        // Ethena's 10 bps tier pays 4,994,999.34 USDC on 5 million USDe, 0.66 USDC under the 0.999 mark.
        usde.mint(address(arm), 5_000_000e18);
        arm.requestBaseAssetRedeem(address(usde), 5_000_000e18);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 5_000_000e18, 4_994_999.34e6, 1);
        assertEq(usdeAdapter.minimumRedeemUSDC(0), 4_995_000e6);
        vm.expectRevert("Adapter: below cross price");
        usdeAdapter.authorizeOrder(0, order);

        usdeAdapter.setFloorTolerance(1);
        assertEq(usdeAdapter.minimumRedeemUSDC(0), 4_994_500.5e6);
        usdeAdapter.authorizeOrder(0, order);
        bytes32 orderHash = minting.hashOrder(order);
        assertTrue(usdeAdapter.isValidSignature(orderHash, "") == IERC1271.isValidSignature.selector);

        // Removing the tolerance invalidates the authorization again.
        usdeAdapter.setFloorTolerance(0);
        assertFalse(usdeAdapter.isValidSignature(orderHash, "") == IERC1271.isValidSignature.selector);
    }

    function test_QuoteFloorRoundsUpFromGrossPendingUSDC() public {
        uint128 amount = 1e18 + 1e12;
        usde.mint(address(arm), amount);
        (, uint256 gross) = arm.requestBaseAssetRedeem(address(usde), amount);
        assertEq(gross, 1_000_001);
        assertEq(usdeAdapter.minimumRedeemUSDC(0), 999_001);
        IEthenaMinting.Order memory order = _order(usdeAdapter, amount, 999_000, 1);
        vm.expectRevert("Adapter: below cross price");
        usdeAdapter.authorizeOrder(0, order);
        _settle(usdeAdapter, 0, amount, 999_001);
    }

    function test_SUSDe_HandoffRevaluesUSDeAtItsOwnCrossPrice() public {
        arm.setCrossPrice(address(usde), 1e36);
        susde.setCooldownDuration(0);
        susde.mint(address(arm), 80e18);
        uint256 beforeAssets = arm.totalAssets();
        (, uint256 gross) = arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertEq(gross, 0);
        assertEq(arm.totalAssets(), beforeAssets + 0.1e6);
    }

    function testFuzz_USDe_Accounting(uint128 amount, uint16 feeBps) public {
        amount = uint128(bound(amount, 1e12, 1_000e18));
        feeBps = uint16(bound(feeBps, 0, 10));
        usde.mint(address(arm), amount);
        uint256 beforeAssets = arm.totalAssets();
        (uint256 requested, uint256 gross) = arm.requestBaseAssetRedeem(address(usde), amount);
        uint128 received = uint128(gross - gross * feeBps / 10_000);
        assertEq(gross, requested / 1e12);
        assertEq(usde.balanceOf(address(arm)), amount - requested);
        _settle(usdeAdapter, 0, uint128(requested), received);
        arm.claimBaseAssetRedeem(address(usde), requested);
        uint256 originalValue = (uint256(amount) / 1e12) * 999 / 1_000;
        uint256 remainingValue = ((amount - requested) / 1e12) * 999 / 1_000;
        assertEq(arm.totalAssets(), beforeAssets - originalValue + remainingValue + received);
    }
}
