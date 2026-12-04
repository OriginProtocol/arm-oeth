// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Foundry
import {Test} from "forge-std/Test.sol";

// Contracts
import {AbstractOffchainIssuerAssetAdapter} from "contracts/adapters/AbstractOffchainIssuerAssetAdapter.sol";
import {BridgeAssetAdapter} from "contracts/adapters/BridgeAssetAdapter.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Ownable} from "contracts/Ownable.sol";
import {OwnableOperable} from "contracts/OwnableOperable.sol";

// External
import {MockERC20} from "@solmate/test/utils/mocks/MockERC20.sol";

/// @notice Unit tests for `BridgeAssetAdapter`. The adapter queues Bridge-issued stablecoins (e.g. Open USD)
///         pulled from the ARM (`pendingShares`), forwards them to an issuer deposit address such as a Bridge
///         liquidation address (`settlingShares`), and later hands settled USDC, less the settlement fee, back
///         to the ARM. Issuer settlement is simulated by minting USDC directly to the adapter. Deployed behind
///         a `Proxy` because the implementation constructor renounces ownership. The ARM is a plain pranked
///         address.
contract Unit_BridgeAssetAdapter_Test is Test {
    BridgeAssetAdapter internal adapter;
    MockERC20 internal openUsd;
    MockERC20 internal usdc;

    address internal arm = makeAddr("arm");
    address internal governor = makeAddr("governor");
    address internal operator = makeAddr("operator");
    address internal alice = makeAddr("alice");
    address internal recipient = makeAddr("recipient");

    uint256 internal constant ARM_OPEN_USD_BALANCE = 5_000e6;
    /// @dev 10 = 0.1% settlement fee.
    uint256 internal constant FEE = 10;

    event RecipientUpdated(address indexed recipient);
    event SettlementFeeUpdated(uint256 settlementFee);
    event MinSubmitSharesUpdated(uint256 minSubmitShares);
    event RedeemRequested(uint256 shares, uint256 assetsExpected);
    event RedeemSubmitted(bytes32 indexed redemptionId, uint256 shares, address indexed recipient);
    event RedeemClaimed(uint256 shares, uint256 assetsExpected, uint256 assetsReceived);
    event ReturnedSharesRequeued(uint256 shares);
    event ExcessLiquidityRecovered(address indexed to, uint256 amount);

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        openUsd = new MockERC20("OpenUSD", "OUSD", 6);

        adapter = _deployAdapter(recipient);

        // Seed the ARM with Open USD and approve the adapter (proxy) to pull it.
        openUsd.mint(arm, ARM_OPEN_USD_BALANCE);
        vm.prank(arm);
        openUsd.approve(address(adapter), type(uint256).max);
    }

    /// @dev Deploys the adapter behind a proxy owned by `governor` and initialized with `operator`.
    function _deployAdapter(address _recipient) internal returns (BridgeAssetAdapter) {
        BridgeAssetAdapter impl = new BridgeAssetAdapter(arm, address(openUsd), address(usdc));
        Proxy proxy = new Proxy();
        proxy.initialize(
            address(impl),
            governor,
            abi.encodeWithSelector(BridgeAssetAdapter.initialize.selector, operator, _recipient)
        );
        return BridgeAssetAdapter(address(proxy));
    }

    /// @dev Requests and submits `shares` so they are settling with the issuer.
    function _requestAndSubmit(uint256 shares) internal {
        vm.prank(arm);
        adapter.requestRedeem(shares);
        vm.prank(operator);
        adapter.submitRedeem(shares, bytes32("id"));
    }

    function _setFee(uint256 fee) internal {
        vm.prank(governor);
        adapter.setSettlementFee(fee);
    }

    //////////////////////////////////////////////////////
    /// --- constructor
    //////////////////////////////////////////////////////
    function test_Constructor_SetsImmutables() public {
        BridgeAssetAdapter impl = new BridgeAssetAdapter(arm, address(openUsd), address(usdc));

        assertEq(impl.arm(), arm, "arm");
        assertEq(address(impl.baseAsset()), address(openUsd), "baseAsset");
        assertEq(address(impl.liquidityAsset()), address(usdc), "liquidityAsset");
        // Implementation ownership is renounced so it can only be used behind a proxy.
        assertEq(impl.owner(), address(0), "impl owner renounced");
    }

    function test_Constructor_RevertWhen_DecimalsMismatch() public {
        MockERC20 dai = new MockERC20("Dai Stablecoin", "DAI", 18);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.DecimalsMismatch.selector);
        new BridgeAssetAdapter(arm, address(openUsd), address(dai));
    }

    function test_Constructor_DisablesInitializers() public {
        BridgeAssetAdapter impl = new BridgeAssetAdapter(arm, address(openUsd), address(usdc));

        // The bare implementation can never be initialized; only proxies can.
        vm.expectRevert(); // OZ Initializable: InvalidInitialization
        impl.initialize(operator, recipient);
    }

    //////////////////////////////////////////////////////
    /// --- initialize
    //////////////////////////////////////////////////////
    function test_Initialize_SetsOperatorAndRecipient() public {
        BridgeAssetAdapter impl = new BridgeAssetAdapter(arm, address(openUsd), address(usdc));
        Proxy proxy = new Proxy();

        vm.expectEmit(true, false, false, true);
        emit RecipientUpdated(recipient);
        proxy.initialize(
            address(impl), governor, abi.encodeWithSelector(BridgeAssetAdapter.initialize.selector, operator, recipient)
        );

        BridgeAssetAdapter fresh = BridgeAssetAdapter(address(proxy));
        assertEq(fresh.operator(), operator, "operator");
        assertEq(fresh.recipient(), recipient, "recipient");
        assertEq(fresh.owner(), governor, "proxy owner");
        // New settings default to the Paxos behaviour: 1:1 settlement and no submit minimum.
        assertEq(fresh.settlementFee(), 0, "settlementFee");
        assertEq(fresh.minSubmitShares(), 0, "minSubmitShares");
    }

    function test_Initialize_RevertWhen_ZeroRecipient() public {
        BridgeAssetAdapter impl = new BridgeAssetAdapter(arm, address(openUsd), address(usdc));
        Proxy proxy = new Proxy();

        // The proxy swallows the delegatecall revert data (`require(success)`), so we can only assert that
        // initialization reverts.
        vm.expectRevert();
        proxy.initialize(
            address(impl),
            governor,
            abi.encodeWithSelector(BridgeAssetAdapter.initialize.selector, operator, address(0))
        );
    }

    function test_Initialize_RevertWhen_CalledTwice() public {
        vm.expectRevert(); // OZ Initializable: InvalidInitialization
        adapter.initialize(operator, recipient);
    }

    //////////////////////////////////////////////////////
    /// --- view / conversions
    //////////////////////////////////////////////////////
    function test_Asset_ReturnsLiquidityAsset() public view {
        assertEq(adapter.asset(), address(usdc), "asset");
    }

    function test_ConvertToAssets_OneToOne() public view {
        assertEq(adapter.convertToAssets(0), 0, "zero");
        assertEq(adapter.convertToAssets(100e6), 100e6, "100 Open USD");
        assertEq(adapter.convertToAssets(type(uint256).max), type(uint256).max, "max");
    }

    function test_ConvertToShares_OneToOne() public view {
        assertEq(adapter.convertToShares(0), 0, "zero");
        assertEq(adapter.convertToShares(100e6), 100e6, "100 USDC");
        assertEq(adapter.convertToShares(type(uint256).max), type(uint256).max, "max");
    }

    //////////////////////////////////////////////////////
    /// --- modifiers / access control
    //////////////////////////////////////////////////////
    function test_RequestRedeem_RevertWhen_NotARM() public {
        vm.prank(alice);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.OnlyARM.selector);
        adapter.requestRedeem(100e6);
    }

    function test_RequestRedeem_RevertWhen_ZeroShares() public {
        vm.prank(arm);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ZeroShares.selector);
        adapter.requestRedeem(0);
    }

    function test_Redeem_RevertWhen_NotARM() public {
        vm.prank(alice);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.OnlyARM.selector);
        adapter.redeem(100e6);
    }

    function test_Redeem_RevertWhen_ZeroShares() public {
        vm.prank(arm);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ZeroShares.selector);
        adapter.redeem(0);
    }

    function test_SubmitRedeem_RevertWhen_NotOperatorOrOwner() public {
        vm.prank(alice);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        adapter.submitRedeem(100e6, bytes32("id"));
    }

    function test_SubmitRedeem_RevertWhen_ZeroShares() public {
        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ZeroShares.selector);
        adapter.submitRedeem(0, bytes32("id"));
    }

    function test_RequeueReturnedShares_RevertWhen_NotOperatorOrOwner() public {
        vm.prank(alice);
        vm.expectRevert(OwnableOperable.OnlyOperatorOrOwner.selector);
        adapter.requeueReturnedShares(1e6);
    }

    function test_RequeueReturnedShares_RevertWhen_ZeroShares() public {
        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ZeroShares.selector);
        adapter.requeueReturnedShares(0);
    }

    function test_OwnerSetters_RevertWhen_NotOwner() public {
        address[2] memory callers = [alice, operator];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(Ownable.OnlyOwner.selector);
            adapter.setRecipient(alice);
            vm.expectRevert(Ownable.OnlyOwner.selector);
            adapter.setSettlementFee(FEE);
            vm.expectRevert(Ownable.OnlyOwner.selector);
            adapter.setMinSubmitShares(1e6);
            vm.expectRevert(Ownable.OnlyOwner.selector);
            adapter.recoverExcessLiquidity();
            vm.stopPrank();
        }
    }

    //////////////////////////////////////////////////////
    /// --- owner config
    //////////////////////////////////////////////////////
    function test_SetRecipient_RevertWhen_ZeroAddress() public {
        vm.prank(governor);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.InvalidRecipient.selector);
        adapter.setRecipient(address(0));
    }

    function test_SetRecipient_UpdatesAndEmits() public {
        address newRecipient = makeAddr("newRecipient");

        vm.expectEmit(true, false, false, true, address(adapter));
        emit RecipientUpdated(newRecipient);
        vm.prank(governor);
        adapter.setRecipient(newRecipient);

        assertEq(adapter.recipient(), newRecipient, "recipient updated");
    }

    function test_SetSettlementFee_UpdatesAndEmits() public {
        vm.expectEmit(false, false, false, true, address(adapter));
        emit SettlementFeeUpdated(FEE);
        _setFee(FEE);
        assertEq(adapter.settlementFee(), FEE, "settlementFee");

        // The maximum is allowed.
        _setFee(adapter.MAX_SETTLEMENT_FEE());
        assertEq(adapter.settlementFee(), 20, "max settlementFee");
    }

    function test_SetSettlementFee_RevertWhen_AboveMax() public {
        vm.prank(governor);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.SettlementFeeTooHigh.selector);
        adapter.setSettlementFee(21);
    }

    function test_SetSettlementFee_RevertWhen_RedeemsInFlight() public {
        // Pending in the adapter.
        vm.prank(arm);
        adapter.requestRedeem(100e6);
        vm.prank(governor);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.RedeemsInFlight.selector);
        adapter.setSettlementFee(FEE);

        // Settling with the issuer.
        vm.prank(operator);
        adapter.submitRedeem(100e6, bytes32("id"));
        vm.prank(governor);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.RedeemsInFlight.selector);
        adapter.setSettlementFee(FEE);

        // Allowed again once everything is claimed.
        usdc.mint(address(adapter), 100e6);
        vm.prank(arm);
        adapter.redeem(100e6);
        _setFee(FEE);
        assertEq(adapter.settlementFee(), FEE, "settlementFee");
    }

    function test_SetMinSubmitShares_UpdatesAndEmits() public {
        vm.expectEmit(false, false, false, true, address(adapter));
        emit MinSubmitSharesUpdated(1e6);
        vm.prank(governor);
        adapter.setMinSubmitShares(1e6);

        assertEq(adapter.minSubmitShares(), 1e6, "minSubmitShares");
    }

    //////////////////////////////////////////////////////
    /// --- requestRedeem
    //////////////////////////////////////////////////////
    function test_RequestRedeem_PullsBaseAssetAndTracksPending() public {
        uint256 shares = 500e6;

        vm.expectEmit(false, false, false, true, address(adapter));
        emit RedeemRequested(shares, shares);
        vm.prank(arm);
        (uint256 sharesRequested, uint256 assetsExpected) = adapter.requestRedeem(shares);

        assertEq(sharesRequested, shares, "sharesRequested");
        assertEq(assetsExpected, shares, "assetsExpected (1:1)");
        assertEq(openUsd.balanceOf(arm), ARM_OPEN_USD_BALANCE - shares, "ARM Open USD post");
        assertEq(openUsd.balanceOf(address(adapter)), shares, "adapter Open USD post");
        assertEq(adapter.pendingShares(), shares, "pendingShares");
        assertEq(adapter.settlingShares(), 0, "settlingShares untouched");
    }

    function test_RequestRedeem_ExpectsOneToOne_WhenSettlementFeeSet() public {
        // assetsExpected stays 1:1 so the ARM's pendingRedeemAssets always nets out on claim, even if the
        // settlement fee changes between request and claim.
        _setFee(FEE);

        vm.prank(arm);
        (, uint256 assetsExpected) = adapter.requestRedeem(500e6);

        assertEq(assetsExpected, 500e6, "assetsExpected (1:1)");
    }

    function test_RequestRedeem_AccumulatesAcrossRequests() public {
        vm.prank(arm);
        adapter.requestRedeem(300e6);
        vm.prank(arm);
        adapter.requestRedeem(200e6);

        assertEq(adapter.pendingShares(), 500e6, "pendingShares accumulated");
        assertEq(openUsd.balanceOf(address(adapter)), 500e6, "adapter Open USD post");
    }

    //////////////////////////////////////////////////////
    /// --- submitRedeem
    //////////////////////////////////////////////////////
    function test_SubmitRedeem_MovesPendingToSettling() public {
        uint256 shares = 500e6;
        bytes32 redemptionId = keccak256("redemption-1");

        vm.prank(arm);
        adapter.requestRedeem(shares);

        vm.expectEmit(true, true, false, true, address(adapter));
        emit RedeemSubmitted(redemptionId, shares, recipient);
        vm.prank(operator);
        adapter.submitRedeem(shares, redemptionId);

        assertEq(openUsd.balanceOf(recipient), shares, "recipient Open USD post");
        assertEq(openUsd.balanceOf(address(adapter)), 0, "adapter Open USD post");
        assertEq(adapter.pendingShares(), 0, "pendingShares cleared");
        assertEq(adapter.settlingShares(), shares, "settlingShares");
    }

    function test_SubmitRedeem_PartialAmount() public {
        vm.prank(arm);
        adapter.requestRedeem(500e6);

        vm.prank(operator);
        adapter.submitRedeem(200e6, bytes32("id"));

        assertEq(adapter.pendingShares(), 300e6, "pendingShares remainder");
        assertEq(adapter.settlingShares(), 200e6, "settlingShares");
        assertEq(openUsd.balanceOf(recipient), 200e6, "recipient Open USD post");
    }

    function test_SubmitRedeem_CallableByOwner() public {
        vm.prank(arm);
        adapter.requestRedeem(100e6);

        vm.prank(governor);
        adapter.submitRedeem(100e6, bytes32("id"));

        assertEq(adapter.settlingShares(), 100e6, "settlingShares");
    }

    function test_SubmitRedeem_RevertWhen_ExceedsPending() public {
        vm.prank(arm);
        adapter.requestRedeem(100e6);

        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.RedeemAmountTooHigh.selector);
        adapter.submitRedeem(100e6 + 1, bytes32("id"));
    }

    function test_SubmitRedeem_RevertWhen_BelowMinSubmitShares() public {
        vm.prank(governor);
        adapter.setMinSubmitShares(1e6);
        vm.prank(arm);
        adapter.requestRedeem(100e6);

        // Below the issuer minimum the deposit would be neither credited nor returned.
        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.SubmitAmountTooLow.selector);
        adapter.submitRedeem(1e6 - 1, bytes32("id"));

        // Exactly the minimum is accepted.
        vm.prank(operator);
        adapter.submitRedeem(1e6, bytes32("id"));
        assertEq(adapter.settlingShares(), 1e6, "settlingShares");
    }

    function test_SubmitRedeem_RevertWhen_RecipientNotConfigured() public {
        // The recipient can't be zeroed through the public API, so force the storage slot to exercise the
        // defensive guard that stops `submitRedeem` from burning base assets to `address(0)`.
        vm.prank(arm);
        adapter.requestRedeem(100e6);

        // `recipient` occupies storage slot 50 (`forge inspect BridgeAssetAdapter storage-layout`).
        vm.store(address(adapter), bytes32(uint256(50)), bytes32(0));
        assertEq(adapter.recipient(), address(0), "recipient forced to zero");

        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.RecipientNotConfigured.selector);
        adapter.submitRedeem(100e6, bytes32("id"));
    }

    //////////////////////////////////////////////////////
    /// --- redeem, no settlement fee (Paxos behaviour)
    //////////////////////////////////////////////////////
    function test_Redeem_TransfersSettledUsdcToARM() public {
        uint256 shares = 500e6;
        _requestAndSubmit(shares);
        usdc.mint(address(adapter), shares);

        vm.expectEmit(false, false, false, true, address(adapter));
        emit RedeemClaimed(shares, shares, shares);
        vm.prank(arm);
        (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived) = adapter.redeem(shares);

        assertEq(sharesClaimed, shares, "sharesClaimed");
        assertEq(assetsExpected, shares, "assetsExpected");
        assertEq(assetsReceived, shares, "assetsReceived");
        assertEq(usdc.balanceOf(arm), shares, "ARM USDC post");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC post");
        assertEq(adapter.settlingShares(), 0, "settlingShares cleared");
    }

    function test_Redeem_PartialAmount() public {
        _requestAndSubmit(500e6);
        usdc.mint(address(adapter), 500e6);

        vm.prank(arm);
        adapter.redeem(200e6);

        assertEq(adapter.settlingShares(), 300e6, "settlingShares remainder");
        assertEq(usdc.balanceOf(arm), 200e6, "ARM USDC post");
        assertEq(usdc.balanceOf(address(adapter)), 300e6, "adapter USDC post");
    }

    function test_Redeem_RevertWhen_ExceedsSettling() public {
        _requestAndSubmit(100e6);
        usdc.mint(address(adapter), 200e6);

        vm.prank(arm);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.RedeemAmountTooHigh.selector);
        adapter.redeem(100e6 + 1);
    }

    function test_Redeem_RevertWhen_InsufficientSettledAssets() public {
        _requestAndSubmit(500e6);
        usdc.mint(address(adapter), 300e6);

        vm.prank(arm);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractOffchainIssuerAssetAdapter.InsufficientSettledAssets.selector, 500e6, 300e6)
        );
        adapter.redeem(500e6);
    }

    //////////////////////////////////////////////////////
    /// --- redeem, with settlement fee
    //////////////////////////////////////////////////////
    function test_Redeem_PaysSharesLessSettlementFee() public {
        uint256 shares = 1_000e6;
        // 0.1% of 1,000 = 1 USDC kept by the issuer.
        uint256 settled = 999e6;
        _setFee(FEE);
        _requestAndSubmit(shares);
        usdc.mint(address(adapter), settled);

        vm.expectEmit(false, false, false, true, address(adapter));
        emit RedeemClaimed(shares, shares, settled);
        vm.prank(arm);
        (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived) = adapter.redeem(shares);

        assertEq(sharesClaimed, shares, "sharesClaimed");
        assertEq(assetsExpected, shares, "assetsExpected stays 1:1");
        assertEq(assetsReceived, settled, "assetsReceived after fee");
        assertEq(usdc.balanceOf(arm), settled, "ARM USDC post");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC post");
        assertEq(adapter.settlingShares(), 0, "settlingShares cleared");
    }

    function test_Redeem_RevertWhen_SettledBelowFeeAdjustedAmount() public {
        _setFee(FEE);
        _requestAndSubmit(1_000e6);
        // The issuer kept more than the configured 0.1% fee.
        usdc.mint(address(adapter), 999e6 - 1);

        vm.prank(arm);
        vm.expectRevert(
            abi.encodeWithSelector(
                AbstractOffchainIssuerAssetAdapter.InsufficientSettledAssets.selector, 999e6, 999e6 - 1
            )
        );
        adapter.redeem(1_000e6);
    }

    function test_Redeem_DoesNotTakeLaterSettlement() public {
        // Two submissions settle in full. Each claim takes only its own fee-adjusted amount, so the
        // first claim cannot drain USDC that belongs to the second.
        _setFee(FEE);
        _requestAndSubmit(1_000e6);
        _requestAndSubmit(1_000e6);
        usdc.mint(address(adapter), 2 * 999e6);

        vm.prank(arm);
        adapter.redeem(1_000e6);
        assertEq(usdc.balanceOf(arm), 999e6, "first claim");
        assertEq(usdc.balanceOf(address(adapter)), 999e6, "second settlement untouched");

        vm.prank(arm);
        adapter.redeem(1_000e6);
        assertEq(usdc.balanceOf(arm), 2 * 999e6, "both claims");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC post");
    }

    function test_Redeem_RoundsSettledAssetsDown() public {
        _setFee(FEE);
        // 3 * 9,990 / 10,000 = 2.997, rounded down to 2.
        _requestAndSubmit(3);
        usdc.mint(address(adapter), 2);

        vm.prank(arm);
        (,, uint256 assetsReceived) = adapter.redeem(3);

        assertEq(assetsReceived, 2, "rounded down");
    }

    //////////////////////////////////////////////////////
    /// --- requeueReturnedShares
    //////////////////////////////////////////////////////
    function test_RequeueReturnedShares_MovesReturnedSharesBackToPending() public {
        _requestAndSubmit(500e6);
        // The issuer rejects the deposit and returns the Open USD to the adapter.
        vm.prank(recipient);
        openUsd.transfer(address(adapter), 500e6);

        vm.expectEmit(false, false, false, true, address(adapter));
        emit ReturnedSharesRequeued(500e6);
        vm.prank(operator);
        adapter.requeueReturnedShares(500e6);

        assertEq(adapter.pendingShares(), 500e6, "pendingShares");
        assertEq(adapter.settlingShares(), 0, "settlingShares");

        // The returned shares can be submitted again.
        vm.prank(operator);
        adapter.submitRedeem(500e6, bytes32("retry"));
        assertEq(openUsd.balanceOf(recipient), 500e6, "resubmitted");
    }

    function test_RequeueReturnedShares_PartialReturn() public {
        // 300 still pending in the adapter, 200 settling, and the issuer returns 120 of it.
        vm.prank(arm);
        adapter.requestRedeem(500e6);
        vm.prank(operator);
        adapter.submitRedeem(200e6, bytes32("id"));
        vm.prank(recipient);
        openUsd.transfer(address(adapter), 120e6);

        vm.prank(governor);
        adapter.requeueReturnedShares(120e6);

        assertEq(adapter.pendingShares(), 420e6, "pendingShares");
        assertEq(adapter.settlingShares(), 80e6, "settlingShares");
    }

    function test_RequeueReturnedShares_RevertWhen_AboveReturnedBalance() public {
        // 300 pending and 200 settling, but nothing returned: the adapter only holds the pending shares.
        vm.prank(arm);
        adapter.requestRedeem(500e6);
        vm.prank(operator);
        adapter.submitRedeem(200e6, bytes32("id"));

        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ReturnedSharesTooHigh.selector);
        adapter.requeueReturnedShares(1);
    }

    function test_RequeueReturnedShares_RevertWhen_AboveSettlingShares() public {
        _requestAndSubmit(100e6);
        // More base asset than is settling arrives, e.g. a donation on top of a returned deposit.
        openUsd.mint(address(adapter), 150e6);

        vm.prank(operator);
        vm.expectRevert(AbstractOffchainIssuerAssetAdapter.ReturnedSharesTooHigh.selector);
        adapter.requeueReturnedShares(100e6 + 1);

        // Up to `settlingShares` is accepted.
        vm.prank(operator);
        adapter.requeueReturnedShares(100e6);
        assertEq(adapter.settlingShares(), 0, "settlingShares");
    }

    //////////////////////////////////////////////////////
    /// --- recoverExcessLiquidity
    //////////////////////////////////////////////////////
    function test_RecoverExcessLiquidity_TransfersOnlyBalanceAboveSettlingShares() public {
        _requestAndSubmit(300e6);
        usdc.mint(address(adapter), 300e6 + 40e6);

        vm.expectEmit(true, false, false, true, address(adapter));
        emit ExcessLiquidityRecovered(arm, 40e6);
        vm.prank(governor);
        adapter.recoverExcessLiquidity();

        assertEq(usdc.balanceOf(arm), 40e6, "only the excess is recovered");
        assertEq(usdc.balanceOf(address(adapter)), 300e6, "settlingShares-backed balance untouched");
    }

    function test_RecoverExcessLiquidity_NoExcess_TransfersNothing() public {
        _requestAndSubmit(100e6);
        usdc.mint(address(adapter), 100e6);

        vm.prank(governor);
        adapter.recoverExcessLiquidity();

        assertEq(usdc.balanceOf(arm), 0, "nothing to recover");
        assertEq(usdc.balanceOf(address(adapter)), 100e6, "adapter balance untouched");
    }

    function test_RecoverExcessLiquidity_KeepsOnlyFeeAdjustedOwed() public {
        // The issuer settled 1:1 even though a 0.1% fee is configured, so the fee-sized difference is excess.
        _setFee(FEE);
        _requestAndSubmit(1_000e6);
        usdc.mint(address(adapter), 1_000e6);

        vm.prank(governor);
        adapter.recoverExcessLiquidity();

        assertEq(usdc.balanceOf(arm), 1e6, "fee-sized excess recovered");
        assertEq(usdc.balanceOf(address(adapter)), 999e6, "owed amount kept");

        // The claim still succeeds with what's left.
        vm.prank(arm);
        adapter.redeem(1_000e6);
        assertEq(usdc.balanceOf(arm), 1_000e6, "ARM got everything");
    }

    //////////////////////////////////////////////////////
    /// --- lifecycle
    //////////////////////////////////////////////////////
    function test_Lifecycle_PartialFlow() public {
        // Queue 300, submit only 200.
        vm.prank(arm);
        adapter.requestRedeem(300e6);
        vm.prank(operator);
        adapter.submitRedeem(200e6, bytes32("id"));

        // The issuer settles the first 150; ARM claims it.
        usdc.mint(address(adapter), 150e6);
        vm.prank(arm);
        adapter.redeem(150e6);
        assertEq(adapter.settlingShares(), 50e6, "settlingShares after first claim");

        // The remaining 50 settling shares are not claimable until USDC arrives.
        vm.prank(arm);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractOffchainIssuerAssetAdapter.InsufficientSettledAssets.selector, 50e6, 0)
        );
        adapter.redeem(50e6);

        // The issuer settles the rest; ARM claims it.
        usdc.mint(address(adapter), 50e6);
        vm.prank(arm);
        adapter.redeem(50e6);

        assertEq(adapter.pendingShares(), 100e6, "pendingShares remainder");
        assertEq(adapter.settlingShares(), 0, "settlingShares cleared");
        assertEq(openUsd.balanceOf(address(adapter)), 100e6, "adapter Open USD post");
        assertEq(usdc.balanceOf(arm), 200e6, "ARM USDC post");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC post");
    }
}
