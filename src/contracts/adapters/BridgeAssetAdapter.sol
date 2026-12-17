// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {AbstractOffchainIssuerAssetAdapter} from "./AbstractOffchainIssuerAssetAdapter.sol";

/**
 * @title Bridge Building Inc. asset adapter
 * @notice Adapter for redeeming stablecoins issued by Bridge Building Inc., such as Open Standard's Open USD and
 * Phantom's **CASH**, into USDC through a Bridge liquidation address. The operator sends queued base assets to the
 * liquidation address, and Bridge pays USDC, less any settlement fee, back to this adapter on-chain.
 * @dev Bridge neither credits nor returns deposits below its route minimum (1 Open USD), so set `minSubmitShares`.
 * Point the liquidation address's `return_address` at this adapter, and requeue refunded deposits with
 * `requeueReturnedShares`.
 * @author Origin Protocol Inc
 */
contract BridgeAssetAdapter is AbstractOffchainIssuerAssetAdapter {
    /// @param _arm ARM contract authorized to use the adapter.
    /// @param _baseAsset Bridge-issued stablecoin to redeem, e.g. Open USD.
    /// @param _liquidityAsset Liquidity stablecoin Bridge settles, e.g. USDC.
    constructor(address _arm, address _baseAsset, address _liquidityAsset)
        AbstractOffchainIssuerAssetAdapter(_arm, _baseAsset, _liquidityAsset)
    {}

    /// @notice Initialize the adapter operator and Bridge recipient.
    /// @param _operator Account that can submit queued redemptions to Bridge.
    /// @param _recipient Bridge liquidation address. Must be non-zero, otherwise reverts.
    function initialize(address _operator, address _recipient) external initializer {
        _initialize(_operator, _recipient);
    }
}
