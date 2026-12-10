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

    /// @notice Ethena's staked USDe vault used for immediate withdrawals and native cooldowns. 1e18 = 1 sUSDe.
    IStakedUSDe public immutable susde;
    // Preserve the storage slot formerly used for cooldown remainders.
    uint256 private _deprecatedUnstakeRemainders;
    address private unstakerImplementation;

    /// @param _arm USDC ARM proxy that owns the base asset and calls the adapter.
    /// @param _usde USDe token address.
    /// @param _usdc USDC settlement token address.
    /// @param _minting Ethena mint and redeem contract address.
    /// @param _susde Registered sUSDe vault token to redeem for USDe.
    constructor(address _arm, address _usde, address _usdc, address _minting, address _susde)
        AbstractEthenaUSDCAssetAdapter(_arm, _usde, _usdc, _minting, _susde)
    {
        susde = IStakedUSDe(_susde);
        require(susde.asset() == _usde, "Adapter: invalid sUSDe");
    }

    /// @dev Deploy the implementation used by each cooldown clone. The adapter proxy owns the unstaker.
    function _initializeAdapter() internal override {
        unstakerImplementation = address(new EthenaUnstaker(address(this), susde));
    }

    /// @notice sUSDe exchange rate at dollar parity in USDC units. 1e6 = 1 USDC before fees.
    /// @param shares Amount in 18-decimal sUSDe shares. 1e18 = 1 sUSDe.
    function convertToAssets(uint256 shares) external view returns (uint256) {
        return susde.convertToAssets(shares) / USDE_SCALE;
    }

    /// @notice Converts USDC units to sUSDe shares using the current sUSDe exchange rate.
    /// @param assets Amount in 6-decimal USDC units. 1e6 = 1 USDC.
    function convertToShares(uint256 assets) external view returns (uint256) {
        return susde.convertToShares(assets * USDE_SCALE);
    }

    /// @notice Queue sUSDe for settlement, starting a native cooldown when required.
    /// @param shares Maximum amount to burn in 18-decimal sUSDe shares. 1e18 = 1 sUSDe.
    function requestRedeem(uint256 shares) external onlyARM returns (uint256, uint256) {
        require(shares > 0, "Adapter: zero shares");

        uint256 maxShares = susde.convertToShares(MAX_USDE_PER_REQUEST);
        if (shares > maxShares) shares = maxShares;
        uint256 rounded = _roundRFQAmount(susde.previewRedeem(shares));
        require(rounded >= USDE_SCALE, "Adapter: amount too small");

        if (susde.cooldownDuration() == 0) {
            uint256 sharesBurned = susde.withdraw(rounded, address(this), arm);
            require(sharesBurned <= shares, "Adapter: too many shares burned");

            return _queue(sharesBurned, rounded, address(0));
        }

        uint256 sharesToBurn = susde.previewWithdraw(rounded);
        require(sharesToBurn <= shares, "Adapter: too many shares required");

        // Each request has an isolated cooldown: later requests cannot reset earlier withdrawal times.
        EthenaUnstaker unstaker = EthenaUnstaker(Clones.clone(unstakerImplementation));
        IERC20(address(susde)).safeTransferFrom(arm, address(unstaker), sharesToBurn);
        uint256 cooledShares = unstaker.requestUnstakeAssets(rounded);
        require(cooledShares == sharesToBurn, "Adapter: cooldown shares mismatch");

        return _queue(cooledShares, rounded, address(unstaker));
    }

    /// @notice Release a native cooldown to this adapter after maturity or when Ethena disables cooldowns.
    /// @param requestId Queued sUSDe redemption whose native cooldown is ready to claim.
    function claimUnstake(uint256 requestId) external onlyOperatorOrOwner {
        _claimUnstake(requests[requestId]);
    }

    /// @dev Claim any pending native cooldown before returning the request's USDe to the ARM.
    /// @param request Pending sUSDe redemption at the head of the queue.
    function _prepareUnwind(uint256, Request storage request) internal override {
        if (request.unstaker != address(0)) _claimUnstake(request);
    }

    /// @dev Claim matured USDe from the clone and require the amount received to match the queued amount.
    ///      Ethena also lets the clone claim immediately when cooldowns are disabled.
    /// @param request Stored redemption with an active native cooldown.
    function _claimUnstake(Request storage request) internal {
        address unstaker = request.unstaker;
        require(unstaker != address(0), "Adapter: no cooldown");

        request.unstaker = address(0);
        uint256 beforeBalance = usde.balanceOf(address(this));
        EthenaUnstaker(unstaker).claimUnstake();
        require(usde.balanceOf(address(this)) - beforeBalance == request.usdeAmount, "Adapter: unstake mismatch");
    }
}
