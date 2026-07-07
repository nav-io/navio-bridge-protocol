// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {BLS} from "../src/lib/BLS.sol";
import {NbpMerkle} from "../src/lib/NbpMerkle.sol";

contract BLSTest is Test {
    using stdJson for string;

    function _bls() internal view returns (string memory) {
        return vm.readFile("../vectors/bls.json");
    }

    /// The aggregate signature vector must verify against the on-chain
    /// EIP-2537 pairing path with the matching hash-to-curve DST.
    function testVerifyAggregateVector() public view {
        string memory j = _bls();
        bytes memory pkAgg = j.readBytes(".pk_agg");
        bytes memory sig = j.readBytes(".sig");
        bytes memory message = j.readBytes(".message");
        bytes memory dst = j.readBytes(".dst");
        assertTrue(BLS.verify(pkAgg, message, sig, dst), "aggregate signature must verify");
    }

    /// hashToG2 must reproduce the vector's H(m) exactly (locks the RFC 9380
    /// expand_message_xmd + SSWU path against py_ecc).
    function testHashToG2MatchesVector() public view {
        string memory j = _bls();
        bytes memory message = j.readBytes(".message");
        bytes memory dst = j.readBytes(".dst");
        bytes memory expected = j.readBytes(".hm");
        assertEq(BLS.hashToG2(message, dst), expected, "hashToG2 mismatch");
    }

    /// A tampered message must not verify.
    function testWrongMessageFails() public view {
        string memory j = _bls();
        bytes memory pkAgg = j.readBytes(".pk_agg");
        bytes memory sig = j.readBytes(".sig");
        bytes memory dst = j.readBytes(".dst");
        assertFalse(BLS.verify(pkAgg, hex"deadbeef", sig, dst), "must reject wrong message");
    }
}

contract NbpMerkleTest is Test {
    using stdJson for string;

    function testRootsAndProofsMatchVectors() public view {
        string memory j = vm.readFile("../vectors/merkle.json");
        for (uint256 t = 0; t < 6; t++) {
            string memory base = string.concat("[", vm.toString(t), "]");
            bytes32 root = j.readBytes32(string.concat(base, ".root"));
            uint256 n = j.readUint(string.concat(base, ".n"));
            for (uint256 i = 0; i < n; i++) {
                string memory pbase = string.concat(base, ".proofs[", vm.toString(i), "]");
                bytes memory leaf = j.readBytes(string.concat(pbase, ".leaf"));
                bytes32[] memory sib = j.readBytes32Array(string.concat(pbase, ".siblings"));
                uint256[] memory dirsU = j.readUintArray(string.concat(pbase, ".directions"));
                uint8[] memory dirs = new uint8[](dirsU.length);
                for (uint256 k = 0; k < dirsU.length; k++) dirs[k] = uint8(dirsU[k]);
                assertTrue(NbpMerkle.verify(root, leaf, sib, dirs), "merkle proof must verify");
            }
        }
    }

    function testEmptyRootConstant() public view {
        string memory j = vm.readFile("../vectors/merkle.json");
        assertEq(j.readBytes32("[0].root"), NbpMerkle.emptyRoot());
    }
}
