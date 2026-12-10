// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.36;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IARMBaseAssets, IAssetAdapter, IStakedUSDe} from "../Interfaces.sol";
import {EthenaUnstaker} from "../EthenaUnstaker.sol";
import {OwnableOperable} from "../OwnableOperable.sol";

/// @notice Queues sUSDe withdrawals and returns the underlying USDe to the USDC ARM.
contract SUSDeAssetAdapter is Initializable, IAssetAdapter, OwnableOperable {
    using SafeERC20 for IERC20;

    uint256 private constant USDE_SCALE = 1e12;

    /// @notice USDC ARM proxy that requests and claims redemptions.
    address public immutable arm;
    /// @notice Underlying token delivered to the ARM. 1e18 = 1 USDe.
    IERC20 public immutable usde;
    /// @notice sUSDe vault. 1e18 = 1 sUSDe share.
    IStakedUSDe public immutable susde;
    address private immutable usdc;

    struct Request {
        uint256 shares;
        uint256 assetsExpected;
        uint256 usdeAmount;
        address unstaker;
    }

    /// @notice Requests keyed by ID. Claimed entries are cleared.
    mapping(uint256 => Request) public requests;
    /// @notice Number of requests ever queued.
    uint256 public totalRequests;
    /// @notice First unclaimed request ID.
    uint256 public nextPendingIndex;
    address private unstakerImplementation;

    event RedeemRequested(uint256 indexed requestId, uint256 shares, uint256 assetsExpected);

    modifier onlyARM() {
        require(msg.sender == arm, "Adapter: only ARM");

        _;
    }

    /// @param _arm USDC ARM proxy.
    /// @param _usde Underlying USDe token.
    /// @param _usdc USDC denomination used for ARM accounting.
    /// @param _susde sUSDe vault token.
    constructor(address _arm, address _usde, address _usdc, address _susde) {
        require(_arm != address(0), "Adapter: invalid address");
        require(
            IERC20Metadata(_usde).decimals() == 18 && IERC20Metadata(_usdc).decimals() == 6, "Adapter: invalid decimals"
        );

        arm = _arm;
        usde = IERC20(_usde);
        usdc = _usdc;
        susde = IStakedUSDe(_susde);
        require(susde.asset() == _usde, "Adapter: invalid sUSDe");

        _setOwner(address(0));
        _disableInitializers();
    }

    /// @notice Initializes the adapter proxy and deploys a template for independent cooldowns.
    /// @param _operator Initial operator.
    function initialize(address _operator) external initializer {
        _initOwnableOperable(_operator);
        unstakerImplementation = address(new EthenaUnstaker(address(this), susde));
    }

    /// @notice Reports the accounting denomination required by the ARM.
    /// @return The USDC address.
    function asset() external view returns (address) {
        return usdc;
    }

    /// @notice Values sUSDe at the vault exchange rate and dollar parity.
    /// @param shares Amount in 18-decimal sUSDe shares.
    /// @return assets Value in 6-decimal USDC units.
    function convertToAssets(uint256 shares) external view returns (uint256 assets) {
        return susde.convertToAssets(shares) / USDE_SCALE;
    }

    /// @notice Converts USDC units to sUSDe shares at the vault exchange rate.
    /// @param assets Amount in 6-decimal USDC units.
    /// @return shares Amount in 18-decimal sUSDe shares.
    function convertToShares(uint256 assets) external view returns (uint256 shares) {
        return susde.convertToShares(assets * USDE_SCALE);
    }

    /// @notice Queues an immediate withdrawal or starts an isolated native cooldown.
    /// @param shares Maximum amount to burn in 18-decimal sUSDe shares.
    /// @return sharesRequested Amount burned in 18-decimal sUSDe shares.
    /// @return assetsExpected Gross pending value in 6-decimal USDC units.
    function requestRedeem(uint256 shares) external onlyARM returns (uint256 sharesRequested, uint256 assetsExpected) {
        require(shares > 0, "Adapter: zero shares");

        (,,,,,,,, address usdeAdapter) = IARMBaseAssets(arm).baseAssetConfigs(address(usde));
        require(usdeAdapter != address(0), "Adapter: USDe not registered");

        assetsExpected = susde.previewRedeem(shares) / USDE_SCALE;
        require(assetsExpected > 0, "Adapter: amount too small");

        uint256 amount = assetsExpected * USDE_SCALE;
        address unstaker;
        if (susde.cooldownDuration() == 0) {
            uint256 balance = usde.balanceOf(address(this));
            sharesRequested = susde.withdraw(amount, address(this), arm);
            require(usde.balanceOf(address(this)) - balance == amount, "Adapter: unstake mismatch");
        } else {
            sharesRequested = susde.previewWithdraw(amount);
            require(sharesRequested <= shares, "Adapter: too many shares required");

            unstaker = Clones.clone(unstakerImplementation);
            IERC20(address(susde)).safeTransferFrom(arm, unstaker, sharesRequested);
            require(
                EthenaUnstaker(unstaker).requestUnstakeAssets(amount) == sharesRequested,
                "Adapter: cooldown shares mismatch"
            );
        }
        require(sharesRequested <= shares, "Adapter: too many shares burned");

        uint256 id = totalRequests++;
        requests[id] = Request(sharesRequested, assetsExpected, amount, unstaker);

        emit RedeemRequested(id, sharesRequested, assetsExpected);
    }

    /// @notice Checks whether a queued request, including a zero-day withdrawal, has reached its claim time.
    /// @param id Request ID.
    /// @return ready Whether the request can be included in a FIFO claim.
    function isClaimable(uint256 id) external view returns (bool ready) {
        Request storage request = requests[id];
        if (request.shares == 0) return false;
        if (request.unstaker == address(0) || susde.cooldownDuration() == 0) return true;

        return block.timestamp >= susde.cooldowns(request.unstaker).cooldownEnd;
    }

    /// @notice Claims a whole FIFO prefix and sends its underlying USDe to the ARM.
    /// @param shares Total sUSDe shares covered by the claim.
    /// @return sharesClaimed The sUSDe shares cleared in 18-decimal units.
    /// @return assetsExpected The original pending value cleared in 6-decimal USDC units.
    /// @return assetsReceived Zero USDC, since this claim pays USDe.
    function redeem(uint256 shares)
        external
        onlyARM
        returns (uint256 sharesClaimed, uint256 assetsExpected, uint256 assetsReceived)
    {
        require(shares > 0, "Adapter: zero shares");

        uint256 cursor = nextPendingIndex;
        uint256 amount;
        while (cursor < totalRequests && sharesClaimed < shares) {
            Request memory request = requests[cursor];
            require(sharesClaimed + request.shares <= shares, "Adapter: invalid redeem amount");

            sharesClaimed += request.shares;
            assetsExpected += request.assetsExpected;
            amount += request.usdeAmount;
            delete requests[cursor++];

            if (request.unstaker != address(0)) {
                uint256 balance = usde.balanceOf(address(this));
                EthenaUnstaker(request.unstaker).claimUnstake();
                require(usde.balanceOf(address(this)) - balance == request.usdeAmount, "Adapter: unstake mismatch");
            }
        }
        require(sharesClaimed == shares, "Adapter: redeem exceeds claimable");

        nextPendingIndex = cursor;
        usde.safeTransfer(arm, amount);

        return (sharesClaimed, assetsExpected, 0);
    }
}
