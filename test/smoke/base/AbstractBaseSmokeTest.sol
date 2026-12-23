// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {AbstractSmokeTest} from "test/smoke/AbstractSmokeTest.sol";

/// @notice Parent of the smoke tests that run on a Base fork.
abstract contract AbstractBaseSmokeTest is AbstractSmokeTest {
    /// @notice Forks Base at FORK_BLOCK_NUMBER_BASE if set, otherwise at the latest block.
    function _createFork() internal override {
        _createForkFrom("BASE_URL", "FORK_BLOCK_NUMBER_BASE");
    }
}
