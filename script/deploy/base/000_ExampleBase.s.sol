// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Contracts
import {CapManager} from "contracts/CapManager.sol";
import {Base} from "contracts/utils/Addresses.sol";

// Deployment
import {AbstractDeployScript} from "script/deploy/helpers/AbstractDeployScript.s.sol";
import {GovHelper, GovProposal} from "script/deploy/helpers/GovHelper.sol";

/// @title Example Base deployment script
/// @notice Template for a Base deployment with a timelock-governed upgrade. Never executed: skip is true.
///         See `mainnet/000_Example.s.sol` for a tour of every framework feature.
/// @dev What differs from mainnet:
///      - Script names must be unique across all chain folders, not only in this one. Two files with the
///        same name get different artifact paths in `out/`, and DeployManager would not find them.
///      - Governance goes through the timelock: the 5/8 multisig schedules, waits for the delay (2 days),
///        then executes. A real deployment logs both calls.
contract $000_ExampleBase is AbstractDeployScript("000_ExampleBase") {
    using GovHelper for GovProposal;

    /// @notice Skips this example.
    bool public constant override skip = true;

    /// @notice Deploys the new implementation.
    function _execute() internal override {
        CapManager capManagerImpl = new CapManager(resolver.resolve("EXAMPLE_ARM"));
        _recordDeployment("EXAMPLE_ARM_CAP_IMPL", address(capManagerImpl));
    }

    /// @notice Proposes the upgrade to the timelock, which must own the proxy.
    function _buildGovernanceProposal() internal override {
        govProposal.setDescription("Upgrade the example CapManager");
        govProposal.action(
            resolver.resolve("EXAMPLE_ARM_CAP_MAN"),
            "upgradeTo(address)",
            abi.encode(resolver.resolve("EXAMPLE_ARM_CAP_IMPL"))
        );
    }

    /// @notice Checks the result on a fork.
    function _fork() internal view override {
        CapManager capManager = CapManager(resolver.resolve("EXAMPLE_ARM_CAP_MAN"));
        require(capManager.owner() == Base.TIMELOCK, "Unexpected owner");
    }
}
