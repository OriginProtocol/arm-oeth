// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Proxy} from "contracts/Proxy.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {IERC20, IAssetAdapter, IStakedUSDe, IEthenaMinting} from "contracts/Interfaces.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

interface IEthenaSmokeAdmin {
    function owner() external view returns (address);
    function grantRole(bytes32 role, address account) external;
    function isWhitelistedBenefactor(address benefactor) external view returns (bool);
    function addWhitelistedBenefactor(address benefactor) external;
    function setCooldownDuration(uint24 duration) external;
}

/// @notice Runs the deployment manager on a mainnet fork, then checks the USDC ARM's new Ethena assets.
/// @dev Uses the proxies resolved from deployment 045, so this suite works before their mainnet deployment.
///      Ethena whitelisting and relayer permissions are impersonated only for local settlement tests.
contract Fork_USDCEthenaARM_Smoke_Test is AbstractSmokeTest {
    MultiAssetARM internal arm;
    IERC20 internal usdc;
    IERC20 internal usde;
    IStakedUSDe internal susde;
    USDeAssetAdapter internal usdeAdapter;
    SUSDeAssetAdapter internal susdeAdapter;
    IEthenaMinting internal minting;

    function setUp() public override {
        super.setUp();
        arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        usdc = IERC20(Mainnet.USDC);
        usde = IERC20(Mainnet.USDE);
        susde = IStakedUSDe(Mainnet.SUSDE);
        usdeAdapter = USDeAssetAdapter(resolver.resolve("USDC_ARM_USDE_ADAPTER"));
        susdeAdapter = SUSDeAssetAdapter(resolver.resolve("USDC_ARM_SUSDE_ADAPTER"));
        minting = IEthenaMinting(Mainnet.ETHENA_MINTING);
    }

    function test_usde_deploymentConfig() external view {
        _checkConfig(usde, usdeAdapter, true);
        assertEq(usdeAdapter.arm(), address(arm), "adapter ARM");
        assertEq(address(usdeAdapter.usde()), Mainnet.USDE, "adapter USDe");
        assertEq(address(usdeAdapter.minting()), Mainnet.ETHENA_MINTING, "adapter minting contract");
        assertEq(usde.allowance(address(usdeAdapter), address(minting)), type(uint256).max, "Ethena USDe allowance");
    }

    function test_susde_deploymentConfig() external view {
        _checkConfig(IERC20(address(susde)), susdeAdapter, false);
        assertEq(susdeAdapter.arm(), address(arm), "adapter ARM");
        assertEq(address(susdeAdapter.usde()), Mainnet.USDE, "adapter USDe");
        assertEq(usde.allowance(address(susdeAdapter), address(minting)), 0, "sUSDe has no Ethena minting allowance");
        assertEq(address(susdeAdapter.susde()), Mainnet.SUSDE, "sUSDe immutable");
    }

    function _checkConfig(IERC20 base, IAssetAdapter adapter, bool expectedPegged) internal view {
        assertEq(adapter.asset(), Mainnet.USDC, "adapter liquidity asset");
        assertGt(Proxy(payable(address(adapter))).implementation().code.length, 0, "implementation has code");
        assertEq(base.allowance(address(arm), address(adapter)), type(uint256).max, "ARM base allowance");

        (,,,,,, bool pegged, uint8 decimals, address registered) = arm.baseAssetConfigs(address(base));
        assertEq(registered, address(adapter), "registered adapter");
        assertEq(pegged, expectedPegged, "pegged flag");
        assertEq(decimals, 18, "base decimals");
        assertEq(adapter.convertToAssets(100e18), _toUSDC(base, 100e18), "adapter valuation");

        address[] memory listed = arm.getBaseAssets();
        bool found;
        for (uint256 i; i < listed.length; ++i) {
            if (listed[i] == address(base)) found = true;
        }
        assertTrue(found, "registered base asset listed");
    }

    function test_swap_exact_usde_for_usdc() external {
        _swapBaseForUSDC(usde);
    }

    function test_swap_exact_susde_for_usdc() external {
        _swapBaseForUSDC(IERC20(address(susde)));
    }

    function test_swap_exact_usdc_for_usde() external {
        _swapUSDCForBase(usde);
    }

    function test_swap_exact_usdc_for_susde() external {
        _swapUSDCForBase(IERC20(address(susde)));
    }

    function _fundSwap(IERC20 base) internal {
        deal(address(usdc), address(arm), arm.reservedWithdrawLiquidity() + 1_000_000e6);
        deal(address(usdc), address(this), 1_000e6);
        deal(address(base), address(arm), 1_000e18);
        deal(address(base), address(this), 1_000e18);
        base.approve(address(arm), type(uint256).max);
        usdc.approve(address(arm), type(uint256).max);
    }

    function _enableSwaps(IERC20 base) internal returns (uint256 buyPrice, uint256 sellPrice) {
        (,,,, uint128 crossPrice,,,,) = arm.baseAssetConfigs(address(base));
        buyPrice = uint256(crossPrice) - 0.002e36;
        sellPrice = crossPrice;
        vm.prank(arm.owner());
        arm.setPrices(address(base), buyPrice, sellPrice, type(uint128).max, type(uint128).max);
    }

    function _swapBaseForUSDC(IERC20 base) internal {
        _fundSwap(base);
        (uint256 buyPrice,) = _enableSwaps(base);
        uint256 expected = _toUSDC(base, 100e18) * buyPrice / 1e36;
        uint256 beforeBase = base.balanceOf(address(this));
        uint256 beforeUSDC = usdc.balanceOf(address(this));
        arm.swapExactTokensForTokens(base, usdc, 100e18, expected, address(this));
        assertEq(base.balanceOf(address(this)), beforeBase - 100e18, "base input");
        assertEq(usdc.balanceOf(address(this)), beforeUSDC + expected, "USDC output");
    }

    function _swapUSDCForBase(IERC20 base) internal {
        _fundSwap(base);
        (, uint256 sellPrice) = _enableSwaps(base);
        uint256 shares = address(base) == Mainnet.USDE ? 100e18 : susde.convertToShares(100e18);
        uint256 expected = shares * 1e36 / sellPrice;
        uint256 beforeBase = base.balanceOf(address(this));
        uint256 beforeUSDC = usdc.balanceOf(address(this));
        arm.swapExactTokensForTokens(usdc, base, 100e6, expected, address(this));
        assertEq(base.balanceOf(address(this)), beforeBase + expected, "base output");
        assertEq(usdc.balanceOf(address(this)), beforeUSDC - 100e6, "USDC input");
    }

    function test_usde_ethenaSettlementCycle() external {
        _settlementCycle(usde, usdeAdapter);
    }

    function test_susde_zeroDay_redeemsUSDeImmediately() external {
        vm.prank(IEthenaSmokeAdmin(Mainnet.SUSDE).owner());
        IEthenaSmokeAdmin(Mainnet.SUSDE).setCooldownDuration(0);
        uint256 id = susdeAdapter.totalRequests();
        deal(address(susde), address(arm), susde.balanceOf(address(arm)) + 1_000e18);
        uint256 pending = _pending(IERC20(address(susde)));
        uint256 mark = arm.totalAssets();
        uint256 beforeUSDe = usde.balanceOf(address(arm));
        vm.prank(arm.owner());
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(susde), 1_000e18);
        assertEq(shares, 1_000e18);
        assertEq(expected, 0);
        assertGt(usde.balanceOf(address(arm)) - beforeUSDe, 1_000e18);
        assertEq(_pending(IERC20(address(susde))), pending);
        assertEq(susdeAdapter.totalRequests(), id);
        assertApproxEqAbs(arm.totalAssets(), mark, 2);
    }

    function test_susde_oneDayCooldown_claimsUSDe() external {
        vm.prank(IEthenaSmokeAdmin(Mainnet.SUSDE).owner());
        IEthenaSmokeAdmin(Mainnet.SUSDE).setCooldownDuration(1 days);
        _susdeClaimCycle(1 days);
    }

    function _susdeClaimCycle(uint256 wait) internal {
        uint256 id = susdeAdapter.totalRequests();
        vm.skip(susdeAdapter.nextPendingIndex() != id, "An existing FIFO request precedes the smoke request");
        deal(address(susde), address(arm), susde.balanceOf(address(arm)) + 1_000e18);
        uint256 pending = _pending(IERC20(address(susde)));
        vm.prank(arm.owner());
        (uint256 shares, uint256 expected) = arm.requestBaseAssetRedeem(address(susde), 1_000e18);
        assertEq(_pending(IERC20(address(susde))), pending + expected);
        vm.warp(block.timestamp + wait);
        assertTrue(susdeAdapter.isClaimable(id));
        uint256 mark = arm.totalAssets();
        uint256 beforeUSDe = usde.balanceOf(address(arm));
        uint256 beforeUSDC = usdc.balanceOf(address(arm));
        vm.prank(arm.owner());
        (uint256 claimed, uint256 originalExpected, uint256 received) = arm.claimBaseAssetRedeem(address(susde), shares);
        assertEq(claimed, shares);
        assertEq(originalExpected, expected);
        assertEq(received, 0);
        assertEq((usde.balanceOf(address(arm)) - beforeUSDe) / 1e12, expected);
        assertEq(usdc.balanceOf(address(arm)), beforeUSDC);
        assertEq(_pending(IERC20(address(susde))), pending);
        assertEq(susdeAdapter.nextPendingIndex(), id + 1);
        assertApproxEqAbs(arm.totalAssets(), mark, 1);
    }

    function _settlementCycle(IERC20 base, USDeAssetAdapter adapter) internal {
        uint256 id = adapter.totalRequests();
        vm.skip(adapter.nextPendingIndex() != id, "An existing FIFO request precedes the smoke request");

        // Local privileges model the whitelisting and relayer execution required for production activation.
        IEthenaSmokeAdmin admin = IEthenaSmokeAdmin(address(minting));
        vm.startPrank(admin.owner());
        admin.grantRole(keccak256("REDEEMER_ROLE"), address(this));
        if (!admin.isWhitelistedBenefactor(address(adapter))) admin.addWhitelistedBenefactor(address(adapter));
        vm.stopPrank();
        deal(address(usdc), address(minting), 1_000_000e6);
        uint256 beforeAdapterUSDe = usde.balanceOf(address(adapter));
        uint256 beforeAdapterUSDC = usdc.balanceOf(address(adapter));
        (uint256 amount, uint256 expected) = _queueAndCheck(base, adapter, id);

        assertEq(usde.balanceOf(address(adapter)), beforeAdapterUSDe + amount, "USDe ready for settlement");
        uint128 nonce = type(uint64).max;
        while (adapter.reservedNonces(nonce)) --nonce;
        IEthenaMinting.Order memory order = IEthenaMinting.Order(
            "RFQ-smoke-only",
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            nonce,
            address(adapter),
            address(adapter),
            Mainnet.USDC,
            uint128(adapter.minimumRedeemUSDC(id)),
            uint128(amount)
        );
        vm.prank(adapter.owner());
        adapter.authorizeOrder(id, order);
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
        assertTrue(adapter.orderExecuted(id), "Ethena executed order");

        _claimAndCheck(base, adapter, id, expected, order);
        assertEq(usde.balanceOf(address(adapter)), beforeAdapterUSDe, "adapter USDe returned to its baseline");
        assertEq(usdc.balanceOf(address(adapter)), beforeAdapterUSDC, "adapter USDC returned to its baseline");
    }

    function _queueAndCheck(IERC20 base, USDeAssetAdapter adapter, uint256 id)
        internal
        returns (uint256 amount, uint256 expected)
    {
        uint256 beforeBase = base.balanceOf(address(arm));
        deal(address(base), address(arm), beforeBase + 1_000e18);
        uint256 beforePending = _pending(base);
        uint256 beforeAssets = arm.totalAssets();
        uint256 beforeEthenaAssets = _ethenaAssetValue();
        vm.prank(arm.owner());
        (uint256 requested, uint256 assetsExpected) = arm.requestBaseAssetRedeem(address(base), 1_000e18);
        {
            (uint256 queuedAmount,,,) = adapter.requests(id);
            assertEq(queuedAmount, requested, "queued shares");
            amount = queuedAmount;
        }
        expected = amount / 1e12;
        assertGt(requested, 0, "requested shares");
        assertLe(requested, 1_000e18, "requested share limit");
        assertEq(assetsExpected, expected, "expected USDC");
        assertEq(_pending(base), beforePending + expected, "pending assets after request");
        assertEq(base.balanceOf(address(arm)), beforeBase + 1_000e18 - requested, "requested base removed from ARM");
        assertEq(arm.totalAssets() + beforeEthenaAssets, beforeAssets + _ethenaAssetValue(), "request NAV delta");
    }

    function _claimAndCheck(
        IERC20 base,
        USDeAssetAdapter adapter,
        uint256 id,
        uint256 expected,
        IEthenaMinting.Order memory order
    ) internal {
        // Take a fresh baseline after any time warp, allowing existing lending markets to accrue interest.
        uint256 beforeAssets = arm.totalAssets();
        uint256 beforeEthenaAssets = _ethenaAssetValue();
        uint256 beforePending = _pending(base);
        uint256 beforeUSDC = usdc.balanceOf(address(arm));
        (uint256 queuedShares,,,) = adapter.requests(id);
        vm.prank(arm.owner());
        (uint256 claimed, uint256 originalExpected, uint256 received) =
            arm.claimBaseAssetRedeem(address(base), queuedShares);
        assertEq(claimed, queuedShares, "claimed shares");
        assertEq(originalExpected, expected, "frozen expected USDC");
        assertEq(received, order.collateral_amount, "quoted USDC received");
        assertEq(usdc.balanceOf(address(arm)), beforeUSDC + received, "USDC returned to ARM");
        assertEq(
            arm.totalAssets() + beforeEthenaAssets, beforeAssets + received + _ethenaAssetValue(), "claim NAV delta"
        );
        assertEq(_pending(base), beforePending - expected, "request removed from pending assets");
        assertEq(adapter.nextPendingIndex(), id + 1, "FIFO advanced");
        (uint256 remaining,,,) = adapter.requests(id);
        assertEq(remaining, 0, "request cleared");
        assertFalse(
            adapter.isValidSignature(minting.hashOrder(order), "") == IERC1271.isValidSignature.selector,
            "authorization cleared"
        );
    }

    function _toUSDC(IERC20 base, uint256 shares) internal view returns (uint256) {
        return address(base) == Mainnet.USDE ? shares / 1e12 : susde.convertToAssets(shares) / 1e12;
    }

    function _pending(IERC20 base) internal view returns (uint256 pending) {
        (,,,,, pending,,,) = arm.baseAssetConfigs(address(base));
    }

    function _ethenaAssetValue() internal view returns (uint256) {
        return _baseAssetValue(usde) + _baseAssetValue(IERC20(address(susde)));
    }

    function _baseAssetValue(IERC20 base) internal view returns (uint256) {
        (,,,, uint128 crossPrice, uint128 pending,,,) = arm.baseAssetConfigs(address(base));
        uint256 assets = _toUSDC(base, base.balanceOf(address(arm)));
        return assets * crossPrice / 1e36 + uint256(pending) * crossPrice / 1e36;
    }
}
