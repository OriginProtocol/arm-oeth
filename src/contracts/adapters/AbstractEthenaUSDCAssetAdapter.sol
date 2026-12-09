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
    uint256 internal constant MAX_EXPECTED_REDEEM_GAS_USDC = 10e6;
    uint256 private constant UNWIND_CLAIM_FLAG = 1 << 255;
    /// @notice Maximum underlying per redemption request. 10_000_000e18 = 10 million USDe.
    uint256 public constant MAX_USDE_PER_REQUEST = 10_000_000e18;
    address public immutable arm;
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
    /// @notice Maximum RFQ discount from USDe dollar parity. 10 = 0.1%, 100 = 1%.
    uint256 public maxRedeemFeeBps;
    /// @notice Expected proportional redemption fee. 10 = 0.1%, 100 = 1%.
    uint256 public expectedRedeemFeeBps;
    /// @notice Expected fixed gas deduction per request in USDC units. 1e6 = 1 USDC, 700_000 = 0.70 USDC.
    uint256 public expectedRedeemGasUSDC;

    /// @dev Consume slots from this gap when adding shared storage to preserve derived adapter layouts.
    uint256[42] private _gap;

    modifier onlyARM() {
        require(msg.sender == arm, "Adapter: only ARM");
        _;
    }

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
    event MaxRedeemFeeUpdated(uint256 feeBps);
    event ExpectedRedeemCostsUpdated(uint256 feeBps, uint256 gasUSDC);

    /// @param _operator Operator that approves RFQs and claims sUSDe cooldowns.
    /// @param _maxRedeemFeeBps Maximum RFQ discount, e.g. 10 = 0.1%, 100 = 1%.
    /// @param _expectedRedeemFeeBps Expected proportional fee, e.g. 5 = 0.05%.
    /// @param _expectedRedeemGasUSDC Expected fixed gas deduction, e.g. 1e6 = 1 USDC, capped at 10e6 = 10 USDC.
    function initialize(
        address _operator,
        uint256 _maxRedeemFeeBps,
        uint256 _expectedRedeemFeeBps,
        uint256 _expectedRedeemGasUSDC
    ) external initializer {
        _initOwnableOperable(_operator);
        _setMaxRedeemFee(_maxRedeemFeeBps);
        _setExpectedRedeemCosts(_expectedRedeemFeeBps, _expectedRedeemGasUSDC);
        usde.forceApprove(address(minting), type(uint256).max);
        _initializeAdapter();
    }

    function _initializeAdapter() internal virtual {}

    /// @param feeBps Maximum RFQ discount, e.g. 10 = 0.1%, 100 = 1%.
    function setMaxRedeemFee(uint256 feeBps) external onlyOwner {
        _setMaxRedeemFee(feeBps);
    }

    function _setMaxRedeemFee(uint256 feeBps) internal {
        require(feeBps <= 100, "Adapter: fee too high");
        require(feeBps >= expectedRedeemFeeBps, "Adapter: fee below expected");
        require(expectedRedeemGasUSDC == 0 || feeBps > expectedRedeemFeeBps, "Adapter: no fee headroom for gas");
        maxRedeemFeeBps = feeBps;
        emit MaxRedeemFeeUpdated(feeBps);
    }

    /// @notice Set estimates used only to value new requests; existing requests retain their original estimates.
    /// @param feeBps Expected proportional fee, e.g. 5 = 0.05%, bounded by maxRedeemFeeBps.
    /// @param gasUSDC Expected fixed deduction per request, e.g. 700_000 = 0.70 USDC, capped at 10e6 = 10 USDC.
    function setExpectedRedeemCosts(uint256 feeBps, uint256 gasUSDC) external onlyOperatorOrOwner {
        _setExpectedRedeemCosts(feeBps, gasUSDC);
    }

    function _setExpectedRedeemCosts(uint256 feeBps, uint256 gasUSDC) internal {
        require(feeBps <= maxRedeemFeeBps, "Adapter: expected fee too high");
        require(gasUSDC <= MAX_EXPECTED_REDEEM_GAS_USDC, "Adapter: expected gas too high");
        require(gasUSDC == 0 || feeBps < maxRedeemFeeBps, "Adapter: no fee headroom for gas");
        expectedRedeemFeeBps = feeBps;
        expectedRedeemGasUSDC = gasUSDC;
        emit ExpectedRedeemCostsUpdated(feeBps, gasUSDC);
    }

    function asset() external view returns (address) {
        return address(usdc);
    }

    /// @notice Authorize one whole request's RFQ, with this adapter as both benefactor and beneficiary.
    /// @dev Submit the same order to Ethena's API with signature_type=EIP1271 and signature=0x.
    ///      The on-chain Signature struct uses signature_type=1 and empty signature_bytes.
    ///      Orders cannot share nonces, including Ethena's uint64 nonce aliases. Differences from the
    ///      request's estimated net proceeds are realized on ARM claim.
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
        uint256 minimum = _netUSDC(request.usdeAmount, maxRedeemFeeBps);
        require(order.collateral_amount > 0 && order.collateral_amount >= minimum, "Adapter: excessive fee");

        bytes32 orderHash = minting.hashOrder(order);
        request.orderHash = orderHash;
        request.nonce = order.nonce;
        request.usdcAmount = order.collateral_amount;
        reservedNonces[order.nonce] = true;
        approvedOrders[orderHash] = true;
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
        emit OrderCancelled(requestId, orderHash);
    }

    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        return approvedOrders[hash] ? IERC1271.isValidSignature.selector : bytes4(0xffffffff);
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

    function _netUSDC(uint256 usdeAmount, uint256 feeBps) internal pure returns (uint256) {
        return usdeAmount * (10_000 - feeBps) / (10_000 * USDE_SCALE);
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
        uint256 afterFee = _netUSDC(usdeAmount, expectedRedeemFeeBps);
        require(afterFee > expectedRedeemGasUSDC, "Adapter: costs exceed assets");
        assetsExpected = afterFee - expectedRedeemGasUSDC;
        require(assetsExpected >= _netUSDC(usdeAmount, maxRedeemFeeBps), "Adapter: expected costs exceed fee cap");
        uint256 requestId = totalRequests++;
        requests[requestId] = Request(shares, assetsExpected, usdeAmount, unstaker, bytes32(0), 0, 0);
        emit RedeemRequested(requestId, shares, assetsExpected);
        return (shares, assetsExpected);
    }
}
