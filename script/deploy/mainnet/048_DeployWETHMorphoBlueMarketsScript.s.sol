// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Contracts
import {Proxy} from "contracts/Proxy.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";
import {MultiAssetARM} from "contracts/MultiAssetARM.sol";
import {MorphoBlueMarket, MorphoMarketId, MorphoMarketParams} from "contracts/markets/MorphoBlueMarket.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";
import {GovHelper, GovProposal} from "script/deploy/helpers/GovHelper.sol";

/// @title Deploy direct Morpho Blue markets for the WETH ARM
/// @notice Deploys three immutable MorphoBlueMarket implementations and their proxies for the
///         Morpho Blue markets the WETH ARM's MetaMorpho vault (Mainnet.MORPHO_WETH_VAULT) supplies to:
///         wstETH/WETH 96.5% LLTV, wstETH/WETH 94.5% LLTV and weETH/WETH 94.5% LLTV.
///         The proxies are owned by the Timelock, like the WETH ARM and its MetaMorpho wrapper.
/// @dev WETH_ARM.addMarkets is onlyOwner and the WETH ARM is owned by the Timelock, so the three
///      proxies are registered by a governance proposal. No market is activated: the operator
///      chooses among the registered wrappers with setActiveMarket.
/// @dev Expected market IDs are asserted before deployment.
contract $048_DeployWETHMorphoBlueMarketsScript is AbstractDeployScript("048_DeployWETHMorphoBlueMarketsScript") {
    using GovHelper for GovProposal;

    bool public constant override skip = false;

    address internal constant OWNER = Mainnet.TIMELOCK;
    /// @dev Same harvester as the WETH ARM MetaMorpho wrapper (MORPHO_MARKET_WETH_ARM), so rewards keep flowing to the 2/8.
    address internal constant HARVESTER = Mainnet.MULTISIG_2_OF_8;

    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    /// @dev 0.965e18 = 96.5% LLTV
    uint256 internal constant LLTV_96_5_PERCENT = 0.965e18;
    /// @dev 0.945e18 = 94.5% LLTV
    uint256 internal constant LLTV_94_5_PERCENT = 0.945e18;

    bytes32 internal constant WSTETH_WETH_965_ID = 0xb8fc70e82bc5bb53e773626fcc6a23f7eefa036918d7ef216ecfb1950a94a85e;
    bytes32 internal constant WSTETH_WETH_945_ID = 0xd0e50cdac92fe2172043f5e0c36532c6369d24947e40968f34a5e8819ca9ec5d;
    bytes32 internal constant WEETH_WETH_945_ID = 0x37e7484d642d90f14451f1910ba4b7b8e4c3ccdd0ec28f8b2bdb35479e472ba7;

    address internal constant WSTETH_WETH_ORACLE = 0xbD60A6770b27E084E8617335ddE769241B0e71D8;
    address internal constant WEETH_WETH_ORACLE = 0xbDd2F2D473E8D63d1BFb0185B5bDB8046ca48a72;

    function _execute() internal override {
        address wethARM = resolver.resolve("WETH_ARM");

        _deployMarket(
            "WETH_ARM_MORPHO_BLUE_WSTETH_965",
            wethARM,
            _params(Mainnet.WSTETH, WSTETH_WETH_ORACLE, LLTV_96_5_PERCENT),
            WSTETH_WETH_965_ID
        );
        _deployMarket(
            "WETH_ARM_MORPHO_BLUE_WSTETH_945",
            wethARM,
            _params(Mainnet.WSTETH, WSTETH_WETH_ORACLE, LLTV_94_5_PERCENT),
            WSTETH_WETH_945_ID
        );
        _deployMarket(
            "WETH_ARM_MORPHO_BLUE_WEETH_945",
            wethARM,
            _params(Mainnet.WEETH, WEETH_WETH_ORACLE, LLTV_94_5_PERCENT),
            WEETH_WETH_945_ID
        );
    }

    /// @dev The action always lists the three proxies, even if some are already supported. Fork replays
    ///      of a pending proposal are idempotent because GovHelper.simulate stops at an Executed proposal,
    ///      which it finds by ID. Filtering the list would change the ID once executed and break that.
    function _buildGovernanceProposal() internal override {
        address wethARM = resolver.resolve("WETH_ARM");
        require(Proxy(payable(wethARM)).owner() == Mainnet.TIMELOCK, "Unexpected WETH ARM owner");

        govProposal.setDescription(
            "Add direct Morpho Blue markets to the WETH ARM (resubmission)\n\n"
            "The WETH ARM lends its idle WETH through a MetaMorpho vault that supplies to three Morpho Blue markets: "
            "wstETH/WETH 96.5% LLTV, wstETH/WETH 94.5% LLTV and weETH/WETH 94.5% LLTV. "
            "This proposal registers a direct wrapper for each of these markets as a supported WETH ARM lending "
            "market. It does not change the active market: the operator can later move the ARM's liquidity "
            "to one of these markets."
        );
        govProposal.action(wethARM, "addMarkets(address[])", abi.encode(_deployedMarkets()));
    }

    /// @dev Read-only check after the governance simulation. It must not change any state because the
    ///      smoke tests run on top of whatever _fork() leaves behind.
    function _fork() internal view override {
        MultiAssetARM wethARM = MultiAssetARM(payable(resolver.resolve("WETH_ARM")));
        address[] memory markets = _deployedMarkets();
        for (uint256 i; i < markets.length; ++i) {
            require(wethARM.supportedMarkets(markets[i]), "Morpho Blue market not registered");
        }
    }

    function _deployMarket(
        string memory deploymentName,
        address wethARM,
        MorphoMarketParams memory params,
        bytes32 expectedId
    ) internal {
        require(keccak256(abi.encode(params)) == expectedId, "Unexpected Morpho market ID");

        MorphoBlueMarket implementation = new MorphoBlueMarket(Mainnet.MORPHO_BLUE, wethARM, params);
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
            loanToken: Mainnet.WETH,
            collateralToken: collateralToken,
            oracle: oracle,
            irm: ADAPTIVE_CURVE_IRM,
            lltv: lltv
        });
    }

    function _deployedMarkets() internal view returns (address[] memory markets) {
        markets = new address[](3);
        markets[0] = resolver.resolve("WETH_ARM_MORPHO_BLUE_WSTETH_965");
        markets[1] = resolver.resolve("WETH_ARM_MORPHO_BLUE_WSTETH_945");
        markets[2] = resolver.resolve("WETH_ARM_MORPHO_BLUE_WEETH_945");
    }
}
