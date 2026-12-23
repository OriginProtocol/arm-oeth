// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {GovHelper, IGovernance, ITimelockController} from "script/deploy/helpers/GovHelper.sol";
import {GovAction, GovProposal} from "script/deploy/helpers/DeploymentTypes.sol";
import {Base, Mainnet} from "contracts/utils/Addresses.sol";

contract GovHelperHarness {
    function simulate(GovProposal memory proposal) external {
        GovHelper.simulate(false, proposal);
    }
}

contract GovHelperTest is Test {
    GovHelperHarness internal harness;
    GovProposal internal proposal;

    function setUp() public {
        vm.chainId(1);
        harness = new GovHelperHarness();
        proposal.description = "Test governance action";
        proposal.actions
            .push(
                GovAction({
                    target: address(0x1234), value: 0, fullsig: "setValue(uint256)", data: abi.encode(uint256(42))
                })
            );
    }

    function test_simulate_defeatedProposalResubmitsSameActions() public {
        GovProposal memory input = proposal;
        uint256 originalId = GovHelper.id(input);
        bytes memory originalEncoding = abi.encode(input);
        _mockExistingProposal(originalId, IGovernance.ProposalState.Defeated);

        GovProposal memory replacement = proposal;
        replacement.description = string.concat(replacement.description, " (fork simulation)");
        _expectReplacementExecution(replacement);

        GovHelper.simulate(false, input);

        // An internal call must preserve the caller's memory struct as well as its ID.
        assertEq(abi.encode(input), originalEncoding, "Input proposal changed");
        assertEq(GovHelper.id(input), originalId, "Input proposal ID changed");
    }

    function test_simulate_previouslyDefeatedReplacementGetsAnotherId() public {
        _mockExistingProposal(GovHelper.id(proposal), IGovernance.ProposalState.Defeated);
        GovProposal memory replacement = proposal;
        replacement.description = string.concat(replacement.description, " (fork simulation)");
        _mockExistingProposal(GovHelper.id(replacement), IGovernance.ProposalState.Defeated);

        replacement.description = string.concat(replacement.description, " (fork simulation)");
        _expectReplacementExecution(replacement);

        harness.simulate(proposal);
    }

    function test_simulate_executedProposalIsNotResubmitted() public {
        _mockExistingProposal(GovHelper.id(proposal), IGovernance.ProposalState.Executed);
        vm.expectCall(
            Mainnet.GOVERNANCE,
            abi.encodePacked(bytes4(keccak256("propose(address[],uint256[],string[],bytes[],string)"))),
            0
        );

        harness.simulate(proposal);
    }

    function test_simulate_activeProposalAlreadyVotedIsNotVotedAgain() public {
        uint256 proposalId = GovHelper.id(proposal);
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.proposalSnapshot, (proposalId)), abi.encode(uint256(1))
        );
        // state() is read for the defeated check, then before voting, queuing, executing and the final check.
        bytes[] memory states = new bytes[](5);
        states[0] = abi.encode(IGovernance.ProposalState.Active);
        states[1] = abi.encode(IGovernance.ProposalState.Active);
        states[2] = abi.encode(IGovernance.ProposalState.Succeeded);
        states[3] = abi.encode(IGovernance.ProposalState.Queued);
        states[4] = abi.encode(IGovernance.ProposalState.Executed);
        vm.mockCalls(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.state, (proposalId)), states);

        // The multisig voted on-chain before the fork block: a second vote would revert.
        vm.mockCall(
            Mainnet.GOVERNANCE,
            abi.encodeCall(IGovernance.hasVoted, (proposalId, Mainnet.MULTISIG_5_OF_8)),
            abi.encode(true)
        );
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.castVote, (proposalId, 1)), 0);
        vm.mockCall(
            Mainnet.GOVERNANCE,
            abi.encodeCall(IGovernance.proposalDeadline, (proposalId)),
            abi.encode(block.number + 100)
        );
        vm.mockCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.queue, (proposalId)), "");
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.queue, (proposalId)), 1);
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.proposalEta, (proposalId)), abi.encode(block.timestamp)
        );
        vm.mockCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.execute, (proposalId)), "");
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.execute, (proposalId)), 1);

        harness.simulate(proposal);
    }

    function test_simulate_canceledProposalStillReverts() public {
        _mockExistingProposal(GovHelper.id(proposal), IGovernance.ProposalState.Canceled);

        vm.expectRevert("Unexpected proposal state");
        harness.simulate(proposal);
    }

    function test_governanceId_dependsOnChain() public {
        assertEq(GovHelper.governanceId(proposal), GovHelper.id(proposal), "Mainnet");

        vm.chainId(8453);
        assertEq(GovHelper.governanceId(proposal), uint256(GovHelper.operationId(proposal)), "Base");
    }

    function test_simulate_unsupportedChainReverts() public {
        vm.chainId(146);

        vm.expectRevert("Unsupported governance chain");
        harness.simulate(proposal);
    }

    function test_simulate_timelockSchedulesThenExecutes() public {
        _mockTimelock({scheduled: false, ready: false, done: false});
        bytes memory scheduleData = GovHelper.getScheduleCalldata(proposal, 2 days);
        vm.mockCall(Base.TIMELOCK, scheduleData, "");
        _mockTimelockExecution();

        vm.expectCall(Base.TIMELOCK, scheduleData, 1);
        vm.expectCall(Base.TIMELOCK, GovHelper.getExecuteCalldata(proposal), 1);
        harness.simulate(proposal);
        assertGt(vm.getBlockTimestamp(), 2 days, "Delay not waited for");
    }

    function test_simulate_timelockScheduledOperationIsNotScheduledAgain() public {
        _mockTimelock({scheduled: true, ready: true, done: false});
        _mockTimelockExecution();
        uint256 timestamp = vm.getBlockTimestamp();

        vm.expectCall(Base.TIMELOCK, abi.encodeWithSelector(ITimelockController.scheduleBatch.selector), 0);
        vm.expectCall(Base.TIMELOCK, GovHelper.getExecuteCalldata(proposal), 1);
        harness.simulate(proposal);
        assertEq(vm.getBlockTimestamp(), timestamp, "Clock moved for a ready operation");
    }

    function test_simulate_timelockExecutedOperationIsSkipped() public {
        _mockTimelock({scheduled: true, ready: false, done: true});

        vm.expectCall(Base.TIMELOCK, abi.encodeWithSelector(ITimelockController.scheduleBatch.selector), 0);
        vm.expectCall(Base.TIMELOCK, abi.encodeWithSelector(ITimelockController.executeBatch.selector), 0);
        harness.simulate(proposal);
    }

    /// @notice Switches to Base and mocks the state of the operation on the timelock.
    function _mockTimelock(bool scheduled, bool ready, bool done) internal {
        vm.chainId(8453);
        bytes32 id = GovHelper.operationId(proposal);
        vm.mockCall(Base.TIMELOCK, abi.encodeCall(ITimelockController.isOperation, (id)), abi.encode(scheduled));
        vm.mockCall(Base.TIMELOCK, abi.encodeCall(ITimelockController.isOperationReady, (id)), abi.encode(ready));
        vm.mockCall(Base.TIMELOCK, abi.encodeCall(ITimelockController.isOperationDone, (id)), abi.encode(done));
        vm.mockCall(Base.TIMELOCK, abi.encodeCall(ITimelockController.getMinDelay, ()), abi.encode(2 days));
        vm.mockCall(
            Base.TIMELOCK,
            abi.encodeCall(ITimelockController.getTimestamp, (id)),
            abi.encode(vm.getBlockTimestamp() + 2 days)
        );
    }

    /// @notice Mocks the execution: the operation is not done before it, and done after it.
    function _mockTimelockExecution() internal {
        vm.mockCall(Base.TIMELOCK, GovHelper.getExecuteCalldata(proposal), "");
        bytes[] memory done = new bytes[](2);
        done[0] = abi.encode(false);
        done[1] = abi.encode(true);
        vm.mockCalls(
            Base.TIMELOCK, abi.encodeCall(ITimelockController.isOperationDone, (GovHelper.operationId(proposal))), done
        );
    }

    function _mockExistingProposal(uint256 proposalId, IGovernance.ProposalState state) internal {
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.proposalSnapshot, (proposalId)), abi.encode(uint256(1))
        );
        vm.mockCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.state, (proposalId)), abi.encode(state));
    }

    function _expectReplacementExecution(GovProposal memory replacement) internal {
        uint256 replacementId = GovHelper.id(replacement);
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.proposalSnapshot, (replacementId)), abi.encode(uint256(0))
        );
        bytes memory proposeData = GovHelper.getProposeCalldata(replacement);
        vm.mockCall(Mainnet.GOVERNANCE, proposeData, abi.encode(replacementId));
        vm.expectCall(Mainnet.GOVERNANCE, proposeData, 1);

        // The resubmitted proposal must proceed through voting, queuing, and execution.
        bytes[] memory states = new bytes[](4);
        states[0] = abi.encode(IGovernance.ProposalState.Active);
        states[1] = abi.encode(IGovernance.ProposalState.Succeeded);
        states[2] = abi.encode(IGovernance.ProposalState.Queued);
        states[3] = abi.encode(IGovernance.ProposalState.Executed);
        vm.mockCalls(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.state, (replacementId)), states);
        vm.mockCall(
            Mainnet.GOVERNANCE,
            abi.encodeCall(IGovernance.hasVoted, (replacementId, Mainnet.MULTISIG_5_OF_8)),
            abi.encode(false)
        );
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.castVote, (replacementId, 1)), abi.encode(uint256(100))
        );
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.castVote, (replacementId, 1)), 1);
        vm.mockCall(
            Mainnet.GOVERNANCE,
            abi.encodeCall(IGovernance.proposalDeadline, (replacementId)),
            abi.encode(block.number + 100)
        );
        vm.mockCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.queue, (replacementId)), "");
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.queue, (replacementId)), 1);
        vm.mockCall(
            Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.proposalEta, (replacementId)), abi.encode(block.timestamp)
        );
        vm.mockCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.execute, (replacementId)), "");
        vm.expectCall(Mainnet.GOVERNANCE, abi.encodeCall(IGovernance.execute, (replacementId)), 1);
    }
}
