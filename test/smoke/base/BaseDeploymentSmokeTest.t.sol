// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractBaseSmokeTest} from "test/smoke/base/AbstractBaseSmokeTest.sol";

/// @notice Runs every Base deployment script through DeployManager, which setUp() does.
contract Smoke_Base_Deployment_Test is AbstractBaseSmokeTest {
    /// @notice The Base scripts and deployment history were used, and the example was skipped.
    function test_deploymentsRunOnBase() public view {
        assertEq(block.chainid, 8453, "Wrong chain");
        assertEq(
            deployManager.getChainDeploymentFilePath(),
            string.concat(vm.projectRoot(), "/build/deployments-8453.json"),
            "Wrong deployment file"
        );
        assertFalse(resolver.executionExists("000_ExampleBase"), "Example was executed");
    }
}
