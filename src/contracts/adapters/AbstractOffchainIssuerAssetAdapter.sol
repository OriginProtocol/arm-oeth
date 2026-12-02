// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {IAssetAdapter, IERC20} from "../Interfaces.sol";
import {OwnableOperable} from "../OwnableOperable.sol";

/**
 * @title Abstract off-chain issuer asset adapter
 * @notice Base adapter for redeeming issuer stablecoins through an off-chain redemption service that settles the
 * liquidity asset back to the adapter on-chain. For example, Paxos Actions for PYUSD/USDG, or a Bridge
 * liquidation address for Open USD, both settling USDC.
 * @dev Redemptions move through three stages:
 * 1. `requestRedeem` pulls base assets from the ARM into `pendingShares`.
 * 2. `submitRedeem` sends pending base assets to the issuer's deposit `recipient` and moves them to `settlingShares`.
 * 3. The issuer settles the liquidity asset to this adapter and the ARM claims it with `redeem`.
 * The issuer may keep a settlement fee, so each settled share pays out `1 - settlementFee` liquidity assets.
 * `recipient`, `pendingShares` and `settlingShares` sit in slots 50-52, matching the deployed `PaxosAssetAdapter`
 * implementation, so its proxies can be upgraded to a subclass of this contract.
 * @author Origin Protocol Inc
 */
