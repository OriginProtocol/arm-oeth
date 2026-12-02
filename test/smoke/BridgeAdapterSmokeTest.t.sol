// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "./AbstractSmokeTest.sol";

import {IERC20} from "contracts/Interfaces.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {BridgeAssetAdapter} from "contracts/adapters/BridgeAssetAdapter.sol";
import {PaxosAssetAdapter} from "contracts/adapters/PaxosAssetAdapter.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

/// @notice Fork tests for the issuer adapters against the live USDC ARM:
///         1. A later upgrade of the live PYUSD/USDG proxies to the refactored `PaxosAssetAdapter` keeps their
///            storage, the Paxos-named functions Talos calls, and 1:1 redemption.
///         2. Open USD can be added as a base asset with a `BridgeAssetAdapter` and redeemed through a Bridge
///            liquidation address, with Bridge settlement simulated by dealing USDC, less the fee, to the adapter.
contract Fork_BridgeAdapter_Smoke_Test is AbstractSmokeTest {
    /// @dev 10 = 0.1% Bridge settlement fee.
    uint256 internal constant BRIDGE_FEE = 10;
    /// @dev 0.999e36 = 1 - BRIDGE_FEE, so the ARM values queued Open USD at what Bridge will pay.
    uint256 internal constant OPEN_USD_CROSS_PRICE = 0.999e36;
    /// @dev 1e6 = 1 Open USD, Bridge's minimum for the Open USD -> USDC route.
    uint256 internal constant BRIDGE_MIN = 1e6;
    uint256 internal constant AMOUNT = 10_000e6;

    IERC20 internal usdc = IERC20(Mainnet.USDC);
    IERC20 internal openUsd = IERC20(Mainnet.OPEN_USD);
    MultiAssetARM internal usdcARM;
    address internal operator;
    address internal liquidationAddress = makeAddr("bridgeLiquidationAddress");

    function setUp() public override {
        super.setUp();
        usdcARM = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        operator = usdcARM.operator();

        vm.label(address(usdc), "USDC");
        vm.label(address(openUsd), "OPEN_USD");
        vm.label(address(usdcARM), "USDC_ARM");
        vm.label(liquidationAddress, "Bridge liquidation address");
    }

    //////////////////////////////////////////////////////
    /// --- Paxos proxy upgrade
    //////////////////////////////////////////////////////
    function test_UpgradePaxosAdapters_PreservesStorage() external {
        _assertUpgradePreservesStorage("USDC_ARM_PYUSD_ADAPTER", Mainnet.PYUSD);
        _assertUpgradePreservesStorage("USDC_ARM_USDG_ADAPTER", Mainnet.USDG);
    }

    function _assertUpgradePreservesStorage(string memory proxyName, address baseAsset) internal {
        Proxy proxy = Proxy(payable(resolver.resolve(proxyName)));
        PaxosAssetAdapter adapter = PaxosAssetAdapter(address(proxy));
        address recipientBefore = adapter.paxosRecipient();
        uint256 pendingBefore = adapter.pendingShares();
        uint256 settlingBefore = adapter.settlingShares();
        address operatorBefore = adapter.operator();
        address ownerBefore = adapter.owner();

        _upgrade(proxy, baseAsset);

        assertEq(adapter.recipient(), recipientBefore, "recipient preserved");
        assertEq(adapter.paxosRecipient(), recipientBefore, "paxosRecipient() still works");
        assertEq(adapter.pendingShares(), pendingBefore, "pendingShares preserved");
        assertEq(adapter.settlingShares(), settlingBefore, "settlingShares preserved");
        assertEq(adapter.operator(), operatorBefore, "operator preserved");
        assertEq(adapter.owner(), ownerBefore, "owner preserved");
        assertEq(adapter.arm(), address(usdcARM), "arm");
        assertEq(address(adapter.baseAsset()), baseAsset, "baseAsset");
        // New settings start at the Paxos behaviour.
        assertEq(adapter.settlementFee(), 0, "settlementFee");
        assertEq(adapter.minSubmitShares(), 0, "minSubmitShares");
    }

    function test_UpgradedPaxosAdapter_RedeemsOneToOne() external {
        Proxy proxy = Proxy(payable(resolver.resolve("USDC_ARM_PYUSD_ADAPTER")));
        _upgrade(proxy, Mainnet.PYUSD);
        PaxosAssetAdapter adapter = PaxosAssetAdapter(address(proxy));
        IERC20 pyusd = IERC20(Mainnet.PYUSD);

        deal(address(pyusd), address(usdcARM), pyusd.balanceOf(address(usdcARM)) + AMOUNT);
        uint256 settlingBefore = adapter.settlingShares();
        uint256 armUsdcBefore = usdc.balanceOf(address(usdcARM));

        vm.prank(operator);
        usdcARM.requestBaseAssetRedeem(address(pyusd), AMOUNT);
        // Submit only this test's shares through the legacy Talos entry point; live pending shares stay pending.
        // The log keeps the previously deployed `PaxosRedeemSubmitted` topic.
        address paxosRecipient = adapter.paxosRecipient();
        address adapterOperator = adapter.operator();
        vm.expectEmit(true, true, false, true, address(adapter));
        emit PaxosAssetAdapter.PaxosRedeemSubmitted(bytes32("PYUSD-test"), AMOUNT, paxosRecipient);
        vm.prank(adapterOperator);
        adapter.submitPaxosRedeem(AMOUNT, bytes32("PYUSD-test"));
        _settle(address(adapter), AMOUNT);

        vm.prank(operator);
        (,, uint256 assetsReceived) = usdcARM.claimBaseAssetRedeem(address(pyusd), AMOUNT);

        assertEq(assetsReceived, AMOUNT, "1:1 settlement");
        assertEq(usdc.balanceOf(address(usdcARM)), armUsdcBefore + AMOUNT, "ARM USDC");
        assertEq(adapter.settlingShares(), settlingBefore, "settlingShares back to before");
    }

    //////////////////////////////////////////////////////
    /// --- Open USD
    //////////////////////////////////////////////////////
    function test_OpenUSD_TokenFacts() external view {
        assertEq(openUsd.decimals(), 6, "decimals");
        // Transfers are checked against a blacklist policy, so neither the ARM nor a new adapter is blocked.
        (bool ok, bytes memory data) =
            address(openUsd).staticcall(abi.encodeWithSignature("isBlocked(address)", address(usdcARM)));
        assertTrue(ok, "isBlocked()");
        assertFalse(abi.decode(data, (bool)), "ARM not blocked");
    }

    function test_OpenUSD_FullRedeemFlow_WithSettlementFee() external {
        BridgeAssetAdapter adapter = _addOpenUsd();
        deal(address(openUsd), address(usdcARM), AMOUNT);

        uint256 totalAssetsBefore = usdcARM.totalAssets();
        uint256 armUsdcBefore = usdc.balanceOf(address(usdcARM));

        // 1. ARM queues Open USD in the adapter.
        vm.prank(operator);
        (, uint256 assetsExpected) = usdcARM.requestBaseAssetRedeem(address(openUsd), AMOUNT);
        assertEq(assetsExpected, AMOUNT, "assetsExpected 1:1");
        assertEq(openUsd.balanceOf(address(adapter)), AMOUNT, "adapter Open USD");

        // 2. Operator sends it to the Bridge liquidation address.
        vm.prank(operator);
        adapter.submitRedeem(AMOUNT, bytes32("OPEN-USD-test"));
        assertEq(openUsd.balanceOf(liquidationAddress), AMOUNT, "liquidation address Open USD");
        assertEq(adapter.settlingShares(), AMOUNT, "settlingShares");

        // 3. Bridge pays USDC less its fee to the adapter. 10,000 Open USD * 0.999 = 9,990 USDC.
        uint256 settled = AMOUNT * (10_000 - BRIDGE_FEE) / 10_000;
        _settle(address(adapter), settled);

        // 4. ARM claims the settled USDC.
        vm.prank(operator);
        (,, uint256 assetsReceived) = usdcARM.claimBaseAssetRedeem(address(openUsd), AMOUNT);

        assertEq(assetsReceived, settled, "assetsReceived after fee");
        assertEq(usdc.balanceOf(address(usdcARM)), armUsdcBefore + settled, "ARM USDC");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
        assertEq(adapter.settlingShares(), 0, "settlingShares cleared");
        // The cross price already discounts the Bridge fee, so LPs see no loss at any step.
        assertApproxEqAbs(usdcARM.totalAssets(), totalAssetsBefore, 2, "totalAssets unchanged");
    }

    function test_OpenUSD_ReturnedDeposit_IsRequeued() external {
        BridgeAssetAdapter adapter = _addOpenUsd();
        deal(address(openUsd), address(usdcARM), AMOUNT);

        vm.startPrank(operator);
        usdcARM.requestBaseAssetRedeem(address(openUsd), AMOUNT);
        adapter.submitRedeem(AMOUNT, bytes32("OPEN-USD-test"));
        vm.stopPrank();

        // Bridge rejects the deposit and returns the Open USD to the adapter.
        vm.prank(liquidationAddress);
        openUsd.transfer(address(adapter), AMOUNT);

        vm.prank(operator);
        adapter.requeueReturnedShares(AMOUNT);
        assertEq(adapter.pendingShares(), AMOUNT, "pendingShares");
        assertEq(adapter.settlingShares(), 0, "settlingShares");
    }

    //////////////////////////////////////////////////////
    /// --- Helpers
    //////////////////////////////////////////////////////
    /// @dev Upgrades a live Paxos adapter proxy to the refactored `PaxosAssetAdapter`, as the multisig would later.
    function _upgrade(Proxy proxy, address baseAsset) internal {
        PaxosAssetAdapter impl = new PaxosAssetAdapter(address(usdcARM), baseAsset, Mainnet.USDC);
        vm.prank(proxy.owner());
        proxy.upgradeTo(address(impl));
    }

    /// @dev Deploys an Open USD adapter pointing at a mocked Bridge liquidation address and adds Open USD to the ARM.
    function _addOpenUsd() internal returns (BridgeAssetAdapter adapter) {
        address owner = usdcARM.owner();
        Proxy proxy = new Proxy();
        BridgeAssetAdapter impl = new BridgeAssetAdapter(address(usdcARM), Mainnet.OPEN_USD, Mainnet.USDC);
        proxy.initialize(
            address(impl),
            owner,
            abi.encodeWithSelector(BridgeAssetAdapter.initialize.selector, operator, liquidationAddress)
        );
        adapter = BridgeAssetAdapter(address(proxy));
        vm.label(address(adapter), "OPEN_USD_ADAPTER");

        vm.startPrank(owner);
        adapter.setSettlementFee(BRIDGE_FEE);
        adapter.setMinSubmitShares(BRIDGE_MIN);
        // Cross price at 1 - fee, with the buy price below it.
        usdcARM.addBaseAsset(Mainnet.OPEN_USD, address(adapter), 0.998e36, 1e36, 0, 0, OPEN_USD_CROSS_PRICE, true);
        vm.stopPrank();
    }

    /// @dev Simulates off-chain settlement by adding `amount` USDC to the adapter balance.
    function _settle(address adapter, uint256 amount) internal {
        deal(address(usdc), adapter, usdc.balanceOf(adapter) + amount);
    }
}
