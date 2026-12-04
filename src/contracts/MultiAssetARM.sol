// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {AbstractARM} from "./AbstractARM.sol";
import {IAssetAdapterWithUnwind} from "./Interfaces.sol";

/**
 * @title Multi-Asset Automated Redemption Manager (ARM)
 * @notice A generic ARM that manages a single liquidity asset and multiple base assets. The liquidity asset
 * can have 6 or 18 decimals (e.g. USDC or WETH); base assets can independently have 6 or 18 decimals and be
 * either pegged 1:1 to the liquidity asset or redeemed through an external adapter. The decimal scaling and
 * validation are handled entirely by {AbstractARM}, so no asset-specific logic lives here.
 * @dev Supports multiple Liquidity Providers (LPs) with single buy and sell prices per base asset.
 * It also integrates a CapManager contract that caps the amount of assets a liquidity provider can deposit
 * and caps the ARM's total assets. A fee is accrued on discounted base-asset buy swaps.
 * @author Origin Protocol Inc
 */
contract MultiAssetARM is AbstractARM {
    /// @param _liquidityAsset The address of the liquidity (quote) asset, e.g. USDC (6 decimals) or WETH
    /// (18 decimals). Must have 6 or 18 decimals.
    /// @param _claimDelay The delay in seconds before a user can claim a redeem from the request
    /// @param _minSharesToRedeem The minimum amount of shares to redeem from the active lending market
    /// @param _allocateThreshold The minimum amount of liquidity assets in excess of the ARM buffer before
    /// the ARM can allocate to a active lending market.
    constructor(address _liquidityAsset, uint256 _claimDelay, uint256 _minSharesToRedeem, int256 _allocateThreshold)
        AbstractARM(_liquidityAsset, _claimDelay, _minSharesToRedeem, _allocateThreshold)
    {
        _disableInitializers();
    }

    /// @notice Initialize the storage variables stored in the proxy contract.
    /// The deployer that calls initialize has to approve the ARM's proxy contract to transfer MIN_LIQUIDITY of
    /// the liquidity asset (1e12 for an 18-decimal asset, 1 for a 6-decimal asset).
    /// @param _name The name of the liquidity provider (LP) token.
    /// @param _symbol The symbol of the liquidity provider (LP) token.
    /// @param _operator The address of the account that can request and claim base-asset redemptions.
    /// @param _fee The fee accrued on discounted base-asset buy swaps measured in basis points (1/100th of a percent).
    /// 10,000 = 100% fee
    /// 500 = 5% fee
    /// @param _feeCollector The account that can collect the accrued swap fee
    /// @param _capManager The address of the CapManager contract
    function initialize(
        string calldata _name,
        string calldata _symbol,
        address _operator,
        uint256 _fee,
        address _feeCollector,
        address _capManager
    ) external initializer {
        _initARM(_operator, _name, _symbol, _fee, _feeCollector, _capManager);
    }

    /// @notice Unwind an unexecuted head request through a base asset's adapter.
    /// @dev Values the returned tokens as ARM inventory and removes the original pending valuation atomically.
    /// @param baseAsset Base asset whose adapter holds the queued request.
    /// @param expectedRequestId FIFO head observed by the caller.
    /// @param expectedOrderHash Current authorization hash, or zero if no order is authorized.
    function unwindBaseAssetRedeem(address baseAsset, uint256 expectedRequestId, bytes32 expectedOrderHash)
        external
        onlyOperatorOrOwner
        nonReentrant
    {
        BaseAssetConfig storage config = baseAssetConfigs[baseAsset];
        (address returnedAsset, uint128 assetsExpected) =
            IAssetAdapterWithUnwind(config.adapter).unwindRedeem(expectedRequestId, expectedOrderHash);
        if (baseAssetConfigs[returnedAsset].adapter == address(0)) revert UnsupportedAsset();
        config.pendingRedeemAssets -= assetsExpected;
    }
}
