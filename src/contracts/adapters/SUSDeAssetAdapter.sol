// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStakedUSDe} from "../Interfaces.sol";
import {EthenaUnstaker} from "../EthenaUnstaker.sol";
import {AbstractEthenaUSDCAssetAdapter} from "./AbstractEthenaUSDCAssetAdapter.sol";

/// @notice Redeems sUSDe into USDe, then settles USDC through Ethena's mint/redeem service.
/// @dev Supports both zero cooldown ERC4626 redemption and parallel native cooldown requests.
contract SUSDeAssetAdapter is AbstractEthenaUSDCAssetAdapter {
    using SafeERC20 for IERC20;

    IStakedUSDe public immutable susde;
    mapping(uint256 requestId => uint256 usdeAmount) private unstakeRemainders;
    address private unstakerImplementation;

    constructor(address _arm, address _usde, address _usdc, address _minting, address _susde)
        AbstractEthenaUSDCAssetAdapter(_arm, _usde, _usdc, _minting)
    {
        susde = IStakedUSDe(_susde);
        require(susde.asset() == _usde, "Adapter: invalid sUSDe");
    }

    function _initializeAdapter() internal override {
        // Initialization runs in the adapter proxy, which owns the unstaker's cooldown and claim flow.
        unstakerImplementation = address(new EthenaUnstaker(address(this), susde));
    }

    /// @notice sUSDe exchange rate at dollar parity in USDC units. 1e6 = 1 USDC before fees.
    function convertToAssets(uint256 shares) external view returns (uint256) {
        return susde.convertToAssets(shares) / USDE_SCALE;
    }

    /// @notice Converts USDC units to sUSDe shares using the current sUSDe exchange rate.
    function convertToShares(uint256 assets) external view returns (uint256) {
        return susde.convertToShares(assets * USDE_SCALE);
    }

    function requestRedeem(uint256 shares) external onlyARM returns (uint256, uint256) {
        require(shares > 0, "Adapter: zero shares");
        uint256 maxShares = susde.convertToShares(MAX_USDE_PER_REQUEST);
        if (shares > maxShares) shares = maxShares;
        if (susde.cooldownDuration() == 0) {
            uint256 rounded = _roundRFQAmount(susde.previewRedeem(shares));
            require(rounded >= USDE_SCALE, "Adapter: amount too small");
            uint256 sharesBurned = susde.withdraw(rounded, address(this), arm);
            require(sharesBurned <= shares, "Adapter: too many shares burned");
            return _queue(sharesBurned, rounded, address(0));
        }

        // Each request has an isolated cooldown: later requests cannot reset earlier withdrawal times.
        EthenaUnstaker unstaker = EthenaUnstaker(Clones.clone(unstakerImplementation));
        IERC20(address(susde)).safeTransferFrom(arm, address(unstaker), shares);
        uint256 amount = unstaker.requestUnstake(shares);
        uint256 roundedAmount = _roundRFQAmount(amount);
        if (amount > roundedAmount) unstakeRemainders[totalRequests] = amount - roundedAmount;
        return _queue(shares, roundedAmount, address(unstaker));
    }

    /// @notice Release a native cooldown to this adapter after maturity or when Ethena disables cooldowns.
    function claimUnstake(uint256 requestId) external onlyOperatorOrOwner {
        _claimUnstake(requestId, requests[requestId]);
    }

    function _prepareUnwind(uint256 requestId, Request storage request) internal override {
        if (request.unstaker != address(0)) _claimUnstake(requestId, request);
    }

    function _claimUnstake(uint256 requestId, Request storage request) internal {
        address unstaker = request.unstaker;
        require(unstaker != address(0), "Adapter: no cooldown");
        request.unstaker = address(0);
        uint256 beforeBalance = usde.balanceOf(address(this));
        EthenaUnstaker(unstaker).claimUnstake();
        uint256 remainder = unstakeRemainders[requestId];
        require(
            usde.balanceOf(address(this)) - beforeBalance == request.usdeAmount + remainder, "Adapter: unstake mismatch"
        );
        if (remainder > 0) {
            delete unstakeRemainders[requestId];
            usde.safeTransfer(arm, remainder);
        }
    }
}
