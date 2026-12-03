/// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test
import {Fork_Shared_Test} from "test/fork/EthenaARM/shared/Shared.sol";

// Contracts
import {EthenaARM} from "contracts/EthenaARM.sol";
import {EthenaUnstaker} from "contracts/EthenaUnstaker.sol";

contract Fork_Concrete_EthenaARM_ClaimBaseWithdrawals_Test_ is Fork_Shared_Test {
    uint256 public AMOUNT_IN = 100 ether;

    //////////////////////////////////////////////////////
    /// --- TESTS
    //////////////////////////////////////////////////////
    function test_ClaimBaseWithdrawals_FirstRequest() public requiresEthenaCooldown {
        vm.prank(operator);
        ethenaARM.requestBaseAssetRedeem(address(susde), AMOUNT_IN);

        uint8 unstakerIndex = ethenaAssetAdapter.nextUnstakerIndex() - 1;
        address unstakerAddress = ethenaAssetAdapter.unstakers(unstakerIndex);
        skip(7 days + 1);
        uint256 shares = ethenaAssetAdapter.requestShares(unstakerAddress);

        vm.prank(operator);
        ethenaARM.claimBaseAssetRedeem(address(susde), shares);
    }

    //////////////////////////////////////////////////////
    /// --- REVERT TESTS
    //////////////////////////////////////////////////////
    function test_RevertWhen_ClaimBaseWithdrawals_NoCooldownAmount() public {
        vm.expectRevert("Adapter: redeem exceeds claimable");
        vm.prank(operator);
        ethenaARM.claimBaseAssetRedeem(address(susde), AMOUNT_IN);
    }

    function test_RevertWhen_ClaimBaseWithdrawals_InvalidUnstakerIndex() public {
        address[42] memory emptyUnstakers;
        vm.prank(ethenaARM.owner());
        ethenaAssetAdapter.setUnstakers(emptyUnstakers);

        vm.expectRevert("Adapter: redeem exceeds claimable");
        vm.prank(operator);
        ethenaARM.claimBaseAssetRedeem(address(susde), AMOUNT_IN);
    }

    function test_RevertWhen_ClaimBaseWithdrawals_InvalidUnstaker() public requiresEthenaCooldown {
        vm.prank(operator);
        ethenaARM.requestBaseAssetRedeem(address(susde), AMOUNT_IN);
        address unstaker = ethenaAssetAdapter.unstakers(0);
        skip(7 days + 1);
        vm.expectRevert("Only ARM can request unstake");
        EthenaUnstaker(unstaker).claimUnstake();
    }
}
