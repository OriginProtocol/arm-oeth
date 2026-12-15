// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "@solmate/test/utils/mocks/MockERC20.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Ownable} from "contracts/Ownable.sol";
import {IDistributor} from "contracts/Interfaces.sol";
import {
    IMorphoBlue,
    IMorphoIrm,
    MorphoBlueMarket,
    MorphoMarketId,
    MorphoMarketParams,
    MorphoMarketState,
    MorphoPosition
} from "contracts/markets/MorphoBlueMarket.sol";

contract MockMorphoIrm is IMorphoIrm {
    uint256 public rate;

    function setRate(uint256 newRate) external {
        rate = newRate;
    }

    function borrowRateView(MorphoMarketParams memory, MorphoMarketState memory) external view returns (uint256) {
        return rate;
    }
}

contract MockMorphoBlue is IMorphoBlue {
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    mapping(MorphoMarketId => MorphoMarketState) internal states;
    mapping(MorphoMarketId => mapping(address => MorphoPosition)) internal positions;

    function createMarket(MorphoMarketParams memory params) external {
        states[_id(params)].lastUpdate = uint128(block.timestamp);
    }

    function setBorrowAssets(MorphoMarketParams memory params, uint128 assets) external {
        states[_id(params)].totalBorrowAssets = assets;
    }

    function setTotals(
        MorphoMarketParams memory params,
        uint128 supplyAssets,
        uint128 supplyShares,
        uint128 borrowAssets,
        uint128 fee
    ) external {
        MorphoMarketState storage state = states[_id(params)];
        state.totalSupplyAssets = supplyAssets;
        state.totalSupplyShares = supplyShares;
        state.totalBorrowAssets = borrowAssets;
        state.lastUpdate = uint128(block.timestamp);
        state.fee = fee;
    }

    function supply(MorphoMarketParams memory params, uint256 assets, uint256, address onBehalf, bytes memory)
        external
        returns (uint256 assetsSupplied, uint256 sharesSupplied)
    {
        MorphoMarketId id = _id(params);
        _accrue(params);
        MorphoMarketState storage state = states[id];
        sharesSupplied = assets * (uint256(state.totalSupplyShares) + VIRTUAL_SHARES)
            / (uint256(state.totalSupplyAssets) + VIRTUAL_ASSETS);
        state.totalSupplyAssets += uint128(assets);
        state.totalSupplyShares += uint128(sharesSupplied);
        positions[id][onBehalf].supplyShares += sharesSupplied;
        MockERC20(params.loanToken).transferFrom(msg.sender, address(this), assets);
        return (assets, sharesSupplied);
    }

    function withdraw(
        MorphoMarketParams memory params,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsWithdrawn, uint256 sharesWithdrawn) {
        MorphoMarketId id = _id(params);
        _accrue(params);
        MorphoMarketState storage state = states[id];

        if (shares == 0) {
            shares = _divUp(
                assets * (uint256(state.totalSupplyShares) + VIRTUAL_SHARES),
                uint256(state.totalSupplyAssets) + VIRTUAL_ASSETS
            );
        } else {
            assets = shares * (uint256(state.totalSupplyAssets) + VIRTUAL_ASSETS)
                / (uint256(state.totalSupplyShares) + VIRTUAL_SHARES);
        }

        require(assets <= uint256(state.totalSupplyAssets) - uint256(state.totalBorrowAssets), "insufficient liquidity");
        positions[id][onBehalf].supplyShares -= shares;
        state.totalSupplyAssets -= uint128(assets);
        state.totalSupplyShares -= uint128(shares);
        MockERC20(params.loanToken).transfer(receiver, assets);
        return (assets, shares);
    }

    function accrueInterest(MorphoMarketParams memory params) external {
        _accrue(params);
    }

    function position(MorphoMarketId id, address user) external view returns (MorphoPosition memory) {
        return positions[id][user];
    }

    function market(MorphoMarketId id) external view returns (MorphoMarketState memory) {
        return states[id];
    }

    function _accrue(MorphoMarketParams memory params) internal {
        MorphoMarketState storage state = states[_id(params)];
        uint256 elapsed = block.timestamp - state.lastUpdate;
        if (elapsed == 0 || state.totalBorrowAssets == 0) return;

        uint256 rate = IMorphoIrm(params.irm).borrowRateView(params, state);
        uint256 firstTerm = rate * elapsed;
        uint256 secondTerm = firstTerm * firstTerm / (2e18);
        uint256 thirdTerm = secondTerm * firstTerm / (3e18);
        uint256 interest = uint256(state.totalBorrowAssets) * (firstTerm + secondTerm + thirdTerm) / 1e18;
        state.totalBorrowAssets += uint128(interest);
        state.totalSupplyAssets += uint128(interest);
        if (state.fee != 0) {
            uint256 feeAssets = interest * uint256(state.fee) / 1e18;
            uint256 feeShares = feeAssets * (uint256(state.totalSupplyShares) + VIRTUAL_SHARES)
                / (uint256(state.totalSupplyAssets) - feeAssets + VIRTUAL_ASSETS);
            state.totalSupplyShares += uint128(feeShares);
        }
        state.lastUpdate = uint128(block.timestamp);
    }

    function _id(MorphoMarketParams memory params) internal pure returns (MorphoMarketId) {
        return MorphoMarketId.wrap(keccak256(abi.encode(params)));
    }

    function _divUp(uint256 numerator, uint256 denominator) internal pure returns (uint256) {
        return (numerator + denominator - 1) / denominator;
    }
}

