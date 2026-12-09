// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IARMBaseAssets, IAssetAdapter, IEthenaMinting} from "../Interfaces.sol";
import {OwnableOperable} from "../OwnableOperable.sol";

/// @notice Shared FIFO settlement of USDe into USDC through Ethena's whitelisted mint/redeem service.
/// @dev The operator approves an exact RFQ order on-chain. Ethena's REDEEMER_ROLE relayer executes it
///      using EIP1271, then the ARM claims USDC. Each adapter proxy must be whitelisted by Ethena.
abstract contract AbstractEthenaUSDCAssetAdapter is Initializable, IAssetAdapter, IERC1271, OwnableOperable {
    using SafeERC20 for IERC20;

    uint256 internal constant USDE_SCALE = 1e12;
    uint256 private constant PRICE_SCALE = 1e36;
    uint256 private constant UNWIND_CLAIM_FLAG = 1 << 255;
    /// @notice Maximum underlying per redemption request. 10_000_000e18 = 10 million USDe.
    uint256 public constant MAX_USDE_PER_REQUEST = 10_000_000e18;
    address public immutable arm;
    address private immutable baseAsset;
    IERC20 public immutable usde;
    IERC20 public immutable usdc;
    IEthenaMinting public immutable minting;

    struct Request {
        uint256 shares;
        uint256 assetsExpected;
        uint256 usdeAmount;
        address unstaker;
        bytes32 orderHash;
        uint128 nonce;
        uint128 usdcAmount;
    }

    mapping(uint256 => Request) public requests;
    uint256 public totalRequests;
    uint256 public nextPendingIndex;
    mapping(bytes32 => bool) public approvedOrders;
    mapping(uint128 => bool) public reservedNonces;
    // Reserve the three retired fee and gas slots to preserve derived adapter storage.
    uint256[3] private _deprecatedRedeemCosts;
    mapping(bytes32 => uint256) private orderRequestIdsPlusOne;

    /// @dev Consume slots from this gap when adding shared storage to preserve derived adapter layouts.
    uint256[41] private _gap;

    modifier onlyARM() {
        require(msg.sender == arm, "Adapter: only ARM");
        _;
    }

    constructor(address _arm, address _usde, address _usdc, address _minting, address _baseAsset) {
        require(_arm != address(0) && _minting != address(0), "Adapter: invalid address");
        arm = _arm;
        baseAsset = _baseAsset;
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
    event RedeemUnwound(uint256 indexed requestId, uint256 usdeAmount, uint256 assetsExpected);
    event OrderAuthorized(
        uint256 indexed requestId,
        bytes32 indexed orderHash,
        uint128 nonce,
        uint128 usdcAmount,
        uint120 expiry,
        string orderId
    );
    event OrderCancelled(uint256 indexed requestId, bytes32 indexed orderHash);

    /// @param _operator Operator that approves RFQs and claims sUSDe cooldowns.
    function initialize(address _operator) external initializer {
        _initOwnableOperable(_operator);
        usde.forceApprove(address(minting), type(uint256).max);
        _initializeAdapter();
    }

    function _initializeAdapter() internal virtual {}

    function asset() external view returns (address) {
        return address(usdc);
    }

    /// @notice Authorize one whole request's RFQ, with this adapter as both benefactor and beneficiary.
    /// @dev Submit the same order to Ethena's API with signature_type=EIP1271 and signature=0x.
    ///      The on-chain Signature struct uses signature_type=1 and empty signature_bytes.
    ///      Orders cannot share nonces, including Ethena's uint64 nonce aliases.
    ///      Net USDC proceeds must meet the ARM's live valuation of the pending USDe.
    function authorizeOrder(uint256 requestId, IEthenaMinting.Order calldata order) external onlyOperatorOrOwner {
        Request storage request = requests[requestId];
        require(request.shares > 0 && request.unstaker == address(0), "Adapter: request not ready");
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

    function _revokeOrder(uint256 requestId, Request storage request) internal {
        bytes32 orderHash = request.orderHash;
        minting.verifyNonce(address(this), request.nonce);
        delete approvedOrders[orderHash];
        delete orderRequestIdsPlusOne[orderHash];
        emit OrderCancelled(requestId, orderHash);
    }

    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        uint256 idPlusOne = orderRequestIdsPlusOne[hash];
        if (idPlusOne == 0) return bytes4(0xffffffff);
        Request storage request = requests[idPlusOne - 1];
        return request.usdcAmount >= _minimumRedeemUSDC(request.usdeAmount)
            ? IERC1271.isValidSignature.selector
            : bytes4(0xffffffff);
    }

    /// @notice True only when Ethena has consumed this non-zero nonce. Unexpected failures propagate.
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

    /// @notice Claim exact whole FIFO requests after Ethena has burned USDe and settled USDC.
    /// @dev A value from encodeUnwindClaim uses the same ARM claim accounting to unwind an unexecuted head.
    function redeem(uint256 shares)
        external
        onlyARM
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        require(shares > 0, "Adapter: zero shares");
        if ((shares & UNWIND_CLAIM_FLAG) != 0) return _unwindHead(shares);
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

    /// @notice Encode an unwind command for the shares argument of ARM.claimBaseAssetRedeem.
    /// @param expectedRequestId FIFO head observed by the operator.
    /// @param expectedOrderHash Current authorization hash, or zero if no order is authorized.
    function encodeUnwindClaim(uint256 expectedRequestId, bytes32 expectedOrderHash) public view returns (uint256) {
        return UNWIND_CLAIM_FLAG | uint256(keccak256(abi.encode(address(this), expectedRequestId, expectedOrderHash)));
    }

    function _unwindHead(uint256 command)
        internal
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        uint256 id = nextPendingIndex;
        require(id < totalRequests, "Adapter: no FIFO head");
        Request storage request = requests[id];
        require(command == encodeUnwindClaim(id, request.orderHash), "Adapter: head or order changed");
        _requireRegisteredUSDe();
        if (request.orderHash != bytes32(0)) _revokeOrder(id, request);
        _prepareUnwind(id, request);

        sharesClaimed = request.shares;
        assetsExpected = request.assetsExpected;
        uint256 amountReturned = request.usdeAmount;
        delete requests[id];
        nextPendingIndex = id + 1;
        usde.safeTransfer(arm, amountReturned);
        emit RedeemUnwound(id, amountReturned, assetsExpected);
        return (sharesClaimed, assetsExpected, 0);
    }

    function _requireRegisteredUSDe() internal view {
        address[] memory bases = IARMBaseAssets(arm).getBaseAssets();
        for (uint256 i; i < bases.length; ++i) {
            if (bases[i] == address(usde)) return;
        }
        revert("Adapter: USDe not registered");
    }

    function _prepareUnwind(uint256, Request storage request) internal virtual {
        require(request.unstaker == address(0), "Adapter: request not ready");
    }

    /// @notice Current minimum net payout in USDC units. At 0.999, 1 million USDe requires 999,000 USDC.
    function minimumRedeemUSDC(uint256 requestId) external view returns (uint256) {
        Request storage request = requests[requestId];
        require(request.shares > 0, "Adapter: no request");
        return _minimumRedeemUSDC(request.usdeAmount);
    }

    function _minimumRedeemUSDC(uint256 usdeAmount) internal view returns (uint256) {
        (,,,, uint128 crossPrice,,,, address adapter) = IARMBaseAssets(arm).baseAssetConfigs(baseAsset);
        require(adapter == address(this) && crossPrice > 0, "Adapter: base not registered");
        // The ARM marks aggregate gross pending USDC. Round up so removing one request cannot reduce NAV by dust.
        return Math.mulDiv(usdeAmount / USDE_SCALE, crossPrice, PRICE_SCALE, Math.Rounding.Ceil);
    }

    /// @dev Ethena truncates RFQ amounts to nine significant digits, e.g. 1,000.123459 to 1,000.12345 USDe.
    function _roundRFQAmount(uint256 amount) internal pure returns (uint256) {
        require(amount <= MAX_USDE_PER_REQUEST, "Adapter: USDe amount exceeds request cap");
        uint256 magnitude = Math.log10(amount);
        if (magnitude < 9) return amount;
        uint256 unit = 10 ** (magnitude - 8);
        return amount / unit * unit;
    }

    function _queue(uint256 shares, uint256 usdeAmount, address unstaker)
        internal
        returns (uint256 sharesRequested, uint256 assetsExpected)
    {
        require(usdeAmount >= USDE_SCALE, "Adapter: amount too small");
        assetsExpected = usdeAmount / USDE_SCALE;
        uint256 requestId = totalRequests++;
        requests[requestId] = Request(shares, assetsExpected, usdeAmount, unstaker, bytes32(0), 0, 0);
        emit RedeemRequested(requestId, shares, assetsExpected);
        return (shares, assetsExpected);
    }
}
