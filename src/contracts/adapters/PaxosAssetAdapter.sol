// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {AbstractOffchainIssuerAssetAdapter} from "./AbstractOffchainIssuerAssetAdapter.sol";

/**
 * @title Paxos asset adapter
 * @notice Adapter for redeeming Paxos-issued stablecoins through off-chain Paxos Actions with on-chain settlement.
 * @dev Keeps the Paxos-named functions used by the Talos automation as wrappers around the shared issuer logic.
 * Storage layout matches the previously deployed `PaxosAssetAdapter`, so its proxies can be upgraded in place. After the
 * upgrade they emit the generic issuer events (e.g. `RedeemSubmitted`) in place of the old `Paxos*` events.
 * @author Origin Protocol Inc
 */
contract PaxosAssetAdapter is AbstractOffchainIssuerAssetAdapter {
    /// @dev Paxos settles 1:1, so the settlement fee stays 0.
    error SettlementFeeNotSupported(); // 0xb51a3696

    /// @param _arm ARM contract authorized to use the adapter.
    /// @param _baseAsset Paxos-issued stablecoin to redeem.
    /// @param _liquidityAsset Liquidity stablecoin received after Paxos settlement.
    constructor(address _arm, address _baseAsset, address _liquidityAsset)
        AbstractOffchainIssuerAssetAdapter(_arm, _baseAsset, _liquidityAsset)
    {}

    /// @notice Initialize the adapter operator and Paxos recipient.
    /// @param _operator Account that can submit queued redemptions to Paxos.
    /// @param _recipient Paxos on-chain deposit address. Must be non-zero, otherwise reverts.
    function initialize(address _operator, address _recipient) external initializer {
        _initialize(_operator, _recipient);
    }

    /// @notice On-chain Paxos deposit address used by Actions to settle queued redemptions.
    function paxosRecipient() external view returns (address) {
        return recipient;
    }

    /// @notice Set the Paxos on-chain deposit address used for future submissions.
    /// @param _paxosRecipient Paxos deposit address for the adapter's base asset.
    function setPaxosRecipient(address _paxosRecipient) external onlyOwner {
        _setRecipient(_paxosRecipient);
    }

    /// @notice Submit queued base assets to Paxos for API-orchestrated redemption.
    /// @dev Paxos Actions should use `paxosRedemptionId` to correlate this transfer with off-chain orchestration.
    /// @param shares Base asset amount to send. For example, `100e6` is 100 USDG/PYUSD.
    /// @param paxosRedemptionId Off-chain Paxos orchestration or idempotency identifier.
    function submitPaxosRedeem(uint256 shares, bytes32 paxosRedemptionId)
        external
        onlyOperatorOrOwner
        nonZeroShares(shares)
    {
        _submitRedeem(shares, paxosRedemptionId);
    }

    /// @notice Paxos settles 1:1, so the settlement fee can't be set.
    function setSettlementFee(uint256) public view override onlyOwner {
        revert SettlementFeeNotSupported();
    }
}
