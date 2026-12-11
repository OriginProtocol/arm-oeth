// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @notice Reads the current block timestamp through an external call.
/// @dev The handlers read the time after `vm.warp`. Solar treats `block.timestamp` as constant within a
///      function and may serve a value read before the warp; an external call always re-reads it.
///      `vm.getBlockTimestamp()` would do the same but Medusa does not support it.
contract Clock {
    function time() external view returns (uint256) {
        return block.timestamp;
    }
}
