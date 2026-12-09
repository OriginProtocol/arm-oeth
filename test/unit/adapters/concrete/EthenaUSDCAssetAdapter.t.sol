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
import {AbstractEthenaUSDCAssetAdapter} from "contracts/adapters/AbstractEthenaUSDCAssetAdapter.sol";
import {MockStakedUSDe} from "../mocks/MockStakedUSDe.sol";
import {MockEthenaMinting} from "../mocks/MockEthenaMinting.sol";

contract Unit_EthenaUSDCAssetAdapter_Test is Test {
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
        arm = MultiAssetARM(payable(address(armProxy)));
        arm.deposit(10_000e6);

        usdeAdapter = USDeAssetAdapter(
            _proxy(address(new USDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting))))
        );
        susdeAdapter = SUSDeAssetAdapter(
            _proxy(
                address(
                    new SUSDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting), address(susde))
                )
            )
        );
        arm.addBaseAsset(address(usde), address(usdeAdapter), 0.999e36, 1e36, 1_000_000e6, 1_000_000e18, 1e36, true);
        arm.addBaseAsset(address(susde), address(susdeAdapter), 0.999e36, 1e36, 1_000_000e6, 1_000_000e18, 1e36, false);
        minting.setWhitelisted(address(usdeAdapter));
        minting.setWhitelisted(address(susdeAdapter));
    }

    function _proxy(address impl) internal returns (address) {
        Proxy proxy = new Proxy();
        proxy.initialize(
            impl, address(this), abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this), 10, 0, 0))
        );
        return address(proxy);
    }

    function _order(AbstractEthenaUSDCAssetAdapter adapter, uint128 amount, uint128 received, uint128 nonce)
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

    function _settle(AbstractEthenaUSDCAssetAdapter adapter, uint256 id, uint128 amount, uint128 received) internal {
        IEthenaMinting.Order memory order = _order(adapter, amount, received, uint128(id + 1));
        adapter.authorizeOrder(id, order);
        _execute(order);
        assertTrue(adapter.orderExecuted(id));
    }

    function test_OperatorUnwindsUnexecutedHeadAndClaimsSettledTail() public {
        usdeAdapter.setExpectedRedeemCosts(0, 0.02e6);
        usde.mint(address(arm), 300e18);
        (, uint256 headExpected) = arm.requestBaseAssetRedeem(address(usde), 100e18);
        (, uint256 tailExpected) = arm.requestBaseAssetRedeem(address(usde), 200e18);
        IEthenaMinting.Order memory head = _order(usdeAdapter, 100e18, 99.9e6, 1);
        bytes32 headHash = minting.hashOrder(head);
        usdeAdapter.authorizeOrder(0, head);
        _settle(usdeAdapter, 1, 200e18, 199.9e6);
        uint256 headCommand = usdeAdapter.encodeUnwindClaim(0, headHash);

        address operator = makeAddr("ARM operator");
        arm.setOperator(operator);
        vm.prank(stranger);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        arm.claimBaseAssetRedeem(address(usde), headCommand);
        vm.prank(operator);
        vm.expectRevert("Adapter: only ARM");
        usdeAdapter.redeem(headCommand);

        vm.startPrank(operator);
        uint256 staleCommand = usdeAdapter.encodeUnwindClaim(1, headHash);
        vm.expectRevert("Adapter: head or order changed");
        arm.claimBaseAssetRedeem(address(usde), staleCommand);
        staleCommand = usdeAdapter.encodeUnwindClaim(0, bytes32(0));
        vm.expectRevert("Adapter: head or order changed");
        arm.claimBaseAssetRedeem(address(usde), staleCommand);
        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(address(usde), 300e18);

        uint256 assetsBefore = arm.totalAssets();
        arm.claimBaseAssetRedeem(address(usde), headCommand);
        assertEq(usde.balanceOf(address(arm)), 100e18);
        assertEq(arm.totalAssets(), assetsBefore + 100e6 - headExpected);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(usde));
        assertEq(pending, tailExpected);
        assertEq(usdeAdapter.nextPendingIndex(), 1);
        (uint256 headShares,,,,,,) = usdeAdapter.requests(0);
        assertEq(headShares, 0);
        assertFalse(usdeAdapter.approvedOrders(headHash));
        assertTrue(usdeAdapter.reservedNonces(1));

        (,,,, bytes32 tailHash,,) = usdeAdapter.requests(1);
        uint256 tailCommand = usdeAdapter.encodeUnwindClaim(1, tailHash);
        vm.expectRevert(IEthenaMinting.InvalidNonce.selector);
        arm.claimBaseAssetRedeem(address(usde), tailCommand);
        (,, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 200e18);
        assertEq(received, 199.9e6);
        vm.stopPrank();
    }

    function test_UnwindSUSDeReturnsUnderlyingAfterCooldown() public {
        uint256 shares = 80e18 + 1e12;
        susde.mint(address(arm), shares);
        uint256 underlying = susde.convertToAssets(shares);
        arm.requestBaseAssetRedeem(address(susde), shares);
        address operator = makeAddr("ARM operator");
        arm.setOperator(operator);
        uint256 command = susdeAdapter.encodeUnwindClaim(0, bytes32(0));

        vm.prank(operator);
        vm.expectRevert("MockSUSDe: invalid cooldown");
        arm.claimBaseAssetRedeem(address(susde), command);
        assertEq(susdeAdapter.nextPendingIndex(), 0);
        assertEq(usde.balanceOf(address(arm)), 0);

        vm.warp(block.timestamp + 7 days);
        address[] memory registered = new address[](1);
        registered[0] = address(susde);
        vm.mockCall(address(arm), abi.encodeWithSignature("getBaseAssets()"), abi.encode(registered));
        vm.prank(operator);
        vm.expectRevert("Adapter: USDe not registered");
        arm.claimBaseAssetRedeem(address(susde), command);
        vm.clearMockedCalls();

        vm.prank(operator);
        arm.claimBaseAssetRedeem(address(susde), command);
        assertEq(usde.balanceOf(address(arm)), underlying);
        assertEq(usde.balanceOf(address(susdeAdapter)), 0);
        assertEq(susdeAdapter.nextPendingIndex(), 1);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(susde));
        assertEq(pending, 0);
    }

    function test_USDe_RequestSettleClaim_RealizesFee() public {
        usde.mint(address(arm), 100e18);
        uint256 beforeAssets = arm.totalAssets();
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(usde), 100e18);
        assertEq(shares, 100e18);
        assertEq(expected, 100e6);
        assertEq(arm.totalAssets(), beforeAssets);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 99.9e6, 1);
        bytes32 orderHash = minting.hashOrder(order);
        vm.expectEmit(true, true, false, true, address(usdeAdapter));
        emit AbstractEthenaUSDCAssetAdapter.OrderAuthorized(
            0, orderHash, order.nonce, order.collateral_amount, order.expiry, order.order_id
        );
        _settle(usdeAdapter, 0, 100e18, 99.9e6);
        uint256 beforeCash = usdc.balanceOf(address(arm));
        (uint256 claimed, uint256 originalExpected, uint256 received) = arm.claimBaseAssetRedeem(address(usde), 100e18);
        assertEq(claimed, 100e18);
        assertEq(originalExpected, 100e6);
        assertEq(received, 99.9e6);
        assertEq(usdc.balanceOf(address(arm)) - beforeCash, received);
        assertEq(arm.totalAssets(), beforeAssets - 0.1e6);
        assertEq(usdeAdapter.nextPendingIndex(), 1);
        assertEq(usde.balanceOf(address(usdeAdapter)), 0);
        vm.expectRevert("Adapter: redeem exceeds claimable");
        arm.claimBaseAssetRedeem(address(usde), 100e18);
    }

    function test_SUSDe_ZeroDay_ImmediateUnderlyingAndSameBlockSettlement() public {
        susde.setCooldownDuration(0);
        susde.mint(address(arm), 80e18);
        uint256 beforeAssets = arm.totalAssets();
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(susde), 80e18);
        assertEq(shares, 80e18);
        assertEq(expected, 100e6);
        assertEq(usde.balanceOf(address(susdeAdapter)), 100e18);
        assertEq(arm.totalAssets(), beforeAssets);
        _settle(susdeAdapter, 0, 100e18, 100e6);
        (,, uint256 received) = arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(received, 100e6);
        assertEq(arm.totalAssets(), beforeAssets);
    }

    function test_SUSDe_Cooldown_MixedModesAndFIFO() public {
        susde.mint(address(arm), 160e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        IEthenaMinting.Order memory order = _order(susdeAdapter, 100e18, 100e6, 1);
        vm.expectRevert("Adapter: request not ready");
        susdeAdapter.authorizeOrder(0, order);
        vm.expectRevert("MockSUSDe: invalid cooldown");
        susdeAdapter.claimUnstake(0);
        susde.setCooldownDuration(0);
        // No request delay at zero cooldown, even when a native request is still pending.
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        _settle(susdeAdapter, 1, 100e18, 100e6);
        vm.expectRevert("Adapter: order not executed");
        arm.claimBaseAssetRedeem(address(susde), 80e18);
        susdeAdapter.claimUnstake(0);
        _settle(susdeAdapter, 0, 100e18, 100e6);
        // Claiming one request must leave the other request's USDC untouched.
        arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(usdc.balanceOf(address(susdeAdapter)), 100e6);
        arm.claimBaseAssetRedeem(address(susde), 80e18);
        assertEq(usdc.balanceOf(address(susdeAdapter)), 0);
    }

    function test_SUSDe_ParallelCooldowns_DoNotResetEarlierRequest() public {
        susde.mint(address(arm), 160e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        vm.warp(block.timestamp + 1 days);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        vm.warp(block.timestamp + 6 days);
        susdeAdapter.claimUnstake(0);
        vm.expectRevert("MockSUSDe: invalid cooldown");
        susdeAdapter.claimUnstake(1);
    }

    function test_SUSDe_ZeroToPositiveCooldown_PreservesReadyRequest() public {
        susde.setCooldownDuration(0);
        susde.mint(address(arm), 80e18);
        arm.requestBaseAssetRedeem(address(susde), 80e18);
        susde.setCooldownDuration(7 days);
        susde.setRate(2e18);
        _settle(susdeAdapter, 0, 100e18, 100e6);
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
        vm.expectRevert("Adapter: excessive fee");
        usdeAdapter.authorizeOrder(0, order);
        order.collateral_amount = 100e6;
        order.order_type = IEthenaMinting.OrderType.MINT;
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
        order.order_type = IEthenaMinting.OrderType.REDEEM;
        order.expiry = uint120(block.timestamp - 1);
        vm.expectRevert("Adapter: invalid order");
        usdeAdapter.authorizeOrder(0, order);
    }

    function test_Nonces_RejectZeroAliasAndReuse() public {
        usde.mint(address(arm), 200e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        IEthenaMinting.Order memory order = _order(usdeAdapter, 100e18, 100e6, 0);
        vm.expectRevert("Adapter: invalid nonce");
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
        assertFalse(usdeAdapter.approvedOrders(minting.hashOrder(replacement)));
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
        assertFalse(usdeAdapter.approvedOrders(oldHash));
        assertTrue(usdeAdapter.approvedOrders(replacementHash));
        assertTrue(usdeAdapter.approvedOrders(otherHash));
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

    function test_NonceCheck_PropagatesUnexpectedFailure() public {
        usde.mint(address(arm), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        usdeAdapter.authorizeOrder(0, _order(usdeAdapter, 100e18, 100e6, 1));
        minting.setFailNonceCheck(true);
        vm.expectRevert("Minting: unavailable");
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

    /// @dev Exercise each outage with USDe, zero-day sUSDe, and matured native-cooldown sUSDe.
    function _testSettlementFailure(SettlementFailure failure) internal {
        for (uint256 mode; mode < 3; ++mode) {
            bool isUSDe = mode == 0;
            AbstractEthenaUSDCAssetAdapter adapter =
                isUSDe ? AbstractEthenaUSDCAssetAdapter(address(usdeAdapter)) : susdeAdapter;
            address base = isUSDe ? address(usde) : address(susde);
            uint256 shares = isUSDe ? 100e18 : 80e18;
            if (isUSDe) {
                usde.mint(address(arm), shares);
            } else {
                susde.setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
                susde.mint(address(arm), shares);
            }
            uint256 id = adapter.totalRequests();
            uint256 beforeAssets = arm.totalAssets();
            uint256 beforeCash = usdc.balanceOf(address(arm));
            arm.requestBaseAssetRedeem(base, shares);
            if (mode == 2) {
                vm.warp(block.timestamp + 1 days);
                susdeAdapter.claimUnstake(id);
            }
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
            assertTrue(adapter.approvedOrders(minting.hashOrder(order)), "authorization remains retryable");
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
            assertEq(arm.totalAssets(), beforeAssets - 0.1e6);
            assertEq(adapter.nextPendingIndex(), id + 1);
            assertFalse(adapter.approvedOrders(minting.hashOrder(order)));
            assertEq(usde.balanceOf(address(adapter)), 0);
            assertEq(usdc.balanceOf(address(adapter)), 0);
            (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(base);
            assertEq(pending, 0);
        }
    }

    /// @dev Include the request, FIFO cursor, ARM pending accounting, token balances and USDe supply.
    function _settlementState(AbstractEthenaUSDCAssetAdapter adapter, address base, uint256 id)
        internal
        view
        returns (bytes32)
    {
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
        susdeAdapter.claimUnstake(0);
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
        usdeAdapter.initialize(address(this), 0, 0, 0);
        USDeAssetAdapter implementation =
            new USDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting));
        vm.expectRevert();
        implementation.initialize(address(this), 0, 0, 0);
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
        uint256[] memory amounts = arm.swapExactTokensForTokens(80e18, 99.9e6, path, address(this), block.timestamp);
        assertEq(amounts[1], 99.9e6);
        assertEq(susde.balanceOf(address(arm)), 80e18);
        path[0] = address(usdc);
        path[1] = address(susde);
        amounts = arm.swapExactTokensForTokens(100e6, 80e18, path, address(this), block.timestamp);
        assertEq(amounts[1], 80e18);

        usde.mint(address(this), 100e18);
        usde.approve(address(arm), 100e18);
        path[0] = address(usde);
        path[1] = address(usdc);
        amounts = arm.swapExactTokensForTokens(100e18, 99.9e6, path, address(this), block.timestamp);
        assertEq(amounts[1], 99.9e6);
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

    function test_CapsUnderlyingUSDeAndLeavesExcessInARM_AllModes() public {
        uint256 cap = 10_000_000e18;
        uint256 offeredShares = 12_000_000e18;
        usde.mint(address(susde), 2 * cap);
        for (uint256 mode; mode < 3; ++mode) {
            AbstractEthenaUSDCAssetAdapter adapter =
                mode == 0 ? AbstractEthenaUSDCAssetAdapter(address(usdeAdapter)) : susdeAdapter;
            address base = mode == 0 ? address(usde) : address(susde);
            if (mode == 0) {
                usde.mint(address(arm), offeredShares);
            } else {
                susde.setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
                susde.mint(address(arm), offeredShares);
            }
            uint256 balanceBefore = IERC20(base).balanceOf(address(arm));
            uint256 adapterUSDeBefore = usde.balanceOf(address(adapter));
            uint256 id = adapter.totalRequests();
            (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(base, offeredShares);
            assertEq(requested, mode == 0 ? cap : 8_000_000e18);
            assertEq(expected, 10_000_000e6);
            assertEq(IERC20(base).balanceOf(address(arm)), balanceBefore - requested);
            assertEq(adapter.totalRequests(), id + 1);
            (uint256 queuedShares,, uint256 queuedAmount,,,,) = adapter.requests(id);
            assertEq(queuedShares, requested);
            assertEq(queuedAmount, cap);
            if (mode == 2) {
                assertEq(usde.balanceOf(address(adapter)), adapterUSDeBefore);
                vm.warp(block.timestamp + 1 days);
                susdeAdapter.claimUnstake(id);
            }
            assertEq(usde.balanceOf(address(adapter)), adapterUSDeBefore + cap);
        }
    }

    function test_RoundsRFQAmountAndPreservesRemainder_AllModes() public {
        uint256 underlying = 1_000.123459e18;
        uint128 rounded = 1_000.12345e18;
        for (uint256 mode; mode < 3; ++mode) {
            AbstractEthenaUSDCAssetAdapter adapter =
                mode == 0 ? AbstractEthenaUSDCAssetAdapter(address(usdeAdapter)) : susdeAdapter;
            address base = mode == 0 ? address(usde) : address(susde);
            uint256 shares = mode == 0 ? underlying : susde.convertToShares(underlying);
            if (mode == 0) {
                usde.mint(address(arm), shares);
            } else {
                susde.setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
                susde.mint(address(arm), shares);
            }
            uint256 beforeUSDe = usde.balanceOf(address(arm));
            uint256 id = adapter.totalRequests();
            (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(base, shares);
            assertEq(requested, mode == 0 ? rounded : mode == 1 ? susde.previewWithdraw(rounded) : shares);
            assertEq(expected, rounded / 1e12);
            {
                (uint256 queuedShares,, uint256 queuedAmount,,,,) = adapter.requests(id);
                assertEq(queuedShares, requested);
                assertEq(queuedAmount, rounded);
            }
            if (mode == 2) {
                assertEq(usde.balanceOf(address(arm)), beforeUSDe);
                assertEq(usde.balanceOf(address(adapter)), 0);
                vm.warp(block.timestamp + 1 days);
                susdeAdapter.claimUnstake(id);
            }
            if (mode == 1) {
                assertLt(requested, shares, "rounding leaves sUSDe in the ARM");
                assertEq(susde.balanceOf(address(arm)), shares - requested, "only required sUSDe burned");
                assertEq(usde.balanceOf(address(arm)), beforeUSDe, "ARM receives no USDe remainder");
            } else {
                uint256 remainingUSDe = mode == 0 ? beforeUSDe - rounded : beforeUSDe + (underlying - rounded);
                assertEq(usde.balanceOf(address(arm)), remainingUSDe);
            }
            assertEq(usde.balanceOf(address(adapter)), rounded);
            _settle(adapter, id, rounded, uint128(expected));
            arm.claimBaseAssetRedeem(base, requested);
            assertEq(usde.balanceOf(address(adapter)), 0);
        }
    }

    function test_ExpectedCosts_NetValuationAndClaimDifferences_AllModes() public {
        for (uint256 mode; mode < 3; ++mode) {
            AbstractEthenaUSDCAssetAdapter adapter =
                mode == 0 ? AbstractEthenaUSDCAssetAdapter(address(usdeAdapter)) : susdeAdapter;
            address base = mode == 0 ? address(usde) : address(susde);
            uint256 shares = mode == 0 ? 100e18 : 80e18;
            // 3 bps = 0.03%, plus 0.02 USDC per request.
            adapter.setExpectedRedeemCosts(3, 0.02e6);
            for (uint256 variant; variant < 3; ++variant) {
                if (mode == 0) {
                    usde.mint(address(arm), shares);
                } else {
                    susde.setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
                    susde.mint(address(arm), shares);
                }
                uint256 id = adapter.totalRequests();
                uint256 beforeAssets = arm.totalAssets();
                (uint256 requested, uint256 expected) = arm.requestBaseAssetRedeem(base, shares);
                assertEq(requested, shares);
                assertEq(expected, 99.95e6);
                (, uint256 stored,,,,,) = adapter.requests(id);
                assertEq(stored, expected);
                (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(base);
                assertEq(pending, expected);
                assertEq(arm.totalAssets(), beforeAssets - 0.05e6, "costs recognized at request");
                if (mode == 2) {
                    vm.warp(block.timestamp + 1 days);
                    susdeAdapter.claimUnstake(id);
                }
                uint128 received = variant == 0 ? uint128(99.9e6) : variant == 1 ? uint128(99.95e6) : uint128(100e6);
                _settle(adapter, id, 100e18, received);
                (, uint256 removed, uint256 actual) = arm.claimBaseAssetRedeem(base, shares);
                assertEq(removed, expected, "remove frozen request estimate");
                assertEq(actual, received);
                (,,,,, pending,,,) = arm.baseAssetConfigs(base);
                assertEq(pending, 0);
                assertEq(arm.totalAssets(), beforeAssets - (100e6 - received), "claim reconciles estimate");
            }
        }
    }

    function test_ExpectedCosts_SettingChangesPreserveOldRequests_FIFOAndBatch() public {
        usde.mint(address(arm), 400e18);
        usdeAdapter.setExpectedRedeemCosts(5, 0.02e6);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        arm.requestBaseAssetRedeem(address(usde), 200e18);
        usdeAdapter.setExpectedRedeemCosts(5, 0.05e6);
        arm.requestBaseAssetRedeem(address(usde), 100e18);
        (, uint256 first,,,,,) = usdeAdapter.requests(0);
        (, uint256 second,,,,,) = usdeAdapter.requests(1);
        (, uint256 third,,,,,) = usdeAdapter.requests(2);
        assertEq(first, 99.93e6);
        assertEq(second, 199.88e6, "fixed gas deducted once for the whole request");
        assertEq(third, 99.9e6);
        (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(address(usde));
        assertEq(pending, first + second + third);
        _settle(usdeAdapter, 0, 100e18, 99.9e6);
        _settle(usdeAdapter, 1, 200e18, 199.9e6);
        _settle(usdeAdapter, 2, 100e18, 100e6);
        (, uint256 removed,) = arm.claimBaseAssetRedeem(address(usde), 100e18);
        assertEq(removed, first);
        (,,,,, pending,,,) = arm.baseAssetConfigs(address(usde));
        assertEq(pending, second + third);
        (, removed,) = arm.claimBaseAssetRedeem(address(usde), 300e18);
        assertEq(removed, second + third);
        (,,,,, pending,,,) = arm.baseAssetConfigs(address(usde));
        assertEq(pending, 0);
    }

    function test_ExpectedCosts_TooSmallRequestsRevert_AllModes() public {
        for (uint256 mode; mode < 3; ++mode) {
            AbstractEthenaUSDCAssetAdapter adapter =
                mode == 0 ? AbstractEthenaUSDCAssetAdapter(address(usdeAdapter)) : susdeAdapter;
            address base = mode == 0 ? address(usde) : address(susde);
            uint256 shares = mode == 0 ? 100e18 : 80e18;
            if (mode == 0) {
                usde.mint(address(arm), shares);
            } else {
                susde.setCooldownDuration(mode == 1 ? 0 : uint24(1 days));
                susde.mint(address(arm), shares);
            }
            adapter.setExpectedRedeemCosts(0, 1e6);
            uint256 id = adapter.totalRequests();
            uint256 beforeAssets = arm.totalAssets();
            vm.expectRevert("Adapter: costs exceed assets");
            arm.requestBaseAssetRedeem(base, shares / 100);
            assertEq(adapter.totalRequests(), id);
            assertEq(arm.totalAssets(), beforeAssets);
            assertEq(usde.balanceOf(address(adapter)), 0);
            (,,,,, uint128 pending,,,) = arm.baseAssetConfigs(base);
            assertEq(pending, 0);
            // The 10 bps cap permits exactly 0.1 USDC of costs on 100 USDe.
            adapter.setExpectedRedeemCosts(5, 0.05e6 + 1);
            vm.expectRevert("Adapter: expected costs exceed fee cap");
            arm.requestBaseAssetRedeem(base, shares);
            assertEq(adapter.totalRequests(), id);
            assertEq(arm.totalAssets(), beforeAssets);
            assertEq(usde.balanceOf(address(adapter)), 0);

            adapter.setExpectedRedeemCosts(5, 0.05e6);
            (, uint256 expected) = arm.requestBaseAssetRedeem(base, shares);
            assertEq(expected, 99.9e6);
            // Clear the request so the next mode starts with an empty sUSDe queue.
            if (mode == 2) {
                vm.warp(block.timestamp + 1 days);
                susdeAdapter.claimUnstake(id);
            }
            _settle(adapter, id, 100e18, 100e6);
            arm.claimBaseAssetRedeem(base, shares);
        }
    }

    function test_ExpectedCosts_ConfigurationBoundsAndPermissions() public {
        vm.expectRevert("Adapter: expected fee too high");
        usdeAdapter.setExpectedRedeemCosts(11, 0);
        vm.expectRevert("Adapter: no fee headroom for gas");
        usdeAdapter.setExpectedRedeemCosts(10, 700_000);
        usdeAdapter.setExpectedRedeemCosts(10, 0);
        assertEq(usdeAdapter.expectedRedeemFeeBps(), 10);
        assertEq(usdeAdapter.expectedRedeemGasUSDC(), 0);
        vm.expectRevert("Adapter: fee below expected");
        usdeAdapter.setMaxRedeemFee(9);
        vm.prank(stranger);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        usdeAdapter.setExpectedRedeemCosts(0, 0);
        usdeAdapter.setOperator(stranger);
        vm.prank(stranger);
        usdeAdapter.setExpectedRedeemCosts(5, 10e6);
        vm.prank(stranger);
        vm.expectRevert("Adapter: expected gas too high");
        usdeAdapter.setExpectedRedeemCosts(0, 10e6 + 1);
        assertEq(usdeAdapter.expectedRedeemFeeBps(), 5);
        assertEq(usdeAdapter.expectedRedeemGasUSDC(), 10e6);
        vm.expectRevert("Adapter: no fee headroom for gas");
        usdeAdapter.setMaxRedeemFee(5);
        assertEq(usdeAdapter.maxRedeemFeeBps(), 10);
        vm.prank(stranger);
        usdeAdapter.setExpectedRedeemCosts(5, 0);
        usdeAdapter.setMaxRedeemFee(5);
        vm.prank(stranger);
        usdeAdapter.setExpectedRedeemCosts(0, 0);
        assertEq(usdeAdapter.expectedRedeemFeeBps(), 0);
        assertEq(usdeAdapter.expectedRedeemGasUSDC(), 0);
        usdeAdapter.setMaxRedeemFee(0);
    }

    function test_ExpectedCosts_InitializationRejectsCostsAboveMaximum() public {
        Proxy proxy = new Proxy();
        USDeAssetAdapter implementation =
            new USDeAssetAdapter(address(arm), address(usde), address(usdc), address(minting));
        // Proxy.initialize intentionally does not bubble the initializer's revert data.
        vm.expectRevert();
        proxy.initialize(
            address(implementation),
            address(this),
            abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this), 10, 11, 0))
        );
        vm.expectRevert();
        proxy.initialize(
            address(implementation),
            address(this),
            abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this), 10, 10, 700_000))
        );
        vm.expectRevert();
        proxy.initialize(
            address(implementation),
            address(this),
            abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this), 10, 0, 10e6 + 1))
        );
    }

    function testFuzz_ExpectedCosts_Accounting(uint128 amount, uint16 expectedFee, uint64 gasCost, uint16 actualFee)
        public
    {
        amount = uint128(bound(amount, 1, 1_000e6) * 1e12);
        expectedFee = uint16(bound(expectedFee, 0, 10));
        actualFee = uint16(bound(actualFee, 0, 10));
        uint256 gross = uint256(amount) / 1e12;
        uint256 afterFee = uint256(amount) * (10_000 - expectedFee) / (10_000 * 1e12);
        vm.assume(afterFee > 0);
        uint256 minimum = uint256(amount) * 9_990 / (10_000 * 1e12);
        gasCost = uint64(bound(gasCost, 0, afterFee - (minimum == 0 ? 1 : minimum)));
        uint256 expected = afterFee - gasCost;
        uint128 received = uint128(uint256(amount) * (10_000 - actualFee) / (10_000 * 1e12));
        vm.assume(received > 0);
        usdeAdapter.setExpectedRedeemCosts(expectedFee, gasCost);
        usde.mint(address(arm), amount);
        uint256 beforeAssets = arm.totalAssets();
        (, uint256 recorded) = arm.requestBaseAssetRedeem(address(usde), amount);
        assertEq(recorded, expected);
        assertEq(arm.totalAssets(), beforeAssets - gross + expected);
        _settle(usdeAdapter, 0, amount, received);
        arm.claimBaseAssetRedeem(address(usde), amount);
        assertEq(arm.totalAssets(), beforeAssets - gross + received);
    }

    function testFuzz_USDe_Accounting(uint128 amount, uint16 feeBps) public {
        amount = uint128(bound(amount, 1e12, 1_000e18));
        feeBps = uint16(bound(feeBps, 0, 10));
        usde.mint(address(arm), amount);
        uint256 beforeAssets = arm.totalAssets();
        (uint256 requested,) = arm.requestBaseAssetRedeem(address(usde), amount);
        uint128 received = uint128(requested * (10_000 - feeBps) / (10_000 * 1e12));
        vm.assume(received > 0);
        assertEq(usde.balanceOf(address(arm)), amount - requested);
        _settle(usdeAdapter, 0, uint128(requested), received);
        arm.claimBaseAssetRedeem(address(usde), requested);
        assertEq(arm.totalAssets(), beforeAssets - amount / 1e12 + (amount - requested) / 1e12 + received);
    }
}