abstract contract AbstractOffchainIssuerAssetAdapter is Initializable, IAssetAdapter, OwnableOperable {
    /// @notice Fee scale for `settlementFee`. 10,000 = 100%.
    uint256 public constant FEE_SCALE = 10_000;
    /// @notice Maximum settlement fee the owner can set. 20 = 0.2%.
    /// Matches the ARM's maximum cross price discount (0.998e36), so `crossPrice <= 1 - settlementFee` can always hold.
    uint256 public constant MAX_SETTLEMENT_FEE = 20;

    /// @notice ARM contract authorized to request and claim redemptions.
    address public immutable arm;
    /// @notice Issuer stablecoin supplied by the ARM.
    IERC20 public immutable baseAsset;
    /// @notice Liquidity stablecoin received after issuer settlement.
    IERC20 public immutable liquidityAsset;

    /// @notice On-chain issuer deposit address that redeems submitted base assets.
    /// For example, a Paxos deposit address or a Bridge liquidation address.
    address public recipient;
    /// @notice Base asset amount queued in the adapter but not yet sent to the issuer.
    uint256 public pendingShares;
    /// @notice Base asset amount sent to the issuer and awaiting on-chain liquidity asset settlement.
    uint256 public settlingShares;
    /// @notice Fee the issuer keeps on settlement, so each claimed share pays out `1 - settlementFee`.
    /// 0 = settles 1:1, 10 = 0.1% fee, 20 = 0.2% fee (the maximum).
    /// The ARM values queued shares 1:1 at its `crossPrice`, so the ARM's `crossPrice` for this base asset must be
    /// at most `1 - settlementFee`. For example, a 10 = 0.1% fee needs a `crossPrice` of at most 0.999e36.
    /// Otherwise `totalAssets()` overstates queued assets and LPs who exit early pass the fee to LPs who stay.
    /// The fee can only change while nothing is pending or settling. To raise it: drain the ARM's on-hand and
    /// queued base asset (the ARM's `setCrossPrice` reverts while it has exposure), lower the ARM's `crossPrice`,
    /// then raise the fee. To lower it: lower the fee, then raise the ARM's `crossPrice` if wanted.
    uint256 public settlementFee;
    /// @notice Minimum base asset amount per submission, as issuers neither credit nor return deposits below their
    /// minimum. For example, `1e6` is 1 Open USD. 0 disables the check.
    /// A pending remainder below the minimum waits until more is queued or the owner lowers the minimum.
    uint256 public minSubmitShares;

    error InvalidRecipient(); // 0x9c8d2cd2
    error RecipientNotConfigured(); // 0x4603a836
    error RedeemAmountTooHigh(); // 0xc4526429
    error SubmitAmountTooLow(); // 0x6a1dc372
    error ReturnedSharesTooHigh(); // 0xf9cb3000
    error RedeemsInFlight(); // 0x942a06d8
    error InsufficientSettledAssets(uint256 required, uint256 available); // 0x34b0f470
    error SettlementFeeTooHigh(); // 0x1f5a6e31
    error OnlyARM(); // 0x1628bf2a
    error ZeroShares(); // 0x9811e0c7
    error DecimalsMismatch(); // 0x5a8dbaed

    event RecipientUpdated(address indexed recipient);
    event SettlementFeeUpdated(uint256 settlementFee);
    event MinSubmitSharesUpdated(uint256 minSubmitShares);
    /// @notice Emitted when base assets are queued for redemption, where `100e6` is 100 tokens for 6-decimal assets.
    event RedeemRequested(uint256 shares, uint256 assetsExpected);
    event RedeemSubmitted(bytes32 indexed redemptionId, uint256 shares, address indexed recipient);
    /// @notice Emitted when settled liquidity assets are transferred to the ARM, where `100e6` is 100 USDC.
    event RedeemClaimed(uint256 shares, uint256 assetsExpected, uint256 assetsReceived);
    /// @notice Emitted when base assets the issuer returned are queued again for submission.
    event ReturnedSharesRequeued(uint256 shares);
    event ExcessLiquidityRecovered(address indexed to, uint256 amount);

    modifier onlyARM() {
        if (msg.sender != arm) revert OnlyARM();
        _;
    }

    modifier nonZeroShares(uint256 shares) {
        if (shares == 0) revert ZeroShares();
        _;
    }

    /// @param _arm ARM contract authorized to use the adapter.
    /// @param _baseAsset Issuer stablecoin to redeem.
    /// @param _liquidityAsset Liquidity stablecoin received after issuer settlement.
    constructor(address _arm, address _baseAsset, address _liquidityAsset) {
        arm = _arm;
        baseAsset = IERC20(_baseAsset);
        liquidityAsset = IERC20(_liquidityAsset);

        if (baseAsset.decimals() != liquidityAsset.decimals()) revert DecimalsMismatch();

        _setOwner(address(0));
        _disableInitializers();
    }

    /// @dev Sets the operator and issuer recipient. Subclasses expose it as `initialize` with the `initializer`
    ///      modifier, so `Subclass.initialize.selector` resolves in deploy scripts.
    /// @param _operator Account that can submit queued redemptions to the issuer.
    /// @param _recipient Issuer on-chain deposit address. Must be non-zero, otherwise reverts.
    function _initialize(address _operator, address _recipient) internal onlyInitializing {
        _initOwnableOperable(_operator);
        _setRecipient(_recipient);
    }

    ////////////////////////////////////////////////////
    ///                 Owner config
    ////////////////////////////////////////////////////

    /// @notice Set the issuer deposit address used for future submissions.
    /// @param _recipient Issuer deposit address for the adapter's base asset.
    function setRecipient(address _recipient) external onlyOwner {
        _setRecipient(_recipient);
    }

    /// @notice Set the fee the issuer keeps on settlement.
    /// @dev Reverts while any base asset is pending or settling, as the fee applies to every claim. Keep the ARM's
    ///      `crossPrice` at most `1 - settlementFee` (see `settlementFee` for the procedure).
    /// @param _settlementFee 0 = settles 1:1, 10 = 0.1% fee, 20 = 0.2% fee (the maximum).
    function setSettlementFee(uint256 _settlementFee) public virtual onlyOwner {
        if (_settlementFee > MAX_SETTLEMENT_FEE) revert SettlementFeeTooHigh();
        if (pendingShares != 0 || settlingShares != 0) revert RedeemsInFlight();
        settlementFee = _settlementFee;

        emit SettlementFeeUpdated(_settlementFee);
    }

    /// @notice Set the minimum base asset amount per submission.
    /// @param _minSubmitShares For example, `1e6` is 1 Open USD. 0 disables the check.
    function setMinSubmitShares(uint256 _minSubmitShares) external onlyOwner {
        minSubmitShares = _minSubmitShares;

        emit MinSubmitSharesUpdated(_minSubmitShares);
    }

    ////////////////////////////////////////////////////
    ///                 Operator
    ////////////////////////////////////////////////////

    /// @notice Submit queued base assets to the issuer for redemption.
    /// @param shares Base asset amount to send. For example, `100e6` is 100 PYUSD/USDG/Open USD.
    /// @param redemptionId Off-chain reconciliation identifier, emitted in `RedeemSubmitted`.
    function submitRedeem(uint256 shares, bytes32 redemptionId) external onlyOperatorOrOwner nonZeroShares(shares) {
        _submitRedeem(shares, redemptionId);
    }

    /// @notice Queue base assets the issuer returned to this adapter (e.g. a rejected deposit) for resubmission.
    /// @dev The adapter can't tell an issuer refund from any other transfer of the base asset, so the operator must
    ///      first confirm the issuer refunded the deposit (e.g. a Bridge drain in the `refunded` state).
    ///      The shares move back from settling to pending, so the ARM's pending redeem value is unchanged.
    /// @param shares Base asset amount the issuer returned. Must not exceed the base asset held above
    ///        `pendingShares`, nor `settlingShares`.
    function requeueReturnedShares(uint256 shares) external onlyOperatorOrOwner nonZeroShares(shares) {
        uint256 pendingSharesMem = pendingShares;
        uint256 settlingSharesMem = settlingShares;
        uint256 balance = baseAsset.balanceOf(address(this));
        uint256 returned = balance > pendingSharesMem ? balance - pendingSharesMem : 0;
        if (shares > returned || shares > settlingSharesMem) revert ReturnedSharesTooHigh();

        settlingShares = settlingSharesMem - shares;
        pendingShares = pendingSharesMem + shares;

        emit ReturnedSharesRequeued(shares);
    }

    /// @notice Recovers liquidity asset held beyond what `settlingShares` still owes after the settlement fee,
    ///         e.g. donated tokens, a fee lower than `settlementFee`, or a settlement that arrived after its
    ///         `settlingShares` was already closed out.
    /// @dev The recovered liquidity asset is always sent to the ARM.
    function recoverExcessLiquidity() external onlyOwner {
        uint256 balance = liquidityAsset.balanceOf(address(this));
        uint256 owed = _settledAssets(settlingShares);
        uint256 excess = balance > owed ? balance - owed : 0;

        liquidityAsset.transfer(arm, excess);

        emit ExcessLiquidityRecovered(arm, excess);
    }

    ////////////////////////////////////////////////////
    ///                 IAssetAdapter
    ////////////////////////////////////////////////////

    /// @notice Returns the liquidity asset produced by issuer settlement.
    function asset() external view returns (address) {
        return address(liquidityAsset);
    }

    /// @notice Converts base stablecoin shares into expected liquidity assets at 1:1.
    /// @param shares Base asset amount.
    /// @return assets Expected liquidity asset amount.
    function convertToAssets(uint256 shares) external pure returns (uint256 assets) {
        return shares;
    }

    /// @notice Converts liquidity assets into expected base stablecoin shares at 1:1.
    /// @param assets Liquidity asset amount.
    /// @return shares Expected base asset amount.
    function convertToShares(uint256 assets) external pure returns (uint256 shares) {
        return assets;
    }

    /// @notice Pulls base assets from the ARM and queues them for issuer redemption.
    /// @param shares Base asset amount to queue.
    /// @return sharesRequested Base asset amount queued.
    /// @return assetsExpected Expected liquidity assets before any settlement fee, 1:1 with shares.
    function requestRedeem(uint256 shares)
        external
        onlyARM
        nonZeroShares(shares)
        returns (uint256 sharesRequested, uint256 assetsExpected)
    {
        pendingShares += shares;
        baseAsset.transferFrom(arm, address(this), shares);

        sharesRequested = shares;
        assetsExpected = shares;

        _emitRedeemRequested(sharesRequested, assetsExpected);
    }

    /// @notice Claims liquidity assets the issuer settled to this adapter and sends them to the ARM.
    /// @dev Pays `shares` less the settlement fee. The ARM keeps any fee as a shortfall in `totalAssets()`.
    ///      If the issuer pays less than `shares * (1 - settlementFee)`, the claim reverts until the owner tops up
    ///      the missing liquidity asset on this adapter. The fee is floored once per claim, so a claim spanning
    ///      several settlements can need 1 wei more than issuer payouts floored per settlement; claim per settlement
    ///      or top up the wei.
    /// @param shares Base asset amount represented by the settled redemption.
    /// @return sharesClaimed Base asset amount claimed.
    /// @return assetsExpected Expected liquidity assets before the settlement fee, 1:1 with shares.
    /// @return assetsReceived Liquidity assets transferred to the ARM after the settlement fee.
    function redeem(uint256 shares)
        external
        onlyARM
        nonZeroShares(shares)
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        uint256 settlingSharesMem = settlingShares;
        if (shares > settlingSharesMem) revert RedeemAmountTooHigh();

        assetsReceived = _settledAssets(shares);
        uint256 available = liquidityAsset.balanceOf(address(this));
        if (available < assetsReceived) revert InsufficientSettledAssets(assetsReceived, available);

        settlingShares = settlingSharesMem - shares;
        liquidityAsset.transfer(arm, assetsReceived);

        sharesClaimed = shares;
        assetsExpected = shares;

        _emitRedeemClaimed(sharesClaimed, assetsExpected, assetsReceived);
    }

    ////////////////////////////////////////////////////
    ///                 Internal
    ////////////////////////////////////////////////////

    /// @dev Sends `shares` of pending base asset to the issuer recipient. Callers check access and non-zero shares.
    function _submitRedeem(uint256 shares, bytes32 redemptionId) internal {
        uint256 pendingSharesMem = pendingShares;
        if (shares > pendingSharesMem) revert RedeemAmountTooHigh();
        if (shares < minSubmitShares) revert SubmitAmountTooLow();

        address recipientMem = recipient;
        if (recipientMem == address(0)) revert RecipientNotConfigured();

        pendingShares = pendingSharesMem - shares;
        settlingShares += shares;
        baseAsset.transfer(recipientMem, shares);

        _emitRedeemSubmitted(redemptionId, shares, recipientMem);
    }

    /// @dev Liquidity assets the issuer settles for `shares` after the settlement fee, rounded down.
    function _settledAssets(uint256 shares) internal view returns (uint256) {
        return shares * (FEE_SCALE - settlementFee) / FEE_SCALE;
    }

    function _setRecipient(address _recipient) internal {
        if (_recipient == address(0)) revert InvalidRecipient();
        recipient = _recipient;

        _emitRecipientUpdated(_recipient);
    }

    ////////////////////////////////////////////////////
    ///                 Event hooks
    ////////////////////////////////////////////////////
    // Subclasses can override these to keep the event topics of an already deployed implementation.

    function _emitRecipientUpdated(address _recipient) internal virtual {
        emit RecipientUpdated(_recipient);
    }

    function _emitRedeemRequested(uint256 shares, uint256 assetsExpected) internal virtual {
        emit RedeemRequested(shares, assetsExpected);
    }

    function _emitRedeemSubmitted(bytes32 redemptionId, uint256 shares, address _recipient) internal virtual {
        emit RedeemSubmitted(redemptionId, shares, _recipient);
    }

    function _emitRedeemClaimed(uint256 shares, uint256 assetsExpected, uint256 assetsReceived) internal virtual {
        emit RedeemClaimed(shares, assetsExpected, assetsReceived);
    }
}
