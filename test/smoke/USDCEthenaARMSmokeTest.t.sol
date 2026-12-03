// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";
import {AbstractARM} from "contracts/AbstractARM.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Proxy} from "contracts/Proxy.sol";
import {AbstractEthenaUSDCAssetAdapter} from "contracts/adapters/AbstractEthenaUSDCAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {IERC20, IStakedUSDe, IEthenaMinting} from "contracts/Interfaces.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

interface IEthenaSmokeAdmin {
    function owner() external view returns (address);
    function grantRole(bytes32 role, address account) external;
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
    AbstractEthenaUSDCAssetAdapter internal usdeAdapter;
    SUSDeAssetAdapter internal susdeAdapter;
    IEthenaMinting internal minting;

    function setUp() public override {
        super.setUp();
        arm = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        usdc = IERC20(Mainnet.USDC);
        usde = IERC20(Mainnet.USDE);
        susde = IStakedUSDe(Mainnet.SUSDE);
        usdeAdapter = AbstractEthenaUSDCAssetAdapter(resolver.resolve("USDC_ARM_USDE_ADAPTER"));
        susdeAdapter = SUSDeAssetAdapter(resolver.resolve("USDC_ARM_SUSDE_ADAPTER"));
        minting = IEthenaMinting(Mainnet.ETHENA_MINTING);
    }

    function test_usde_deploymentConfig() external view {
        _checkConfig(usde, usdeAdapter, true, "USDC_ARM_USDE_ADAPTER_IMPL");
    }

    function test_susde_deploymentConfig() external view {
        _checkConfig(IERC20(address(susde)), susdeAdapter, false, "USDC_ARM_SUSDE_ADAPTER_IMPL");
        assertEq(address(susdeAdapter.susde()), Mainnet.SUSDE, "sUSDe immutable");
    }

