// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {Test} from "forge-std/Test.sol";
import {GovHelper, IGovernance} from "script/deploy/helpers/GovHelper.sol";
import {GovAction, GovProposal} from "script/deploy/helpers/DeploymentTypes.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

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
