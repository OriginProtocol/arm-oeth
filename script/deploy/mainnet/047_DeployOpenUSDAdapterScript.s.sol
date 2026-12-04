// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Contracts
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {BridgeAssetAdapter} from "contracts/adapters/BridgeAssetAdapter.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";

/// @title Add Open USD to the USDC ARM
/// @notice Deploys a BridgeAssetAdapter (proxy + implementation) that redeems Open Standard's Open USD
///         into USDC through a Bridge liquidation address, and adds Open USD as a base asset of the USDC ARM.
///         The adapter is operated by the Talos KMS relayer and owned by the 2/8 multisig, which also owns
///         the USDC ARM.
/// @dev The adapter is initialized with the placeholder `Mainnet.BRIDGE_LIQUIDATION_ADDRESS`; the 2/8 multisig
///      replaces it via `setRecipient()` once the liquidation address is created. Talos refuses to submit to the
///      placeholder. `addBaseAsset` is a multisig action, simulated in _fork() and executed separately on mainnet.
///      Events: the adapter emits the generic issuer events (`RedeemRequested`, `RedeemSubmitted`, `RedeemClaimed`,
///      `RecipientUpdated`) that Open USD monitoring tracks. The live PYUSD/USDG adapters still emit the old
///      `Paxos*` events and switch to these same generic events when their proxies are upgraded to the refactored
///      `PaxosAssetAdapter`, so that monitoring covers them with no extra work.
contract $047_DeployOpenUSDAdapterScript is AbstractDeployScript("047_DeployOpenUSDAdapterScript") {
    /// @dev Bridge settlement fee for Open USD -> USDC.
    /// 10 = 0.1% fee, so 10,000 Open USD settles 9,990 USDC.
    /// TODO: confirm with Bridge before deploying.
    uint256 internal constant BRIDGE_FEE = 10;
    /// @dev 1e6 = 1 Open USD, Bridge's minimum for the Open USD -> USDC route. Smaller deposits are neither
    ///      credited nor returned, so the adapter refuses to submit less.
    uint256 internal constant BRIDGE_MIN_SUBMIT = 1e6;

    /// @dev 0.999e36 = Open USD valued at 0.999 USDC in totalAssets(), i.e. 1 USDC less the 0.1% Bridge fee, so
    ///      redeeming through Bridge does not reduce totalAssets().
    uint256 internal constant CROSS_PRICE = 0.999e36;
    /// @dev 0.998e36 = ARM pays 0.998 USDC per Open USD bought from traders (must stay below cross).
    uint256 internal constant BUY_PRICE = 0.998e36;
    /// @dev 1e36 = ARM charges 1 USDC per Open USD sold to traders (must stay at/above cross).
    uint256 internal constant SELL_PRICE = 1e36;

    function _execute() internal override {
        address usdcARM = resolver.resolve("USDC_ARM");

        // 1. Deploy the adapter proxy.
        Proxy adapterProxy = new Proxy();
        _recordDeployment("USDC_ARM_OPEN_USD_ADAPTER", address(adapterProxy));

        // 2. Deploy the adapter implementation for the USDC ARM.
        BridgeAssetAdapter adapterImpl = new BridgeAssetAdapter(usdcARM, Mainnet.OPEN_USD, Mainnet.USDC);
        _recordDeployment("USDC_ARM_OPEN_USD_ADAPTER_IMPL", address(adapterImpl));

        // 3. Initialize with Talos as operator and the placeholder liquidation address; the deployer stays owner
        //    to configure the Bridge settlement settings.
        bytes memory data = abi.encodeWithSelector(
            BridgeAssetAdapter.initialize.selector, Mainnet.ARM_TALOS_RELAYER, Mainnet.BRIDGE_LIQUIDATION_ADDRESS
        );
        adapterProxy.initialize(address(adapterImpl), deployer, data);
        BridgeAssetAdapter adapter = BridgeAssetAdapter(address(adapterProxy));

        // 4. Configure the Bridge fee and minimum deposit.
        adapter.setSettlementFee(BRIDGE_FEE);
        adapter.setMinSubmitShares(BRIDGE_MIN_SUBMIT);

        // 5. Hand the adapter to the 2/8 multisig.
        adapterProxy.setOwner(Mainnet.MULTISIG_2_OF_8);
    }

    function _fork() internal override {
        MultiAssetARM usdcARM = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        address adapter = resolver.resolve("USDC_ARM_OPEN_USD_ADAPTER");

        // Idempotent: the deployment runner can replay pending multisig actions on forks.
        (,,,,,,,, address currentAdapter) = usdcARM.baseAssetConfigs(Mainnet.OPEN_USD);
        if (currentAdapter != address(0)) return;

        vm.prank(usdcARM.owner());
        usdcARM.addBaseAsset(
            Mainnet.OPEN_USD,
            adapter,
            BUY_PRICE,
            SELL_PRICE,
            0, // buyAmount: no swaps until the Operator sets the swap limits via setPrices()
            0, // sellAmount
            CROSS_PRICE,
            true
        );
    }
}
