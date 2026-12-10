// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IARMBaseAssets, IAssetAdapter, IEthenaMinting} from "../Interfaces.sol";
import {OwnableOperable} from "../OwnableOperable.sol";

/// @notice FIFO settlement of USDe into USDC through Ethena's whitelisted mint/redeem service.
/// @dev The operator approves an exact RFQ order on-chain. Ethena's REDEEMER_ROLE relayer executes it
///      using EIP1271, then the ARM claims USDC. The adapter proxy must be whitelisted by Ethena.
contract USDeAssetAdapter is Initializable, IAssetAdapter, IERC1271, OwnableOperable {
    using SafeERC20 for IERC20;

    uint256 private constant UNWIND_CLAIM_FLAG = 1 << 255;

    uint256 internal constant USDE_SCALE = 1e12;
    uint256 private constant PRICE_SCALE = 1e36;
    /// @notice Maximum underlying per redemption request. 10_000_000e18 = 10 million USDe.
    uint256 public constant MAX_USDE_PER_REQUEST = 10_000_000e18;
    /// @notice USDC ARM proxy that queues redemptions and receives settlement proceeds.
    address public immutable arm;
    /// @notice Underlying token redeemed through Ethena. 1e18 = 1 USDe.
    IERC20 public immutable usde;
    /// @notice Token received from Ethena and paid to the ARM. 1e6 = 1 USDC.
    IERC20 public immutable usdc;
    /// @notice Ethena mint and redeem contract that validates and settles orders.
    IEthenaMinting public immutable minting;

    struct Request {
        uint256 shares;
        uint256 assetsExpected;
        uint256 usdeAmount;
        address _deprecatedUnstaker;
        bytes32 orderHash;
        uint128 nonce;
        uint128 usdcAmount;
    }

    /// @notice Queued redemptions keyed by request ID. Entries are cleared on claim or unwind.
    mapping(uint256 => Request) public requests;
    /// @notice Number of redemptions ever queued. This is also the next request ID.
    uint256 public totalRequests;
    /// @notice ID of the current FIFO head, or totalRequests when the queue is empty.
    uint256 public nextPendingIndex;
    /// @notice Whether an order hash has a stored authorization.
    /// @dev Execution also requires the quoted payout to meet the ARM's live cross-price floor.
    mapping(bytes32 => bool) public approvedOrders;
    /// @notice Whether a nonce has been assigned to an order. It stays reserved after cancellation or claim.
    mapping(uint128 => bool) public reservedNonces;
    // Reserve the three retired fee and gas slots to preserve proxy storage.
    uint256[3] private _deprecatedRedeemCosts;
    mapping(bytes32 => uint256) private orderRequestIdsPlusOne;

    /// @dev Reserved for future proxy storage.
    uint256[41] private _gap;

    modifier onlyARM() {
        require(msg.sender == arm, "Adapter: only ARM");

        _;
    }

    /// @param _arm USDC ARM proxy that owns the base asset and calls the adapter.
    /// @param _usde USDe token address.
    /// @param _usdc USDC settlement token address.
    /// @param _minting Ethena mint and redeem contract address.
    constructor(address _arm, address _usde, address _usdc, address _minting) {
        require(_arm != address(0) && _minting != address(0), "Adapter: invalid address");

        arm = _arm;
        usde = IERC20(_usde);
        usdc = IERC20(_usdc);
        minting = IEthenaMinting(_minting);
        require(
            IERC20Metadata(_usde).decimals() == 18 && IERC20Metadata(_usdc).decimals() == 6, "Adapter: invalid decimals"
        );
        require(minting.usde() == _usde, "Adapter: invalid USDe");

        _setOwner(address(0));
        _disableInitializers();
    }

    event RedeemRequested(uint256 indexed requestId, uint256 shares, uint256 assetsExpected);
    event OrderAuthorized(
        uint256 indexed requestId,
        bytes32 indexed orderHash,
        uint128 nonce,
        uint128 usdcAmount,
        uint120 expiry,
        string orderId
    );
    event OrderCancelled(uint256 indexed requestId, bytes32 indexed orderHash);
    event RedeemUnwound(uint256 indexed requestId, uint256 usdeAmount, uint256 assetsExpected);

    /// @param _operator Operator that approves RFQs.
    function initialize(address _operator) external initializer {
        _initOwnableOperable(_operator);
        usde.forceApprove(address(minting), type(uint256).max);
    }

    /// @notice Returns the settlement token.
    /// @return The USDC address.
    function asset() external view returns (address) {
        return address(usdc);
    }

    /// @notice Authorize one whole request's RFQ, with this adapter as both benefactor and beneficiary.
    /// @dev Submit the same order to Ethena's API with signature_type=EIP1271 and signature=0x.
    ///      The on-chain Signature struct uses signature_type=1 and empty signature_bytes.
    ///      Orders cannot share nonces, including Ethena's uint64 nonce aliases.
    ///      Net USDC proceeds must meet the ARM's live valuation of the pending USDe.
    /// @param requestId Queued redemption to settle.
    /// @param order Exact Ethena order for the request. Amounts use 18 decimals for USDe and 6 for USDC.
    function authorizeOrder(uint256 requestId, IEthenaMinting.Order calldata order) external onlyOperatorOrOwner {
        Request storage request = requests[requestId];
        require(request.shares > 0, "Adapter: request not ready");
        require(request.orderHash == bytes32(0), "Adapter: order exists");
        require(
            order.order_type == IEthenaMinting.OrderType.REDEEM && order.benefactor == address(this)
                && order.beneficiary == address(this) && order.collateral_asset == address(usdc)
                && order.usde_amount == request.usdeAmount && order.expiry >= block.timestamp,
            "Adapter: invalid order"
        );
        require(
            order.nonce > 0 && order.nonce <= type(uint64).max && !reservedNonces[order.nonce], "Adapter: invalid nonce"
        );

        minting.verifyNonce(address(this), order.nonce);
        require(order.collateral_amount >= _minimumRedeemUSDC(request.usdeAmount), "Adapter: below cross price");

        bytes32 orderHash = minting.hashOrder(order);
        request.orderHash = orderHash;
        request.nonce = order.nonce;
        request.usdcAmount = order.collateral_amount;
        reservedNonces[order.nonce] = true;
        approvedOrders[orderHash] = true;
        orderRequestIdsPlusOne[orderHash] = requestId + 1;

        emit OrderAuthorized(requestId, orderHash, order.nonce, order.collateral_amount, order.expiry, order.order_id);
    }

    /// @notice Revoke an unexecuted order so an expired or rejected RFQ can be replaced.
    /// @dev Consumed orders cannot be cancelled. Cancelled nonces remain reserved to avoid reuse.
    /// @param requestId Withdrawal request whose RFQ should be revoked.
    /// @param expectedOrderHash Exact authorization observed by the caller; replacements must not be revoked.
    function cancelOrder(uint256 requestId, bytes32 expectedOrderHash) external onlyOperatorOrOwner {
        Request storage request = requests[requestId];
        bytes32 orderHash = request.orderHash;
        require(orderHash != bytes32(0), "Adapter: no order");
        require(orderHash == expectedOrderHash, "Adapter: order changed");

        _revokeOrder(requestId, request);
        request.orderHash = bytes32(0);
        request.nonce = 0;
        request.usdcAmount = 0;
    }

    /// @dev Verify that Ethena has not consumed the nonce, then revoke the order hash.
    /// @param requestId Queued redemption whose authorization is being revoked.
    /// @param request Stored redemption and its active order.
    function _revokeOrder(uint256 requestId, Request storage request) internal {
        bytes32 orderHash = request.orderHash;
        minting.verifyNonce(address(this), request.nonce);
        delete approvedOrders[orderHash];
        delete orderRequestIdsPlusOne[orderHash];

        emit OrderCancelled(requestId, orderHash);
    }

    /// @notice Validate an authorized Ethena order against the ARM's live cross-price floor.
    /// @dev Ethena submits empty signature bytes. This adapter validates the order hash against stored authorization.
    /// @param hash EIP-712 order hash returned by Ethena's mint and redeem contract.
    /// @return The ERC-1271 selector for a valid authorization, or 0xffffffff.
    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        uint256 idPlusOne = orderRequestIdsPlusOne[hash];

        if (idPlusOne == 0) return bytes4(0xffffffff);
        Request storage request = requests[idPlusOne - 1];

        return request.usdcAmount >= _minimumRedeemUSDC(request.usdeAmount)
            ? IERC1271.isValidSignature.selector
            : bytes4(0xffffffff);
    }

    /// @notice True only when Ethena has consumed this non-zero nonce. Unexpected failures propagate.
    /// @param requestId Queued redemption whose authorized nonce is checked.
    /// @return Whether the order nonce was consumed.
    function orderExecuted(uint256 requestId) public view returns (bool) {
        Request storage request = requests[requestId];

        if (request.orderHash == bytes32(0)) return false;
        try minting.verifyNonce(address(this), request.nonce) returns (uint128, uint256, uint256) {
            return false;
        } catch (bytes memory reason) {
            if (keccak256(reason) == keccak256(abi.encodeWithSelector(IEthenaMinting.InvalidNonce.selector))) {
                return true;
            }
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
    }

    /// @dev Clear the settled FIFO prefix matching the requested amount and pay the ARM the quoted USDC.
    /// @param shares Total base amount to claim in 18-decimal units.
    /// @return sharesClaimed Base amount cleared in 18-decimal units.
    /// @return assetsExpected Gross pending amount cleared in 6-decimal USDC units.
    /// @return assetsReceived USDC sent to the ARM in 6-decimal units. 1e6 = 1 USDC.
    function _claimUSDC(uint256 shares)
        internal
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        require(shares > 0, "Adapter: zero shares");

        uint256 cursor = nextPendingIndex;
        while (cursor < totalRequests && sharesClaimed < shares) {
            Request storage request = requests[cursor];
            require(sharesClaimed + request.shares <= shares, "Adapter: invalid redeem amount");
            require(orderExecuted(cursor), "Adapter: order not executed");

            sharesClaimed += request.shares;
            assetsExpected += request.assetsExpected;
            assetsReceived += request.usdcAmount;
            delete approvedOrders[request.orderHash];
            delete orderRequestIdsPlusOne[request.orderHash];
            delete requests[cursor++];
        }
        require(sharesClaimed == shares, "Adapter: redeem exceeds claimable");

        nextPendingIndex = cursor;
        usdc.safeTransfer(arm, assetsReceived);
    }

    /// @notice Current minimum net payout in USDC units. At 0.999, 1 million USDe requires 999,000 USDC.
    /// @param requestId Queued redemption to value at its base asset's current ARM cross price.
    /// @return The minimum net USDC payout in six-decimal units.
    function minimumRedeemUSDC(uint256 requestId) external view returns (uint256) {
        Request storage request = requests[requestId];
        require(request.shares > 0, "Adapter: no request");

        return _minimumRedeemUSDC(request.usdeAmount);
    }

    /// @dev Apply the registered base asset's live cross price to gross USDC.
    ///      Round up because the ARM marks the aggregate pending balance.
    /// @param usdeAmount Rounded underlying amount in 18-decimal units. 1e18 = 1 USDe.
    /// @return Minimum net payout in 6-decimal USDC units. 1e6 = 1 USDC.
    function _minimumRedeemUSDC(uint256 usdeAmount) internal view returns (uint256) {
        (,,,, uint128 crossPrice,,,, address adapter) = IARMBaseAssets(arm).baseAssetConfigs(address(usde));
        require(adapter == address(this) && crossPrice > 0, "Adapter: base not registered");

        return Math.mulDiv(usdeAmount / USDE_SCALE, crossPrice, PRICE_SCALE, Math.Rounding.Ceil);
    }

    /// @dev Ethena truncates RFQ amounts to nine significant digits, e.g. 1,000.123459 to 1,000.12345 USDe.
    /// @param amount Underlying amount before RFQ rounding in 18-decimal units. 1e18 = 1 USDe.
    /// @return Amount rounded down in the same units.
    function _roundRFQAmount(uint256 amount) internal pure returns (uint256) {
        require(amount <= MAX_USDE_PER_REQUEST, "Adapter: USDe amount exceeds request cap");

        uint256 magnitude = Math.log10(amount);

        if (magnitude < 9) return amount;
        uint256 unit = 10 ** (magnitude - 8);

        return amount / unit * unit;
    }

    /// @dev Append a redemption to the FIFO queue. The ARM applies its cross price to the gross pending value.
    /// @param usdeAmount Rounded underlying amount to settle in 18-decimal units. 1e18 = 1 USDe.
    /// @return sharesRequested Base amount queued in 18-decimal units.
    /// @return assetsExpected Gross pending amount in 6-decimal USDC units. 1e6 = 1 USDC.
    function _queue(uint256 usdeAmount) internal returns (uint256 sharesRequested, uint256 assetsExpected) {
        require(usdeAmount >= USDE_SCALE, "Adapter: amount too small");

        assetsExpected = usdeAmount / USDE_SCALE;
        uint256 requestId = totalRequests++;
        requests[requestId] = Request(usdeAmount, assetsExpected, usdeAmount, address(0), bytes32(0), 0, 0);

        emit RedeemRequested(requestId, usdeAmount, assetsExpected);

        return (usdeAmount, assetsExpected);
    }

    /// @notice Dollar parity, scaled from USDe to USDC. 1e18 USDe = 1e6 USDC before fees.
    /// @param shares Amount in 18-decimal USDe units. 1e18 = 1 USDe.
    /// @return assets Value in 6-decimal USDC units.
    function convertToAssets(uint256 shares) external pure returns (uint256 assets) {
        return shares / USDE_SCALE;
    }

    /// @notice Dollar parity, scaled from USDC to USDe. 1e6 USDC = 1e18 USDe before fees.
    /// @param assets Amount in 6-decimal USDC units. 1e6 = 1 USDC.
    /// @return shares Amount in 18-decimal USDe units.
    function convertToShares(uint256 assets) external pure returns (uint256 shares) {
        return assets * USDE_SCALE;
    }

    /// @notice Queue USDe for settlement through Ethena.
    /// @param shares Maximum amount to use in 18-decimal USDe units. 1e18 = 1 USDe.
    /// @return sharesRequested Amount queued in 18-decimal USDe units.
    /// @return assetsExpected Gross pending amount in 6-decimal USDC units.
    function requestRedeem(uint256 shares) external onlyARM returns (uint256 sharesRequested, uint256 assetsExpected) {
        require(shares > 0, "Adapter: zero shares");

        if (shares > MAX_USDE_PER_REQUEST) shares = MAX_USDE_PER_REQUEST;
        uint256 amount = _roundRFQAmount(shares);
        usde.safeTransferFrom(arm, address(this), amount);

        return _queue(amount);
    }

    /// @notice Claim settled USDC or unwind an unexecuted USDe request.
    /// @param shares Total USDe amount in 18-decimal units, or an encoded unwind command.
    /// @return sharesClaimed USDe amount cleared in 18-decimal units. 1e18 = 1 USDe.
    /// @return assetsExpected Gross pending amount cleared in 6-decimal USDC units.
    /// @return assetsReceived USDC sent to the ARM in 6-decimal units. An unwind returns zero USDC.
    function redeem(uint256 shares)
        external
        onlyARM
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        if ((shares & UNWIND_CLAIM_FLAG) != 0) return _unwindHead(shares);

        return _claimUSDC(shares);
    }

    /// @notice Encode an unwind command for the shares argument of ARM.claimBaseAssetRedeem.
    /// @param expectedRequestId FIFO head observed by the operator.
    /// @param expectedOrderHash Current authorization hash, or zero if no order is authorized.
    /// @return command Value to pass as shares to the ARM claim.
    function encodeUnwindClaim(uint256 expectedRequestId, bytes32 expectedOrderHash)
        public
        view
        returns (uint256 command)
    {
        return UNWIND_CLAIM_FLAG | uint256(keccak256(abi.encode(address(this), expectedRequestId, expectedOrderHash)));
    }

    /// @dev Unwind the current FIFO head, return its USDe to the ARM, and advance the queue.
    /// @param command Value from encodeUnwindClaim binding the expected FIFO head and order hash.
    /// @return sharesClaimed Base amount removed from the queue in 18-decimal units.
    /// @return assetsExpected Gross pending amount cleared by the ARM in 6-decimal USDC units.
    /// @return assetsReceived USDC received, always zero because the unwind returns USDe.
    function _unwindHead(uint256 command)
        private
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        uint256 id = nextPendingIndex;
        require(id < totalRequests, "Adapter: no FIFO head");

        Request storage request = requests[id];
        require(command == encodeUnwindClaim(id, request.orderHash), "Adapter: head or order changed");

        (,,,,,,,, address registeredAdapter) = IARMBaseAssets(arm).baseAssetConfigs(address(usde));
        require(registeredAdapter == address(this), "Adapter: USDe not registered");

        if (request.orderHash != bytes32(0)) _revokeOrder(id, request);

        sharesClaimed = request.shares;
        assetsExpected = request.assetsExpected;
        uint256 amountReturned = request.usdeAmount;
        delete requests[id];
        nextPendingIndex = id + 1;
        usde.safeTransfer(arm, amountReturned);

        emit RedeemUnwound(id, amountReturned, assetsExpected);

        return (sharesClaimed, assetsExpected, 0);
    }
}
