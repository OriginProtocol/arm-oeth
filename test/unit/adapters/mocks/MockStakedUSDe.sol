// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Solmate
import {ERC20} from "@solmate/tokens/ERC20.sol";

// Interfaces
import {UserCooldown} from "contracts/Interfaces.sol";

/// @notice Minimal test double for Ethena's Staked USDe (sUSDe). Implements the subset used by
///         `EthenaAssetAdapter` and `EthenaUnstaker`: ERC4626-style conversions, `cooldownShares`,
///         `cooldownAssets`, `unstake`, and the `cooldowns` view. A configurable `rate`
///         (USDe per sUSDe, scaled to 1e18) exercises non 1:1 conversion paths. The mock must be
///         pre-funded with USDe so `unstake` can pay out cooled-down balances.
contract MockStakedUSDe is ERC20 {
    /// @notice USDe paid out when a cooldown is claimed.
    ERC20 public immutable usde;
    /// @notice Cooldown duration before `unstake` can release USDe.
    uint256 public constant COOLDOWN_DURATION = 7 days;
    uint24 public cooldownDuration = 7 days;
    /// @notice USDe per sUSDe scaled to 1e18. 1e18 = 1:1.
    uint256 public rate = 1e18;

    /// @notice Active cooldown per account, matching `IStakedUSDe.cooldowns`.
    mapping(address account => UserCooldown) public cooldowns;

    constructor(address _usde) ERC20("Staked USDe", "sUSDe", 18) {
        usde = ERC20(_usde);
    }

    function asset() external view returns (address) {
        return address(usde);
    }

    function setCooldownDuration(uint24 duration) external {
        cooldownDuration = duration;
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        require(cooldownDuration == 0, "MockSUSDe: cooldown on");
        if (owner != msg.sender && allowance[owner][msg.sender] != type(uint256).max) {
            allowance[owner][msg.sender] -= shares;
        }
        assets = convertToAssets(shares);
        _burn(owner, shares);
        usde.transfer(receiver, assets);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function previewWithdraw(uint256 assets) public view returns (uint256) {
        return (assets * 1e18 + rate - 1) / rate;
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        require(cooldownDuration == 0, "MockSUSDe: cooldown on");
        shares = previewWithdraw(assets);
        if (owner != msg.sender && allowance[owner][msg.sender] != type(uint256).max) {
            allowance[owner][msg.sender] -= shares;
        }
        _burn(owner, shares);
        usde.transfer(receiver, assets);
    }

    /// @notice Test helper to mint sUSDe shares.
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice Test helper to set the USDe-per-sUSDe exchange rate (1e18 = 1:1).
    function setRate(uint256 _rate) external {
        rate = _rate;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return shares * rate / 1e18;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return assets * 1e18 / rate;
    }

    /// @dev Burns the caller's sUSDe and records a cooldown for the equivalent USDe.
    function cooldownShares(uint256 shares) external returns (uint256 assets) {
        require(cooldownDuration > 0, "MockSUSDe: cooldown off");
        assets = convertToAssets(shares);
        _burn(msg.sender, shares);
        cooldowns[msg.sender].cooldownEnd = uint104(block.timestamp + cooldownDuration);
        cooldowns[msg.sender].underlyingAmount += uint152(assets);
    }

    /// @dev Burns the caller's sUSDe matching `assets` and records a cooldown for it.
    function cooldownAssets(uint256 assets) external returns (uint256 shares) {
        require(cooldownDuration > 0, "MockSUSDe: cooldown off");
        shares = previewWithdraw(assets);
        _burn(msg.sender, shares);
        cooldowns[msg.sender].cooldownEnd = uint104(block.timestamp + cooldownDuration);
        cooldowns[msg.sender].underlyingAmount += uint152(assets);
    }

    /// @dev Releases USDe to `receiver` after maturity or when cooldowns are disabled.
    function unstake(address receiver) external {
        UserCooldown memory cooldown = cooldowns[msg.sender];
        require(block.timestamp >= cooldown.cooldownEnd || cooldownDuration == 0, "MockSUSDe: invalid cooldown");
        delete cooldowns[msg.sender];
        usde.transfer(receiver, cooldown.underlyingAmount);
    }
}
