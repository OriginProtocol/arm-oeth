// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AbstractEthenaUSDCAssetAdapter} from "./AbstractEthenaUSDCAssetAdapter.sol";

/// @notice Redeems 18-decimal USDe into 6-decimal USDC through Ethena's mint/redeem service.
contract USDeAssetAdapter is AbstractEthenaUSDCAssetAdapter {
    using SafeERC20 for IERC20;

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
}