contract Unit_MorphoBlueMarket_Test is Test {
    MockERC20 internal usdc;
    MockMorphoIrm internal irm;
    MockMorphoBlue internal morpho;
    MorphoBlueMarket internal wrapper;
    MorphoMarketParams internal params;

    address internal governor = makeAddr("governor");
    address internal harvester = makeAddr("harvester");
    address internal distributor = makeAddr("distributor");
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        usdc = new MockERC20("USDC", "USDC", 6);
        irm = new MockMorphoIrm();
        morpho = new MockMorphoBlue();

        params = MorphoMarketParams({
            loanToken: address(usdc),
            collateralToken: makeAddr("collateral"),
            oracle: makeAddr("oracle"),
            irm: address(irm),
            lltv: 0.86e18
        });
        morpho.createMarket(params);

        wrapper = _deployWrapper(params);
        usdc.approve(address(wrapper), type(uint256).max);
    }

    function test_InitializeStoresOneMarketConfiguration() external view {
        assertEq(wrapper.arm(), address(this));
        assertEq(wrapper.asset(), address(usdc));
        assertEq(MorphoMarketId.unwrap(wrapper.marketId()), keccak256(abi.encode(params)));
        (address loanToken, address collateralToken, address oracle, address marketIrm, uint256 lltv) =
            wrapper.marketParams();
        assertEq(loanToken, params.loanToken);
        assertEq(collateralToken, params.collateralToken);
        assertEq(oracle, params.oracle);
        assertEq(marketIrm, params.irm);
        assertEq(lltv, params.lltv);
        assertEq(address(wrapper.morpho()), address(morpho));
        assertEq(wrapper.harvester(), harvester);
        assertEq(address(wrapper.merkleDistributor()), distributor);
    }

    function test_SeparateImplementationsSupportImmutableMarketConfigurations() external {
        MorphoMarketParams memory secondParams = params;
        secondParams.collateralToken = makeAddr("second collateral");
        morpho.createMarket(secondParams);

        MorphoBlueMarket secondWrapper = _deployWrapper(secondParams);
        assertNotEq(
            Proxy(payable(address(wrapper))).implementation(),
            Proxy(payable(address(secondWrapper))).implementation(),
            "implementations"
        );
        assertNotEq(
            MorphoMarketId.unwrap(wrapper.marketId()), MorphoMarketId.unwrap(secondWrapper.marketId()), "market ids"
        );
    }

    function test_DepositAndRedeemFullPosition() external {
        usdc.mint(address(this), 1_000e6);
        uint256 shares = wrapper.deposit(1_000e6, address(this));

        assertGt(shares, 0);
        assertEq(wrapper.balanceOf(address(this)), shares);
        assertApproxEqAbs(wrapper.convertToAssets(shares), 1_000e6, 1);

        uint256 assets = wrapper.redeem(shares, address(this), address(this));
        assertApproxEqAbs(assets, 1_000e6, 1);
        assertEq(wrapper.balanceOf(address(this)), 0);
    }

    function test_ViewsIncludePendingInterestAndProtocolFeeDilution() external {
        usdc.mint(address(this), 1_000e6);
        uint256 shares = wrapper.deposit(1_000e6, address(this));

        // Seed borrowing without removing mock liquidity. 10% simple first-order interest over the warp.
        morpho.setTotals(params, 1_000e6, uint128(shares), 500e6, 0.1e18);
        irm.setRate(1e17 / 100);
        vm.warp(vm.getBlockTimestamp() + 100);

        assertGt(wrapper.convertToAssets(shares), 1_000e6);
        // A 10% protocol fee dilutes the wrapper relative to a fee-free projection.
        uint256 netAssets = wrapper.convertToAssets(shares);
        morpho.setTotals(params, 1_000e6, uint128(shares), 500e6, 0);
        vm.warp(vm.getBlockTimestamp() + 100);
        uint256 grossAssets = wrapper.convertToAssets(shares);
        assertLt(netAssets, grossAssets);
    }

    function test_ProjectedValuesMatchAccruedStateWithProtocolFee() external {
        usdc.mint(address(this), 1_000e6);
        uint256 shares = wrapper.deposit(1_000e6, address(this));
        morpho.setTotals(params, 1_000e6, uint128(shares), 500e6, 0.1e18);
        irm.setRate(1e15);
        vm.warp(vm.getBlockTimestamp() + 100);

        uint256 assetsBefore = wrapper.convertToAssets(shares);
        uint256 sharesBefore = wrapper.convertToShares(100e6);
        uint256 maxWithdrawBefore = wrapper.maxWithdraw(address(this));
        uint256 maxRedeemBefore = wrapper.maxRedeem(address(this));
        wrapper.accrueInterest();

        MorphoMarketState memory state = morpho.market(wrapper.marketId());
        // 500 USDC borrowed at 0.001 per second for 100 seconds accrues 52.583333 USDC.
        uint256 interest = 52_583_333;
        assertEq(state.lastUpdate, block.timestamp, "interest materialized");
        assertEq(state.totalBorrowAssets, 500e6 + interest, "accrued borrow assets");
        assertEq(state.totalSupplyAssets, 1_000e6 + interest, "accrued supply assets");
        assertGt(state.totalSupplyShares, shares, "fee shares minted");

        assertEq(wrapper.convertToAssets(shares), assetsBefore, "asset projection");
        assertEq(wrapper.convertToShares(100e6), sharesBefore, "share projection");
        assertEq(wrapper.maxWithdraw(address(this)), maxWithdrawBefore, "withdraw projection");
        assertEq(wrapper.maxRedeem(address(this)), maxRedeemBefore, "redeem projection");
    }

    function test_WithdrawAndRedeemAtLiquidityLimits() external {
        usdc.mint(address(this), 1_000e6);
        wrapper.deposit(1_000e6, address(this));
        morpho.setBorrowAssets(params, 800e6);
        uint256 maxAssets = wrapper.maxWithdraw(address(this));
        vm.expectRevert("insufficient liquidity");
        wrapper.withdraw(maxAssets + 1, address(this), address(this));

        uint256 armBalanceBefore = usdc.balanceOf(address(this));
        uint256 sharesBefore = wrapper.balanceOf(address(this));
        uint256 burnedShares = wrapper.withdraw(maxAssets, address(this), address(this));
        assertEq(usdc.balanceOf(address(this)), armBalanceBefore + maxAssets, "USDC received by ARM");
        assertEq(usdc.balanceOf(address(wrapper)), 0, "wrapper holds no withdrawn USDC");
        assertGt(burnedShares, 0, "withdrawal burns shares");
        assertEq(
            burnedShares, sharesBefore - wrapper.balanceOf(address(this)), "returned shares match position decrease"
        );
        assertEq(wrapper.maxWithdraw(address(this)), 0);

        morpho.setBorrowAssets(params, 600e6);
        uint256 maxShares = wrapper.maxRedeem(address(this));
        wrapper.redeem(maxShares, address(this), address(this));
        assertEq(wrapper.maxWithdraw(address(this)), 0);
    }

    function test_MaxWithdrawLimitedByMarketLiquidity() external {
        usdc.mint(address(this), 1_000e6);
        wrapper.deposit(1_000e6, address(this));
        morpho.setBorrowAssets(params, 800e6);

        assertApproxEqAbs(wrapper.maxWithdraw(address(this)), 200e6, 1);
        assertLt(wrapper.maxRedeem(address(this)), wrapper.balanceOf(address(this)));
    }

    function test_MaxWithdrawAndMaxRedeemAreLimitedToARMPosition() external {
        usdc.mint(address(this), 1_000e6);
        uint256 shares = wrapper.deposit(1_000e6, address(this));

        address otherSupplier = makeAddr("other supplier");
        usdc.mint(otherSupplier, 2_000e6);
        vm.startPrank(otherSupplier);
        usdc.approve(address(morpho), 2_000e6);
        morpho.supply(params, 2_000e6, 0, otherSupplier, "");
        vm.stopPrank();

        assertEq(wrapper.maxWithdraw(address(this)), 1_000e6, "assets capped at ARM position");
        assertEq(wrapper.maxRedeem(address(this)), shares, "shares capped at ARM position");
        assertEq(wrapper.maxWithdraw(otherSupplier), 0, "non-ARM has no withdrawable assets");
        assertEq(wrapper.maxRedeem(otherSupplier), 0, "non-ARM has no redeemable shares");
    }

    function test_RevertWhen_DepositCallerOrReceiverIsNotARM() external {
        usdc.mint(address(this), 1e6);

        vm.prank(attacker);
        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.deposit(1e6, address(this));

        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.deposit(1e6, attacker);
    }

    function test_RevertWhen_WithdrawCallerReceiverOrOwnerIsNotARM() external {
        usdc.mint(address(this), 1e6);
        wrapper.deposit(1e6, address(this));

        vm.prank(attacker);
        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.withdraw(1e6, address(this), address(this));

        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.withdraw(1e6, attacker, address(this));

        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.withdraw(1e6, address(this), attacker);
    }

    function test_RevertWhen_RedeemCallerReceiverOrOwnerIsNotARM() external {
        usdc.mint(address(this), 1e6);
        uint256 shares = wrapper.deposit(1e6, address(this));

        vm.prank(attacker);
        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.redeem(shares, address(this), address(this));

        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.redeem(shares, attacker, address(this));

        vm.expectRevert(MorphoBlueMarket.OnlyARM.selector);
        wrapper.redeem(shares, address(this), attacker);
    }

    function test_CollectRewardsRoutesAssetToArmAndOtherTokensToHarvester() external {
        MockERC20 rewardToken = new MockERC20("Reward", "RWD", 18);
        usdc.mint(address(wrapper), 100e6);
        rewardToken.mint(address(wrapper), 2 ether);

        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(rewardToken);

        vm.prank(harvester);
        uint256[] memory amounts = wrapper.collectRewards(tokens);

        assertEq(amounts[0], 100e6);
        assertEq(amounts[1], 2 ether);
        assertEq(usdc.balanceOf(address(this)), 100e6, "USDC returned to ARM");
        assertEq(rewardToken.balanceOf(harvester), 2 ether, "other reward sent to harvester");
        assertEq(usdc.balanceOf(address(wrapper)), 0);
        assertEq(rewardToken.balanceOf(address(wrapper)), 0);
    }

    function test_AnyCallerCollectsRewardsToArmAndHarvester() external {
        MockERC20 rewardToken = new MockERC20("Reward", "RWD", 18);
        usdc.mint(address(wrapper), 100e6);
        rewardToken.mint(address(wrapper), 2 ether);

        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(rewardToken);

        vm.prank(attacker);
        wrapper.collectRewards(tokens);

        assertEq(usdc.balanceOf(address(this)), 100e6, "USDC returned to ARM");
        assertEq(rewardToken.balanceOf(harvester), 2 ether, "other reward sent to harvester");
        assertEq(usdc.balanceOf(attacker), 0, "caller receives no USDC");
        assertEq(rewardToken.balanceOf(attacker), 0, "caller receives no reward");
    }

    function test_RevertWhen_TransferTokensRecipientInvalid() external {
        vm.prank(governor);
        vm.expectRevert(MorphoBlueMarket.InvalidRecipient.selector);
        wrapper.transferTokens(address(usdc), attacker, 1);
    }

    function test_MerkleClaimForwardsWrapperAndClaimData() external {
        _assertMerkleClaimUsesDistributor(distributor);
    }

    function test_SetHarvesterUpdatesRewardRecipient() external {
        address newHarvester = makeAddr("new harvester");
        MockERC20 rewardToken = new MockERC20("Reward", "RWD", 18);
        rewardToken.mint(address(wrapper), 2 ether);
        address[] memory tokens = new address[](1);
        tokens[0] = address(rewardToken);

        vm.prank(governor);
        wrapper.setHarvester(newHarvester);
        assertEq(wrapper.harvester(), newHarvester);

        vm.prank(harvester);
        wrapper.collectRewards(tokens);
        assertEq(rewardToken.balanceOf(newHarvester), 2 ether);
        assertEq(rewardToken.balanceOf(harvester), 0);
        assertEq(rewardToken.balanceOf(address(wrapper)), 0);
    }

    function test_RevertWhen_NonOwnerSetsHarvester() external {
        vm.prank(attacker);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        wrapper.setHarvester(attacker);
        assertEq(wrapper.harvester(), harvester);
    }

    function test_RevertWhen_SettingZeroHarvester() external {
        vm.prank(governor);
        vm.expectRevert(MorphoBlueMarket.InvalidHarvester.selector);
        wrapper.setHarvester(address(0));
        assertEq(wrapper.harvester(), harvester);
    }

    function test_SetMerkleDistributorUpdatesClaimTarget() external {
        address newDistributor = makeAddr("new distributor");
        vm.prank(governor);
        wrapper.setMerkleDistributor(newDistributor);
        assertEq(address(wrapper.merkleDistributor()), newDistributor);
        _assertMerkleClaimUsesDistributor(newDistributor);
    }

    function test_RevertWhen_NonOwnerSetsMerkleDistributor() external {
        vm.prank(attacker);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        wrapper.setMerkleDistributor(attacker);
        assertEq(address(wrapper.merkleDistributor()), distributor);
    }

    function test_RevertWhen_SettingZeroMerkleDistributor() external {
        vm.prank(governor);
        vm.expectRevert(MorphoBlueMarket.InvalidMerkleDistributor.selector);
        wrapper.setMerkleDistributor(address(0));
        assertEq(address(wrapper.merkleDistributor()), distributor);
    }

    function test_TransferTokensToOwner() external {
        usdc.mint(address(wrapper), 100e6);

        vm.prank(governor);
        wrapper.transferTokens(address(usdc), governor, 40e6);

        assertEq(usdc.balanceOf(governor), 40e6);
        assertEq(usdc.balanceOf(address(wrapper)), 60e6);
    }

    function test_TransferTokensToHarvester() external {
        MockERC20 token = new MockERC20("Recovery", "RCV", 18);
        token.mint(address(wrapper), 3 ether);

        vm.prank(governor);
        wrapper.transferTokens(address(token), harvester, 1 ether);

        assertEq(token.balanceOf(harvester), 1 ether);
        assertEq(token.balanceOf(address(wrapper)), 2 ether);
    }

    function test_TransferTokensZeroAmountSweepsFullBalance() external {
        usdc.mint(address(wrapper), 100e6);

        vm.prank(governor);
        wrapper.transferTokens(address(usdc), governor, 0);

        assertEq(usdc.balanceOf(governor), 100e6);
        assertEq(usdc.balanceOf(address(wrapper)), 0);
    }

    function test_RevertWhen_NonOwnerTransfersTokens() external {
        usdc.mint(address(wrapper), 100e6);

        // An allowed recipient does not grant the harvester permission to recover tokens.
        vm.prank(harvester);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        wrapper.transferTokens(address(usdc), harvester, 0);

        assertEq(usdc.balanceOf(harvester), 0);
        assertEq(usdc.balanceOf(address(wrapper)), 100e6);
    }

    function test_RevertWhen_ConstructingWithZeroARM() external {
        vm.expectRevert(MorphoBlueMarket.InvalidARM.selector);
        new MorphoBlueMarket(address(morpho), address(0), params);
    }

    function test_RevertWhen_NonOwnerInitializes() external {
        MorphoBlueMarket uninitialized = _deployUninitializedWrapper();

        vm.prank(attacker);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        uninitialized.initialize(harvester, distributor);

        // Prove the authorization check was exercised before any successful initialization.
        vm.prank(governor);
        uninitialized.initialize(harvester, distributor);
        assertEq(uninitialized.harvester(), harvester);
        assertEq(address(uninitialized.merkleDistributor()), distributor);
    }

    function test_RevertWhen_InitializingWithZeroHarvester() external {
        MorphoBlueMarket uninitialized = _deployUninitializedWrapper();
        vm.prank(governor);
        vm.expectRevert(MorphoBlueMarket.InvalidHarvester.selector);
        uninitialized.initialize(address(0), distributor);
    }

    function test_RevertWhen_InitializingWithZeroMerkleDistributor() external {
        MorphoBlueMarket uninitialized = _deployUninitializedWrapper();
        vm.prank(governor);
        vm.expectRevert(MorphoBlueMarket.InvalidMerkleDistributor.selector);
        uninitialized.initialize(harvester, address(0));
    }

    function _assertMerkleClaimUsesDistributor(address expectedDistributor) internal {
        address[] memory users = new address[](1);
        users[0] = address(wrapper);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 123e6;
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = new bytes32[](2);
        proofs[0][0] = keccak256("first proof node");
        proofs[0][1] = keccak256("second proof node");
        bytes memory claimData = abi.encodeCall(IDistributor.claim, (users, tokens, amounts, proofs));

        vm.etch(expectedDistributor, hex"00");
        vm.mockCall(expectedDistributor, claimData, "");
        vm.expectCall(expectedDistributor, claimData);

        // Anyone can submit the proof, but the beneficiary must remain the wrapper.
        vm.prank(attacker);
        wrapper.merkleClaim(address(usdc), amounts[0], proofs[0]);
    }

    function _deployUninitializedWrapper() internal returns (MorphoBlueMarket) {
        MorphoBlueMarket implementation = new MorphoBlueMarket(address(morpho), address(this), params);
        Proxy proxy = new Proxy();
        proxy.initialize(address(implementation), governor, "");
        return MorphoBlueMarket(address(proxy));
    }

    function test_RevertWhen_InitializingUnknownMarket() external {
        MorphoMarketParams memory unknownParams = params;
        unknownParams.collateralToken = makeAddr("unknown collateral");

        vm.expectRevert(MorphoBlueMarket.InvalidMarket.selector);
        new MorphoBlueMarket(address(morpho), address(this), unknownParams);
    }

    function _deployWrapper(MorphoMarketParams memory marketParams) internal returns (MorphoBlueMarket deployed) {
        MorphoBlueMarket implementation = new MorphoBlueMarket(address(morpho), address(this), marketParams);
        Proxy proxy = new Proxy();
        proxy.initialize(
            address(implementation), governor, abi.encodeCall(MorphoBlueMarket.initialize, (harvester, distributor))
        );
        return MorphoBlueMarket(address(proxy));
    }
}
