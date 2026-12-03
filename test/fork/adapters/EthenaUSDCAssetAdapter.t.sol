// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {Resolver} from "script/deploy/helpers/Resolver.sol";
import {State} from "script/deploy/helpers/DeploymentTypes.sol";
import {$045_DeployUSDCEthenaAdaptersScript} from "script/deploy/mainnet/045_DeployUSDCEthenaAdaptersScript.s.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {IERC20, IStakedUSDe, IEthenaMinting} from "contracts/Interfaces.sol";
import {Proxy} from "contracts/Proxy.sol";
import {USDeAssetAdapter} from "contracts/adapters/USDeAssetAdapter.sol";
import {SUSDeAssetAdapter} from "contracts/adapters/SUSDeAssetAdapter.sol";
import {AbstractEthenaUSDCAssetAdapter} from "contracts/adapters/AbstractEthenaUSDCAssetAdapter.sol";

interface IEthenaAdmin {
    function owner() external view returns (address);
    function grantRole(bytes32 role, address account) external;
    function addWhitelistedBenefactor(address benefactor) external;
    function setCooldownDuration(uint24 duration) external;
}

/// @notice Executes against real mainnet USDe, sUSDe and EthenaMinting code. Whitelisting and
///         privileged relayer execution are impersonated locally; no API calls or live orders are sent.
contract Fork_EthenaUSDCAssetAdapter_Test is Test {
    IEthenaMinting internal minting;
    USDeAssetAdapter internal usdeAdapter;
    SUSDeAssetAdapter internal susdeAdapter;

    function setUp() public {
        vm.createSelectFork("mainnet", 26_531_928);
        minting = IEthenaMinting(Mainnet.ETHENA_MINTING);
        usdeAdapter = USDeAssetAdapter(
            _proxy(address(new USDeAssetAdapter(address(this), Mainnet.USDE, Mainnet.USDC, address(minting))))
        );
        susdeAdapter = SUSDeAssetAdapter(
            _proxy(
                address(
                    new SUSDeAssetAdapter(address(this), Mainnet.USDE, Mainnet.USDC, address(minting), Mainnet.SUSDE)
                )
            )
        );
        IEthenaAdmin admin = IEthenaAdmin(address(minting));
        vm.startPrank(admin.owner());
        admin.grantRole(keccak256("REDEEMER_ROLE"), address(this));
        admin.addWhitelistedBenefactor(address(usdeAdapter));
        admin.addWhitelistedBenefactor(address(susdeAdapter));
        vm.stopPrank();
        deal(Mainnet.USDC, address(minting), 1_000_000e6);
    }

    function _proxy(address impl) internal returns (address) {
        Proxy proxy = new Proxy();
        proxy.initialize(
            impl, address(this), abi.encodeCall(AbstractEthenaUSDCAssetAdapter.initialize, (address(this), 10))
        );
        return address(proxy);
    }

    function _settle(AbstractEthenaUSDCAssetAdapter adapter, uint256 shares, uint256 usdeAmount) internal {
        IEthenaMinting.Order memory order = IEthenaMinting.Order(
            "RFQ-fork-only",
            IEthenaMinting.OrderType.REDEEM,
            uint120(block.timestamp + 15 minutes),
            1,
            address(adapter),
            address(adapter),
            Mainnet.USDC,
            uint128(usdeAmount / 1e12),
            uint128(usdeAmount)
        );
        adapter.authorizeOrder(0, order);
        minting.redeem(order, IEthenaMinting.Signature(IEthenaMinting.SignatureType.EIP1271, ""));
        assertTrue(adapter.orderExecuted(0));
        uint256 beforeBalance = IERC20(Mainnet.USDC).balanceOf(address(this));
        (uint256 claimed,, uint256 received) = adapter.redeem(shares);
        assertEq(claimed, shares);
        assertEq(received, usdeAmount / 1e12);
        assertEq(IERC20(Mainnet.USDC).balanceOf(address(this)) - beforeBalance, received);
        assertEq(IERC20(Mainnet.USDE).balanceOf(address(adapter)), 0);
    }

    function test_DeploymentScript_RegistersAssetsWithZeroLimits() public {
        Resolver resolver = Resolver(address(uint160(uint256(keccak256("Resolver")))));
        vm.etch(address(resolver), address(new Resolver()).code);
        resolver.setState(State.FORK_TEST);
        address armAddress = 0x9E3A7026E5767F2d7Ff5e83b0ed011005f45a170;
        resolver.addContract("USDC_ARM", armAddress);
        $045_DeployUSDCEthenaAdaptersScript deployment = new $045_DeployUSDCEthenaAdaptersScript();
        deployment.run();
        deployment.runFork(); // Registration remains idempotent on replay.
        MultiAssetARM arm = MultiAssetARM(payable(armAddress));
        _checkRegistration(arm, Mainnet.USDE, resolver.resolve("USDC_ARM_USDE_ADAPTER"), true);
        _checkRegistration(arm, Mainnet.SUSDE, resolver.resolve("USDC_ARM_SUSDE_ADAPTER"), false);
    }

    function _checkRegistration(MultiAssetARM arm, address base, address adapter, bool expectedPegged) internal view {
        (,, uint128 buyRemaining, uint128 sellRemaining, uint128 crossPrice,, bool pegged,, address registeredAdapter) =
            arm.baseAssetConfigs(base);
        assertEq(buyRemaining, 0);
        assertEq(sellRemaining, 0);
        assertEq(crossPrice, 1e36);
        assertEq(pegged, expectedPegged);
        assertEq(registeredAdapter, adapter);
        assertEq(AbstractEthenaUSDCAssetAdapter(adapter).owner(), arm.owner());
        assertEq(AbstractEthenaUSDCAssetAdapter(adapter).operator(), Mainnet.ARM_TALOS_RELAYER);
        assertEq(AbstractEthenaUSDCAssetAdapter(adapter).asset(), Mainnet.USDC);
        assertEq(IERC20(base).allowance(address(arm), adapter), type(uint256).max);
    }

    function test_USDe_EthenaSettlement() public {
        deal(Mainnet.USDE, address(this), 100e18);
        IERC20(Mainnet.USDE).approve(address(usdeAdapter), 100e18);
        usdeAdapter.requestRedeem(100e18);
        _settle(usdeAdapter, 100e18, 100e18);
    }

    function test_SUSDe_ZeroDay_EthenaSettlement() public {
        vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
        IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(0);
        deal(Mainnet.SUSDE, address(this), 100e18);
        IERC20(Mainnet.SUSDE).approve(address(susdeAdapter), 100e18);
        susdeAdapter.requestRedeem(100e18);
        _settle(susdeAdapter, 100e18, IERC20(Mainnet.USDE).balanceOf(address(susdeAdapter)));
    }

    function test_SUSDe_NativeCooldown_EthenaSettlement() public {
        vm.prank(IEthenaAdmin(Mainnet.SUSDE).owner());
        IEthenaAdmin(Mainnet.SUSDE).setCooldownDuration(1 days);
        deal(Mainnet.SUSDE, address(this), 100e18);
        IERC20(Mainnet.SUSDE).approve(address(susdeAdapter), 100e18);
        susdeAdapter.requestRedeem(100e18);
        vm.warp(block.timestamp + 1 days);
        susdeAdapter.claimUnstake(0);
        _settle(susdeAdapter, 100e18, IERC20(Mainnet.USDE).balanceOf(address(susdeAdapter)));
    }
}
