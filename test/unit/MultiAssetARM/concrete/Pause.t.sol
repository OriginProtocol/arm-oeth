// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test
import {Unit_MultiAssetARM_Shared_Test} from "../Shared.t.sol";

// Contracts
import {AbstractARM} from "contracts/AbstractARM.sol";
import {Ownable} from "contracts/Ownable.sol";

/// @notice Coverage for `pause()` (owner, operator, guardian or adminMultisig), `unpause()`
///         (owner or adminMultisig only) and `setPauseRoles()` (owner only).
///         The downstream `whenNotPaused` reverts on user-facing functions are
///         already covered in the per-function test files (Deposit, ClaimRedeem,
///         RequestRedeem, Swap*). Here we focus on the access control, the
///         `paused` state flip, and the events.
contract Unit_MultiAssetARM_Pause_Test is Unit_MultiAssetARM_Shared_Test {
    /// @dev The 2/8 Guardian multisig: can pause, must never unpause.
    address public guardian = makeAddr("guardian");
    /// @dev The 5/8 Admin multisig: can pause and unpause.
    address public adminMultisig = makeAddr("adminMultisig");

    //////////////////////////////////////////////////////
    /// --- pause
    //////////////////////////////////////////////////////
    function test_Pause_ByOwner() public {
        assertEq(arm.paused(), false, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Paused(governor);

        vm.prank(governor);
        arm.pause();

        assertEq(arm.paused(), true, "paused post");
    }

    function test_Pause_ByOperator() public {
        assertEq(arm.paused(), false, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Paused(operator);

        vm.prank(operator);
        arm.pause();

        assertEq(arm.paused(), true, "paused post");
    }

    function test_Pause_ByGuardian() public {
        assertEq(arm.paused(), false, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Paused(guardian);

        vm.prank(guardian);
        arm.pause();

        assertEq(arm.paused(), true, "paused post");
    }

    function test_Pause_ByAdminMultisig() public {
        assertEq(arm.paused(), false, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Paused(adminMultisig);

        vm.prank(adminMultisig);
        arm.pause();

        assertEq(arm.paused(), true, "paused post");
    }

    function test_Pause_RevertWhen_NotAuthorized() public {
        vm.prank(alice);
        vm.expectRevert(AbstractARM.OnlyPauser.selector);
        arm.pause();
    }

    /// @notice Clearing a role revokes its pause rights.
    function test_Pause_RevertWhen_GuardianCleared() public {
        vm.prank(governor);
        arm.setPauseRoles(address(0), adminMultisig);

        vm.prank(guardian);
        vm.expectRevert(AbstractARM.OnlyPauser.selector);
        arm.pause();
    }

    //////////////////////////////////////////////////////
    /// --- unpause
    //////////////////////////////////////////////////////
    function test_Unpause_ByOwner() public {
        vm.prank(governor);
        arm.pause();
        assertEq(arm.paused(), true, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Unpaused(governor);

        vm.prank(governor);
        arm.unpause();

        assertEq(arm.paused(), false, "paused post");
    }

    function test_Unpause_ByAdminMultisig() public {
        vm.prank(guardian);
        arm.pause();
        assertEq(arm.paused(), true, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Unpaused(adminMultisig);

        vm.prank(adminMultisig);
        arm.unpause();

        assertEq(arm.paused(), false, "paused post");
    }

    function test_Unpause_RevertWhen_Operator() public {
        // The operator is a hot key. It can trip the pause but must never lift it.
        vm.prank(operator);
        arm.pause();

        vm.prank(operator);
        vm.expectRevert(AbstractARM.OnlyUnpauser.selector);
        arm.unpause();

        assertEq(arm.paused(), true, "must stay paused");
    }

    /// @notice The whole point of the split: the 2/8 guardian can pause but cannot re-open the ARM.
    function test_Unpause_RevertWhen_Guardian() public {
        vm.prank(guardian);
        arm.pause();

        vm.prank(guardian);
        vm.expectRevert(AbstractARM.OnlyUnpauser.selector);
        arm.unpause();

        assertEq(arm.paused(), true, "must stay paused");
    }

    function test_Unpause_RevertWhen_NotAuthorized() public {
        vm.prank(governor);
        arm.pause();

        vm.prank(alice);
        vm.expectRevert(AbstractARM.OnlyUnpauser.selector);
        arm.unpause();
    }

    //////////////////////////////////////////////////////
    /// --- setPauseRoles
    //////////////////////////////////////////////////////
    function test_SetPauseRoles_ByOwner() public {
        address newGuardian = makeAddr("newGuardian");
        address newAdminMultisig = makeAddr("newAdminMultisig");

        vm.expectEmit(address(arm));
        emit AbstractARM.GuardianChanged(newGuardian);
        vm.expectEmit(address(arm));
        emit AbstractARM.AdminMultisigChanged(newAdminMultisig);

        vm.prank(governor);
        arm.setPauseRoles(newGuardian, newAdminMultisig);

        assertEq(arm.guardian(), newGuardian, "guardian");
        assertEq(arm.adminMultisig(), newAdminMultisig, "adminMultisig");
    }

    function test_SetPauseRoles_RevertWhen_NotOwner() public {
        vm.prank(alice);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        arm.setPauseRoles(alice, alice);
    }

    /// @notice Neither the operator nor the roles themselves can reassign the roles.
    function test_SetPauseRoles_RevertWhen_Operator() public {
        vm.prank(operator);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        arm.setPauseRoles(alice, alice);

        vm.prank(guardian);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        arm.setPauseRoles(alice, alice);

        vm.prank(adminMultisig);
        vm.expectRevert(Ownable.OnlyOwner.selector);
        arm.setPauseRoles(alice, alice);
    }

    /// @notice Pausing an already-paused ARM is a no-op state-wise but still emits the event.
    function test_Pause_WhenAlreadyPaused() public {
        vm.prank(governor);
        arm.pause();
        assertEq(arm.paused(), true, "paused pre");

        vm.expectEmit(address(arm));
        emit AbstractARM.Paused(operator);

        vm.prank(operator);
        arm.pause();

        assertEq(arm.paused(), true, "still paused");
    }

    //////////////////////////////////////////////////////
    /// --- whenNotPaused gating: deposit / requestRedeem / claimRedeem
    //////////////////////////////////////////////////////
    function test_RevertWhen_Deposit_Because_Paused() public {
        vm.prank(operator);
        arm.pause();

        vm.expectRevert(AbstractARM.ContractPaused.selector);
        vm.prank(alice);
        arm.deposit(DEFAULT_AMOUNT());
    }

    function test_RevertWhen_DepositWithReceiver_Because_Paused() public {
        vm.prank(operator);
        arm.pause();

        vm.expectRevert(AbstractARM.ContractPaused.selector);
        vm.prank(alice);
        arm.deposit(DEFAULT_AMOUNT(), bobby);
    }

    function test_RevertWhen_RequestRedeem_Because_Paused() public {
        // First deposit so alice has shares to redeem.
        vm.prank(alice);
        arm.deposit(DEFAULT_AMOUNT());

        vm.prank(operator);
        arm.pause();

        vm.expectRevert(AbstractARM.ContractPaused.selector);
        vm.prank(alice);
        arm.requestRedeem(DEFAULT_AMOUNT());
    }

    function test_RevertWhen_ClaimRedeem_Because_Paused() public {
        // Alice deposits then requests a full redeem.
        vm.startPrank(alice);
        uint256 shares = arm.deposit(DEFAULT_AMOUNT());
        arm.requestRedeem(shares);
        vm.stopPrank();

        vm.prank(operator);
        arm.pause();

        // Wait for the claim delay so only the pause gate can block the claim.
        vm.warp(vm.getBlockTimestamp() + CLAIM_DELAY);

        uint256 balanceBefore = liquidity.balanceOf(alice);
        vm.expectRevert(AbstractARM.ContractPaused.selector);
        vm.prank(alice);
        arm.claimRedeem(0);
        assertEq(liquidity.balanceOf(alice), balanceBefore, "alice should not claim while paused");
    }

    /// @notice After unpause, deposit and requestRedeem work again.
    function test_DepositAndRedeem_After_Unpause() public {
        vm.prank(operator);
        arm.pause();
        vm.prank(governor);
        arm.unpause();

        vm.prank(alice);
        uint256 shares = arm.deposit(DEFAULT_AMOUNT());
        assertGt(shares, 0, "alice should have received shares");

        vm.prank(alice);
        (uint256 requestId,) = arm.requestRedeem(shares);
        assertEq(requestId, 0, "first request");
    }

    /// @dev Give alice liquidity for the deposit/redeem gating tests. Approvals are set by the shared harness.
    ///      Caps are disabled so deposits are only gated by the pause state under test.
    ///      The guardian and adminMultisig roles are wired here; deployments set them at upgrade time.
    function setUp() public virtual override {
        super.setUp();
        desactiveCapManager();
        deal(address(liquidity), alice, 1_000 * DEFAULT_AMOUNT());

        vm.prank(governor);
        arm.setPauseRoles(guardian, adminMultisig);
    }
}
