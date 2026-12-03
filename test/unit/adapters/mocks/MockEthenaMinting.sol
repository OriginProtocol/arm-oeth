// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import {IEthenaMinting} from "contracts/Interfaces.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {MockERC20} from "@solmate/test/utils/mocks/MockERC20.sol";

/// @notice Models Ethena V2's relayer-only redemption, ERC1271 verification, nonce aliases and atomic settlement.
contract MockEthenaMinting is IEthenaMinting {
    address public immutable usde;
    address public immutable relayer;
    mapping(address => mapping(uint64 => bool)) public usedNonces;
    mapping(address => bool) public whitelisted;
    bool public failNonceCheck;
    bool public redeemPaused;
    bool public relayerRevoked;

    constructor(address _usde) {
        usde = _usde;
        relayer = msg.sender;
    }

    function setWhitelisted(address account) external {
        whitelisted[account] = true;
    }

    function removeWhitelisted(address account) external {
        whitelisted[account] = false;
    }

    function setRedeemPaused(bool paused) external {
        redeemPaused = paused;
    }

    function setRelayerRevoked(bool revoked) external {
        relayerRevoked = revoked;
    }

    function setFailNonceCheck(bool fail) external {
        failNonceCheck = fail;
    }

    function hashOrder(Order calldata order) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), order));
    }

    function verifyNonce(address sender, uint128 nonce) public view returns (uint128, uint256, uint256) {
        require(!failNonceCheck, "Minting: unavailable");
        if (nonce == 0 || usedNonces[sender][uint64(nonce)]) revert InvalidNonce();
        return (uint64(nonce) >> 8, 0, 1 << uint8(nonce));
    }

    function redeem(Order calldata order, Signature calldata signature) external {
        require(!redeemPaused, "Minting: redeem paused");
        require(msg.sender == relayer && !relayerRevoked, "Minting: only relayer");
        require(whitelisted[order.benefactor], "Minting: not whitelisted");
        require(order.order_type == OrderType.REDEEM && order.expiry >= block.timestamp, "Minting: invalid order");
        require(signature.signature_type == SignatureType.EIP1271, "Minting: wrong signature type");
        require(
            IERC1271(order.benefactor).isValidSignature(hashOrder(order), signature.signature_bytes)
                == IERC1271.isValidSignature.selector,
            "Minting: invalid signature"
        );
        verifyNonce(order.benefactor, order.nonce);
        usedNonces[order.benefactor][uint64(order.nonce)] = true;
        MockERC20(usde).transferFrom(order.benefactor, address(this), order.usde_amount);
        MockERC20(usde).burn(address(this), order.usde_amount);
        MockERC20(order.collateral_asset).transfer(order.beneficiary, order.collateral_amount);
    }
}
