// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Foundry
import {Test} from "forge-std/Test.sol";

// Contracts
import {IERC20, IFeeSplitter} from "contracts/Interfaces.sol";
import {Mainnet} from "contracts/utils/Addresses.sol";

interface IFeeSplitterDistribute {
    function previewDistribute(address asset) external view returns (uint256 opsAmount, uint256 buybackAmount);
    function distribute(address[] calldata assets) external;
    function harvester() external view returns (address);
}

/// @notice WETH fees bridged from Base arrive at the FeeSplitter as a plain transfer.
contract Fork_FeeSplitter_Test is Test {
    IFeeSplitterDistribute internal splitter = IFeeSplitterDistribute(Mainnet.FEE_SPLITTER);
    IERC20 internal weth = IERC20(Mainnet.WETH);

    function setUp() public {
        require(vm.envExists("MAINNET_URL"), "MAINNET_URL not set");

        if (vm.envExists("FORK_BLOCK_NUMBER_MAINNET")) {
            vm.createSelectFork("mainnet", vm.envUint("FORK_BLOCK_NUMBER_MAINNET"));
        } else {
            vm.createSelectFork("mainnet");
        }
    }

    function test_distribute_bridgedWETH() public {
        assertTrue(IFeeSplitter(Mainnet.FEE_SPLITTER).isSupported(Mainnet.WETH), "WETH not supported");
        deal(Mainnet.WETH, address(this), 10 ether);
        weth.transfer(address(splitter), 10 ether);

        (, uint256 buybackAmount) = splitter.previewDistribute(Mainnet.WETH);
        uint256 harvesterBefore = weth.balanceOf(splitter.harvester());
        address[] memory assets = new address[](1);
        assets[0] = Mainnet.WETH;

        vm.prank(Mainnet.MULTISIG_2_OF_8);
        splitter.distribute(assets);

        assertGt(buybackAmount, 0, "Nothing for the buyback");
        assertEq(weth.balanceOf(splitter.harvester()) - harvesterBefore, buybackAmount, "Harvester amount");
        assertEq(weth.balanceOf(address(splitter)), 0, "WETH left behind");
    }
}
