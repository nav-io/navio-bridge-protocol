// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title NbpMerkle
/// @notice Domain-separated binary Merkle tree, byte-for-byte identical to the
/// navio-core C++ implementation (`src/blsct/bridge/merkle.cpp`) and the Python
/// tooling (IMPLEMENTATION.md §3.4):
///
///   leaf  = SHA256(0x00 ‖ leaf_bytes)
///   inner = SHA256(0x01 ‖ left ‖ right)
///   an odd node is promoted unhashed to the next level
///   empty tree root = SHA256(0x02)
///
/// The proof carries one direction byte per step: 0x00 = sibling on the right,
/// 0x01 = sibling on the left (an odd, promoted node contributes no step).
library NbpMerkle {
    function leafHash(bytes memory leaf) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(bytes1(0x00), leaf));
    }

    function innerHash(bytes32 l, bytes32 r) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(bytes1(0x01), l, r));
    }

    function emptyRoot() internal pure returns (bytes32) {
        return sha256(abi.encodePacked(bytes1(0x02)));
    }

    /// @notice Verify that `leaf` is included under `root` at the position
    /// described by (siblings, directions).
    function verify(
        bytes32 root,
        bytes memory leaf,
        bytes32[] memory siblings,
        uint8[] memory directions
    ) internal pure returns (bool) {
        if (siblings.length != directions.length) return false;
        bytes32 acc = leafHash(leaf);
        for (uint256 i = 0; i < siblings.length; i++) {
            if (directions[i] == 0x00) {
                acc = innerHash(acc, siblings[i]);
            } else if (directions[i] == 0x01) {
                acc = innerHash(siblings[i], acc);
            } else {
                return false;
            }
        }
        return acc == root;
    }
}
