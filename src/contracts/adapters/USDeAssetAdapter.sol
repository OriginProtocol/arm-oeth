// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IARMBaseAssets} from "../Interfaces.sol";
import {AbstractEthenaUSDCAssetAdapter} from "./AbstractEthenaUSDCAssetAdapter.sol";

/// @notice Redeems 18-decimal USDe into 6-decimal USDC through Ethena's mint/redeem service.
contract USDeAssetAdapter is AbstractEthenaUSDCAssetAdapter {
    using SafeERC20 for IERC20;

    uint256 private constant UNWIND_CLAIM_FLAG = 1 << 255;

    event RedeemUnwound(uint256 indexed requestId, uint256 usdeAmount, uint256 assetsExpected);

    /// @param _arm USDC ARM proxy that owns the base asset and calls the adapter.
    /// @param _usde USDe token address.
    /// @param _usdc USDC settlement token address.
    /// @param _minting Ethena mint and redeem contract address.
    constructor(address _arm, address _usde, address _usdc, address _minting)
        AbstractEthenaUSDCAssetAdapter(_arm, _usde, _usdc, _minting, _usde)
    {}

    /// @notice Dollar parity, scaled from USDe to USDC. 1e18 USDe = 1e6 USDC before fees.
    /// @param shares Amount in 18-decimal USDe units. 1e18 = 1 USDe.
    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares / USDE_SCALE;
    }

    /// @notice Dollar parity, scaled from USDC to USDe. 1e6 USDC = 1e18 USDe before fees.
    /// @param assets Amount in 6-decimal USDC units. 1e6 = 1 USDC.
    function convertToShares(uint256 assets) external pure returns (uint256) {
        return assets * USDE_SCALE;
    }

    /// @notice Queue USDe for settlement through Ethena.
    /// @param shares Maximum amount to use in 18-decimal USDe units. 1e18 = 1 USDe.
    function requestRedeem(uint256 shares) external onlyARM returns (uint256, uint256) {
        require(shares > 0, "Adapter: zero shares");

        if (shares > MAX_USDE_PER_REQUEST) shares = MAX_USDE_PER_REQUEST;
        uint256 amount = _roundRFQAmount(shares);
        usde.safeTransferFrom(arm, address(this), amount);

        return _queue(amount, amount, address(0));
    }

    /// @notice Claim settled USDC or unwind an unexecuted USDe request.
    /// @param shares Total USDe amount in 18-decimal units, or an encoded unwind command.
    /// @return sharesClaimed USDe amount cleared in 18-decimal units. 1e18 = 1 USDe.
    /// @return assetsExpected Gross pending amount cleared in 6-decimal USDC units.
    /// @return assetsReceived USDC sent to the ARM in 6-decimal units. An unwind returns zero USDC.
    function redeem(uint256 shares)
        external
        override
        onlyARM
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        if ((shares & UNWIND_CLAIM_FLAG) != 0) return _unwindHead(shares);

        return _claimUSDC(shares);
    }

    /// @notice Encode an unwind command for the shares argument of ARM.claimBaseAssetRedeem.
    /// @param expectedRequestId FIFO head observed by the operator.
    /// @param expectedOrderHash Current authorization hash, or zero if no order is authorized.
    function encodeUnwindClaim(uint256 expectedRequestId, bytes32 expectedOrderHash) public view returns (uint256) {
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
