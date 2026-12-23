// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Foundry imports
import {Test} from "forge-std/Test.sol";

import {Resolver} from "script/deploy/helpers/Resolver.sol";
import {DeployManager} from "script/deploy/DeployManager.s.sol";

abstract contract AbstractSmokeTest is Test {
    uint256 internal constant FEE_SCALE = 10000;
    uint256 internal constant DELAY_REQUEST = 30 minutes;

    Resolver internal resolver = Resolver(address(uint160(uint256(keccak256("Resolver")))));

    DeployManager internal deployManager;

    /// @notice Using setUp here instead of a constructor because in case of failing test,
    ///         constructors logs are not printed, while setUp logs are printed.
    function setUp() public virtual {
        _createFork();

        deployManager = new DeployManager();

        // Run deployments
        deployManager.setUp();
        deployManager.run();
    }

    /// @notice Forks the chain under test. Defaults to Ethereum Mainnet.
    function _createFork() internal virtual {
        _createForkFrom("MAINNET_URL", "FORK_BLOCK_NUMBER_MAINNET");
    }

    /// @notice Forks at the block set in the environment, or at the latest block if it is not set.
    /// @param urlVar Environment variable with the RPC URL
    /// @param blockVar Environment variable with the block number
    function _createForkFrom(string memory urlVar, string memory blockVar) internal {
        require(vm.envExists(urlVar), string.concat(urlVar, " not set"));

        if (vm.envExists(blockVar)) {
            vm.createSelectFork(vm.envString(urlVar), vm.envUint(blockVar));
        } else {
            vm.createSelectFork(vm.envString(urlVar));
        }
    }
}
