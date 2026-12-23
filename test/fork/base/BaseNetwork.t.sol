// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Foundry
import {Test} from "forge-std/Test.sol";

// Contracts
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Proxy} from "contracts/Proxy.sol";
import {Base, Mainnet} from "contracts/utils/Addresses.sol";

// Deployment
import {GovHelper, ITimelockController} from "script/deploy/helpers/GovHelper.sol";
import {GovAction, GovProposal} from "script/deploy/helpers/DeploymentTypes.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function isModuleEnabled(address module) external view returns (bool);
}

interface IOTokenVault {
    function asset() external view returns (address);
    function governor() external view returns (address);
    function strategistAddr() external view returns (address);
}

interface IOToken {
    function vaultAddress() external view returns (address);
}

interface IBaseFeeBridgeModule {
    function safeContract() external view returns (address);
    function feeSplitter() external view returns (address);
}

/// @notice Checks the addresses in the Base library, and governance through the real Base timelock.
contract Fork_Base_Network_Test is Test {
    /// @notice BaseFeeBridgeModule deployed by origin-dollar.
    address internal constant FEE_BRIDGE_MODULE = 0x18f570c4CFC5cF1ED8B19c6876cDA4b9582e4f73;

    ITimelockController internal timelock = ITimelockController(Base.TIMELOCK);

    function setUp() public {
        require(vm.envExists("BASE_URL"), "BASE_URL not set");

        if (vm.envExists("FORK_BLOCK_NUMBER_BASE")) {
            vm.createSelectFork("base", vm.envUint("FORK_BLOCK_NUMBER_BASE"));
        } else {
            vm.createSelectFork("base");
        }
    }

    //////////////////////////////////////////////////////
    /// --- ADDRESSES
    //////////////////////////////////////////////////////
    function test_multisigs() public view {
        assertEq(ISafe(Base.MULTISIG_2_OF_8).getThreshold(), 2, "2/8 threshold");
        assertEq(ISafe(Base.MULTISIG_2_OF_8).getOwners().length, 8, "2/8 owners");
        assertEq(ISafe(Base.MULTISIG_5_OF_8).getThreshold(), 5, "5/8 threshold");
        assertEq(ISafe(Base.MULTISIG_5_OF_8).getOwners().length, 8, "5/8 owners");
    }

    function test_timelockRoles() public view {
        assertTrue(timelock.hasRole(keccak256("PROPOSER_ROLE"), Base.MULTISIG_5_OF_8), "Proposer");
        assertTrue(timelock.hasRole(keccak256("EXECUTOR_ROLE"), Base.MULTISIG_5_OF_8), "Executor");
        assertGt(timelock.getMinDelay(), 0, "No delay");
    }

    function test_originContracts() public view {
        IOTokenVault vault = IOTokenVault(Base.OETHB_VAULT);
        assertEq(vault.asset(), Base.WETH, "Vault asset");
        assertEq(vault.governor(), Base.TIMELOCK, "Vault governor");
        assertEq(vault.strategistAddr(), Base.MULTISIG_2_OF_8, "Vault strategist");
        assertEq(IOToken(Base.OETHB).vaultAddress(), Base.OETHB_VAULT, "OETHb vault");
        assertEq(IERC4626(Base.WOETHB).asset(), Base.OETHB, "wOETHb asset");
    }

    /// @notice Fees sent to BUYBACK_OPERATOR are bridged to the FeeSplitter, which is not on Base.
    function test_feeRoute() public view {
        assertEq(Mainnet.FEE_SPLITTER.code.length, 0, "FeeSplitter exists on Base");
        assertTrue(ISafe(Base.BUYBACK_OPERATOR).isModuleEnabled(FEE_BRIDGE_MODULE), "Module not enabled");
        assertEq(IBaseFeeBridgeModule(FEE_BRIDGE_MODULE).safeContract(), Base.BUYBACK_OPERATOR, "Module Safe");
        assertEq(IBaseFeeBridgeModule(FEE_BRIDGE_MODULE).feeSplitter(), Mainnet.FEE_SPLITTER, "Module destination");
    }

    //////////////////////////////////////////////////////
    /// --- GOVERNANCE
    //////////////////////////////////////////////////////
    function test_operationId_matchesTimelock() public {
        (GovProposal memory proposal,) = _upgradeProposal();
        (address[] memory targets, uint256[] memory values,,, bytes[] memory calldatas) = GovHelper.getParams(proposal);

        assertEq(
            GovHelper.operationId(proposal),
            timelock.hashOperationBatch(targets, values, calldatas, bytes32(0), keccak256(bytes(proposal.description))),
            "Operation ID"
        );
    }

    function test_simulate_upgradesTimelockOwnedProxy() public {
        (GovProposal memory proposal, Proxy proxy) = _upgradeProposal();
        address newImplementation = abi.decode(proposal.actions[0].data, (address));
        assertNotEq(proxy.implementation(), newImplementation, "Already upgraded");

        GovHelper.simulate(false, proposal);

        assertEq(proxy.implementation(), newImplementation, "Not upgraded");
        assertTrue(timelock.isOperationDone(GovHelper.operationId(proposal)), "Not executed");

        // Running it again must not schedule a second operation
        GovHelper.simulate(false, proposal);
    }

    function test_simulate_executesScheduledOperation() public {
        (GovProposal memory proposal, Proxy proxy) = _upgradeProposal();
        bytes memory data = GovHelper.getScheduleCalldata(proposal, timelock.getMinDelay());
        vm.prank(Base.MULTISIG_5_OF_8);
        (bool success,) = Base.TIMELOCK.call(data);
        assertTrue(success, "Schedule failed");

        GovHelper.simulate(false, proposal);

        assertEq(proxy.implementation(), abi.decode(proposal.actions[0].data, (address)), "Not upgraded");
    }

    /// @notice Builds the upgrade of a new proxy owned by the timelock.
    /// @return proposal The upgrade proposal
    /// @return proxy The proxy to upgrade
    function _upgradeProposal() internal returns (GovProposal memory proposal, Proxy proxy) {
        proxy = new Proxy();
        proxy.initialize(address(new Proxy()), Base.TIMELOCK, "");

        proposal.description = "Test upgrade";
        proposal.actions = new GovAction[](1);
        proposal.actions[0] = GovAction({
            target: address(proxy), value: 0, fullsig: "upgradeTo(address)", data: abi.encode(address(new Proxy()))
        });
    }
}