    function _checkConfig(
        IERC20 base,
        AbstractEthenaUSDCAssetAdapter adapter,
        bool expectedPegged,
        string memory implementationName
    ) internal view {
        assertEq(adapter.arm(), address(arm), "adapter ARM");
        assertEq(adapter.asset(), Mainnet.USDC, "adapter liquidity asset");
        assertEq(address(adapter.usde()), Mainnet.USDE, "adapter USDe");
        assertEq(address(adapter.minting()), Mainnet.ETHENA_MINTING, "adapter minting contract");
        assertEq(adapter.owner(), arm.owner(), "adapter owner");
        assertEq(adapter.operator(), Mainnet.ARM_TALOS_RELAYER, "adapter operator");
        assertEq(adapter.maxRedeemFeeBps(), 10, "initial maximum RFQ discount");
        assertEq(adapter.expectedRedeemFeeBps(), 0, "initial expected proportional fee");
        assertEq(adapter.expectedRedeemGasUSDC(), 1e6, "initial expected gas USDC");
        assertEq(
            Proxy(payable(address(adapter))).implementation(), resolver.resolve(implementationName), "implementation"
        );
        assertEq(base.allowance(address(arm), address(adapter)), type(uint256).max, "ARM base allowance");
        assertEq(usde.allowance(address(adapter), address(minting)), type(uint256).max, "Ethena USDe allowance");

        (
            uint128 buyPrice,
            uint128 sellPrice,
            uint128 buyRemaining,
            uint128 sellRemaining,
            uint128 crossPrice,
            uint128 pending,
            bool pegged,
            uint8 decimals,
            address registered
        ) = arm.baseAssetConfigs(address(base));
        assertEq(registered, address(adapter), "registered adapter");
        assertEq(buyPrice, 0.998e36, "initial buy price");
        assertEq(sellPrice, 1e36, "initial sell price");
        assertEq(crossPrice, 1e36, "initial cross price");
        assertEq(buyRemaining, 0, "initial buy limit");
        assertEq(sellRemaining, 0, "initial sell limit");
        assertEq(pending, 0, "initial pending redemptions");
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

    function test_usde_swapsInitiallyDisabled() external {
        _swapsInitiallyDisabled(usde);
    }

    function test_susde_swapsInitiallyDisabled() external {
        _swapsInitiallyDisabled(IERC20(address(susde)));
    }

    function _swapsInitiallyDisabled(IERC20 base) internal {
        _fundSwap(base);
        vm.expectRevert(AbstractARM.InsufficientLiquidity.selector);
        arm.swapExactTokensForTokens(base, usdc, 100e18, 0, address(this));
        vm.expectRevert(AbstractARM.InsufficientLiquidity.selector);
        arm.swapExactTokensForTokens(usdc, base, 100e6, 0, address(this));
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

    function _enableSwaps(IERC20 base) internal {
        vm.prank(Mainnet.ARM_TALOS_RELAYER);
        arm.setPrices(address(base), 0.998e36, 1e36, type(uint128).max, type(uint128).max);
    }

    function _swapBaseForUSDC(IERC20 base) internal {
        _fundSwap(base);
        _enableSwaps(base);
        uint256 expected = _toUSDC(base, 100e18) * 0.998e36 / 1e36;
        uint256 beforeBase = base.balanceOf(address(this));
        uint256 beforeUSDC = usdc.balanceOf(address(this));
        arm.swapExactTokensForTokens(base, usdc, 100e18, expected, address(this));
        assertEq(base.balanceOf(address(this)), beforeBase - 100e18, "base input");
        assertEq(usdc.balanceOf(address(this)), beforeUSDC + expected, "USDC output");
    }

    function _swapUSDCForBase(IERC20 base) internal {
        _fundSwap(base);
        _enableSwaps(base);
        uint256 expected = address(base) == Mainnet.USDE ? 100e18 : susde.convertToShares(100e18);
        uint256 beforeBase = base.balanceOf(address(this));
        uint256 beforeUSDC = usdc.balanceOf(address(this));
        arm.swapExactTokensForTokens(usdc, base, 100e6, expected, address(this));
        assertEq(base.balanceOf(address(this)), beforeBase + expected, "base output");
        assertEq(usdc.balanceOf(address(this)), beforeUSDC - 100e6, "USDC input");
    }

    function test_usde_ethenaSettlementCycle() external {
        _settlementCycle(usde, usdeAdapter, false);
    }

    function test_susde_zeroDay_ethenaSettlementCycle() external {
        vm.prank(IEthenaSmokeAdmin(Mainnet.SUSDE).owner());
        IEthenaSmokeAdmin(Mainnet.SUSDE).setCooldownDuration(0);
        _settlementCycle(IERC20(address(susde)), susdeAdapter, false);
    }

    function test_susde_oneDayCooldown_ethenaSettlementCycle() external {
        vm.prank(IEthenaSmokeAdmin(Mainnet.SUSDE).owner());
        IEthenaSmokeAdmin(Mainnet.SUSDE).setCooldownDuration(1 days);
        _settlementCycle(IERC20(address(susde)), susdeAdapter, true);
    }

    function _settlementCycle(IERC20 base, AbstractEthenaUSDCAssetAdapter adapter, bool nativeCooldown) internal {
        // Local privileges model the whitelisting and relayer execution required for production activation.
        vm.startPrank(IEthenaSmokeAdmin(address(minting)).owner());
        IEthenaSmokeAdmin(address(minting)).grantRole(keccak256("REDEEMER_ROLE"), address(this));
        IEthenaSmokeAdmin(address(minting)).addWhitelistedBenefactor(address(adapter));
        vm.stopPrank();
        deal(address(usdc), address(minting), 1_000_000e6);
        deal(address(base), address(arm), 1_000e18);

        uint256 id = adapter.totalRequests();
        uint256 removedAssets = _toUSDC(base, 1_000e18);
        uint256 beforeAssets = arm.totalAssets();
        vm.prank(Mainnet.ARM_TALOS_RELAYER);
        (uint256 requested, uint256 assetsExpected) = arm.requestBaseAssetRedeem(address(base), 1_000e18);
        (,, uint256 amount,,,,) = adapter.requests(id);
        uint256 expected =
            amount * (10_000 - adapter.expectedRedeemFeeBps()) / (10_000 * 1e12) - adapter.expectedRedeemGasUSDC();
        if (!nativeCooldown) removedAssets = amount / 1e12;
        assertEq(requested, 1_000e18, "requested shares");
        assertEq(assetsExpected, expected, "expected USDC");
        assertApproxEqAbs(
            arm.totalAssets(), beforeAssets - (removedAssets - expected), 1, "request recognizes estimated costs"
        );
        assertEq(_pending(base), expected, "pending assets after request");
        assertEq(base.balanceOf(address(arm)), 0, "base removed from ARM");

        if (nativeCooldown) {
            vm.warp(block.timestamp + 1 days);
            vm.prank(Mainnet.ARM_TALOS_RELAYER);
            SUSDeAssetAdapter(address(adapter)).claimUnstake(id);
        }

        assertEq(usde.balanceOf(address(adapter)), amount, "USDe ready for settlement");
        IEthenaMinting.Order memory order = IEthenaMinting.Order(
            "RFQ-smoke-only",
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            uint128(id + 1),
            address(adapter),
            address(adapter),
            Mainnet.USDC,
            uint128(amount * 9_995 / (10_000 * 1e12)), // 5 bps discount = 0.05%.
            uint128(amount)
        );
        vm.prank(Mainnet.ARM_TALOS_RELAYER);
        adapter.authorizeOrder(id, order);
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
        assertTrue(adapter.orderExecuted(id), "Ethena executed order");

        _claimAndCheck(base, adapter, id, expected, order);
    }

    function _claimAndCheck(
        IERC20 base,
        AbstractEthenaUSDCAssetAdapter adapter,
        uint256 id,
        uint256 expected,
        IEthenaMinting.Order memory order
    ) internal {
        // Take a fresh baseline after any time warp, allowing existing lending markets to accrue interest.
        uint256 beforeAssets = arm.totalAssets();
        uint256 beforeUSDC = usdc.balanceOf(address(arm));
        vm.prank(Mainnet.ARM_TALOS_RELAYER);
        (uint256 claimed, uint256 originalExpected, uint256 received) =
            arm.claimBaseAssetRedeem(address(base), 1_000e18);
        assertEq(claimed, 1_000e18, "claimed shares");
        assertEq(originalExpected, expected, "frozen expected USDC");
        assertEq(received, order.collateral_amount, "quoted USDC received");
        assertEq(usdc.balanceOf(address(arm)), beforeUSDC + received, "USDC returned to ARM");
        assertEq(arm.totalAssets(), beforeAssets + received - expected, "actual RFQ reconciles estimate");
        assertEq(_pending(base), 0, "pending assets cleared");
        assertEq(adapter.nextPendingIndex(), id + 1, "FIFO advanced");
        (uint256 remaining,,,,,,) = adapter.requests(id);
        assertEq(remaining, 0, "request cleared");
        assertEq(usde.balanceOf(address(adapter)), 0, "adapter USDe drained");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC drained");
        assertFalse(adapter.approvedOrders(minting.hashOrder(order)), "authorization cleared");
    }

    function _toUSDC(IERC20 base, uint256 shares) internal view returns (uint256) {
        return address(base) == Mainnet.USDE ? shares / 1e12 : susde.convertToAssets(shares) / 1e12;
    }

    function _pending(IERC20 base) internal view returns (uint256 pending) {
        (,,,,, pending,,,) = arm.baseAssetConfigs(address(base));
    }
}
