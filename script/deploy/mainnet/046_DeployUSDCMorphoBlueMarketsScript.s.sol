// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

// Contracts
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {MorphoBlueMarket, MorphoMarketId, MorphoMarketParams} from "contracts/markets/MorphoBlueMarket.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";

/// @title Deploy direct Morpho Blue markets for the USDC ARM
/// @notice Deploys nine immutable MorphoBlueMarket implementations and their proxies for OETH/USDC,
///         WBTC/USDC, cbBTC/USDC, mF-ONE/USDC, wstETH/USDC, WETH/USDC, wFalconX/USDC, PST/USDC,
///         and PRIME/USDC. The proxies are registered as supported USDC ARM markets in fork simulations,
///         but no market is activated automatically.
/// @dev After broadcasting, the 5/8 multisig must call USDC_ARM.addMarkets with the nine proxy
///      addresses recorded by this script. Registration in _fork() only simulates that Safe action.
/// @dev Expected market IDs are asserted before deployment.
contract $046_DeployUSDCMorphoBlueMarketsScript is AbstractDeployScript("046_DeployUSDCMorphoBlueMarketsScript") {
    address internal constant OWNER = Mainnet.MULTISIG_5_OF_8;
    address internal constant HARVESTER = Mainnet.BUYBACK_OPERATOR;

    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint256 internal constant LLTV_86_PERCENT = 0.86e18;
    uint256 internal constant LLTV_91_5_PERCENT = 0.915e18;

    bytes32 internal constant OETH_USDC_ID = 0xb8fef900b383db2dbbf4458c7f46acf5b140f26d603a6d1829963f241b82510e;
    bytes32 internal constant WBTC_USDC_ID = 0x3a85e619751152991742810df6ec69ce473daef99e28a64ab2340d7b7ccfee49;
    bytes32 internal constant CBBTC_USDC_A6D6_ID = 0x64d65c9a2d91c36d56fbc42d69e979335320169b3df63bf92789e2c8883fcc64;
    bytes32 internal constant MF_ONE_USDC_ID = 0xef2c308b5abecf5c8750a1aa82b47c558005feb7a03f4f8e1ad682d71ac8d0ba;
    bytes32 internal constant WSTETH_USDC_ID = 0xb323495f7e4148be5643a4ea4a8221eef163e4bccfdedc2a6f4696baacbc86cc;
    bytes32 internal constant WETH_USDC_ID = 0x94b823e6bd8ea533b4e33fbc307faea0b307301bc48763acc4d4aa4def7636cd;
    bytes32 internal constant WFALCONX_USDC_ID = 0x2a0b893471c785a1f0fda00df7fca578b703eef7ae7186d2429c2824b5212467;
    bytes32 internal constant PST_USDC_ID = 0x002278ea242ec722813b4fe3c8eeaa07dbc331c731cc0b4248a1bf0771f933ea;
    bytes32 internal constant PRIME_USDC_ID = 0x755f954513d31d5f24aaf3d0cdc5e913a28383f8ea8ff85be9ffffa7371fb64d;

    address internal constant OETH_USDC_ORACLE = 0xE8aDfF9117151fb5ad7313873780b87cC56EEDB0;
    address internal constant WBTC_USDC_ORACLE = 0xDddd770BADd886dF3864029e4B377B5F6a2B6b83;
    address internal constant CBBTC_USDC_A6D6_ORACLE = 0xA6D6950c9F177F1De7f7757FB33539e3Ec60182a;
    address internal constant MF_ONE_USDC_ORACLE = 0x0cB1928EcA8783F05a07D9Ae2AfB33f38BFBEb78;
    address internal constant WSTETH_USDC_ORACLE = 0x48F7E36EB6B826B2dF4B2E630B62Cd25e89E40e2;
    address internal constant WETH_USDC_ORACLE = 0x0F948CBa8231Db7898ef36A4212581Ad7b1B4580;
    address internal constant WFALCONX_USDC_ORACLE = 0x52eA2C12734B5bB61e1edf52Bb0f01D9206493Fc;
    address internal constant PST_USDC_ORACLE = 0xa5657B406Fc4282039861C6fcA64452aeFEC8ac0;
    address internal constant PRIME_USDC_ORACLE = 0x999eFF9cA63D23A60A0Cd19B9F65A0918674119a;

    function _execute() internal override {
        address usdcARM = resolver.resolve("USDC_ARM");

        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_OETH", usdcARM, _params(Mainnet.OETH, OETH_USDC_ORACLE, LLTV_86_PERCENT), OETH_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_WBTC", usdcARM, _params(Mainnet.WBTC, WBTC_USDC_ORACLE, LLTV_86_PERCENT), WBTC_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_CBBTC_64D65C9A",
            usdcARM,
            _params(Mainnet.CBBTC, CBBTC_USDC_A6D6_ORACLE, LLTV_86_PERCENT),
            CBBTC_USDC_A6D6_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_MF_ONE",
            usdcARM,
            _params(Mainnet.MF_ONE, MF_ONE_USDC_ORACLE, LLTV_91_5_PERCENT),
            MF_ONE_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_WSTETH",
            usdcARM,
            _params(Mainnet.WSTETH, WSTETH_USDC_ORACLE, LLTV_86_PERCENT),
            WSTETH_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_WETH", usdcARM, _params(Mainnet.WETH, WETH_USDC_ORACLE, LLTV_86_PERCENT), WETH_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_WFALCONX",
            usdcARM,
            _params(Mainnet.WFALCONX, WFALCONX_USDC_ORACLE, LLTV_91_5_PERCENT),
            WFALCONX_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_PST", usdcARM, _params(Mainnet.PST, PST_USDC_ORACLE, LLTV_86_PERCENT), PST_USDC_ID
        );
        _deployMarket(
            "USDC_ARM_MORPHO_BLUE_PRIME",
            usdcARM,
            _params(Mainnet.PRIME, PRIME_USDC_ORACLE, LLTV_86_PERCENT),
            PRIME_USDC_ID
        );
    }

    function _fork() internal override {
        MultiAssetARM usdcARM = MultiAssetARM(payable(resolver.resolve("USDC_ARM")));
        address[] memory markets = _deployedMarkets();

        uint256 unsupportedCount;
        for (uint256 i; i < markets.length; ++i) {
            if (!usdcARM.supportedMarkets(markets[i])) ++unsupportedCount;
        }
        if (unsupportedCount == 0) return;

        address[] memory unsupportedMarkets = new address[](unsupportedCount);
        uint256 next;
        for (uint256 i; i < markets.length; ++i) {
            if (!usdcARM.supportedMarkets(markets[i])) unsupportedMarkets[next++] = markets[i];
        }

        // Registration is an owner action. The operator can subsequently choose among these
        // wrappers with setActiveMarket without granting it authority to add arbitrary markets.
        vm.prank(usdcARM.owner());
        usdcARM.addMarkets(unsupportedMarkets);
    }

    function _deployMarket(
        string memory deploymentName,
        address usdcARM,
        MorphoMarketParams memory params,
        bytes32 expectedId
    ) internal {
        require(keccak256(abi.encode(params)) == expectedId, "Unexpected Morpho market ID");

        MorphoBlueMarket implementation = new MorphoBlueMarket(Mainnet.MORPHO_BLUE, usdcARM, params);
        _recordDeployment(string.concat(deploymentName, "_IMPL"), address(implementation));

        Proxy marketProxy = new Proxy();
        _recordDeployment(deploymentName, address(marketProxy));
        marketProxy.initialize(
            address(implementation),
            OWNER,
            abi.encodeCall(MorphoBlueMarket.initialize, (HARVESTER, Mainnet.MERKLE_DISTRIBUTOR))
        );

        require(
            MorphoMarketId.unwrap(MorphoBlueMarket(address(marketProxy)).marketId()) == expectedId,
            "Initialized wrong Morpho market"
        );
    }

    function _params(address collateralToken, address oracle, uint256 lltv)
        internal
        pure
        returns (MorphoMarketParams memory)
    {
        return MorphoMarketParams({
            loanToken: Mainnet.USDC,
            collateralToken: collateralToken,
            oracle: oracle,
            irm: ADAPTIVE_CURVE_IRM,
            lltv: lltv
        });
    }

    function _deployedMarkets() internal view returns (address[] memory markets) {
        markets = new address[](9);
        markets[0] = resolver.resolve("USDC_ARM_MORPHO_BLUE_OETH");
        markets[1] = resolver.resolve("USDC_ARM_MORPHO_BLUE_WBTC");
        markets[2] = resolver.resolve("USDC_ARM_MORPHO_BLUE_CBBTC_64D65C9A");
        markets[3] = resolver.resolve("USDC_ARM_MORPHO_BLUE_MF_ONE");
        markets[4] = resolver.resolve("USDC_ARM_MORPHO_BLUE_WSTETH");
        markets[5] = resolver.resolve("USDC_ARM_MORPHO_BLUE_WETH");
        markets[6] = resolver.resolve("USDC_ARM_MORPHO_BLUE_WFALCONX");
        markets[7] = resolver.resolve("USDC_ARM_MORPHO_BLUE_PST");
        markets[8] = resolver.resolve("USDC_ARM_MORPHO_BLUE_PRIME");
    }
}
