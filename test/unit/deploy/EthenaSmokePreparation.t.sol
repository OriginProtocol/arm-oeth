// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest, IEthenaSmokePrices} from "test/smoke/AbstractSmokeTest.sol";
import {AbstractARM} from "contracts/AbstractARM.sol";
import {IStakedUSDe} from "contracts/Interfaces.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

contract EthenaSmokePreparationTest is AbstractSmokeTest {
    address internal constant ADAPTER = 0xE620aFB67223AE03C260112aE21A717Af94C90f0;
    address internal constant LEGACY_IMPL = 0x1707b933037287eAf35A64ff1E89Cb00Db809aaB;
    address internal constant ARM = address(0x1234);
    address internal constant OPERATOR = address(0x5678);
    address internal constant UNSTAKER = address(0x9012);

    function setUp() public override {
        vm.warp(1 days);
        vm.etch(ADAPTER, hex"00");
        vm.mockCall(ADAPTER, abi.encodeWithSignature("arm()"), abi.encode(ARM));
        vm.mockCall(ADAPTER, abi.encodeWithSignature("MAX_UNSTAKERS()"), abi.encode(uint8(1)));
        vm.mockCall(ADAPTER, abi.encodeWithSignature("unstakers(uint256)", 0), abi.encode(UNSTAKER));
        vm.mockCall(ADAPTER, abi.encodeWithSignature("requestShares(address)", UNSTAKER), abi.encode(uint256(5 ether)));
        vm.mockCall(ADAPTER, abi.encodeWithSignature("susde()"), abi.encode(Mainnet.SUSDE));
        vm.mockCall(ARM, abi.encodeWithSignature("operator()"), abi.encode(OPERATOR));
        vm.mockCall(
            Mainnet.SUSDE,
            abi.encodeCall(IStakedUSDe.cooldowns, (UNSTAKER)),
            abi.encode(uint104(8 days), uint152(5 ether))
        );
        vm.mockCall(Mainnet.SUSDE, abi.encodeCall(IStakedUSDe.cooldownDuration, ()), abi.encode(uint24(7 days)));
        vm.mockCall(
            ARM,
            abi.encodeCall(IEthenaSmokePrices.baseAssetConfigs, (Mainnet.SUSDE)),
            abi.encode(uint128(0.99e36), uint128(0.999e36), uint128(100 ether), uint128(200 ether))
        );
        vm.mockCall(ARM, _claimData(), abi.encode(uint256(5 ether), uint256(5 ether), uint256(5 ether)));
        vm.mockCall(ARM, _priceData(), "");
    }

    function test_prepareLegacyAdapterDrainsQueueAndRaisesSellPrice() public {
        vm.mockCall(ADAPTER, abi.encodeCall(Proxy.implementation, ()), abi.encode(LEGACY_IMPL));
        vm.expectCall(ARM, _claimData(), 1);
        vm.expectCall(ARM, _priceData(), 1);

        _prepareEthenaUpgrade();

        assertEq(block.timestamp, 8 days);
    }

    function test_prepareUpgradedAdapterLeavesQueueTimeAndPricesUntouched() public {
        vm.mockCall(ADAPTER, abi.encodeCall(Proxy.implementation, ()), abi.encode(address(0xBEEF)));
        vm.expectCall(ADAPTER, abi.encodeWithSignature("arm()"), 0);
        vm.expectCall(ARM, _claimData(), 0);
        vm.expectCall(ARM, _priceData(), 0);

        _prepareEthenaUpgrade();

        assertEq(block.timestamp, 1 days);
    }

    function _claimData() internal pure returns (bytes memory) {
        return abi.encodeCall(AbstractARM.claimBaseAssetRedeem, (Mainnet.SUSDE, 5 ether));
    }

    function _priceData() internal pure returns (bytes memory) {
        return abi.encodeCall(
            AbstractARM.setPrices,
            (Mainnet.SUSDE, uint128(0.99e36), uint128(1e36), uint128(100 ether), uint128(200 ether))
        );
    }
}
