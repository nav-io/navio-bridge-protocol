// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;
import {Test} from "forge-std/Test.sol";

contract PrecompileTest is Test {
    // EIP-2537 G1ADD at 0x0b: add generator to itself, expect success + 128 bytes.
    function testG1AddPrecompileExists() public {
        // G1 generator, EIP-2537 encoding (2 x 64-byte fields).
        bytes memory g1 = hex"0000000000000000000000000000000017f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb0000000000000000000000000000000008b3f481e3aaa0f1a09e30ed741d8ae4fcf5e095d5d00af600db18cb2c04b3edd03cc744a2888ae40caa232946c5e7e1";
        bytes memory input = abi.encodePacked(g1, g1);
        (bool ok, bytes memory out) = address(0x0b).staticcall(input);
        assertTrue(ok, "G1ADD precompile missing (need Prague/EIP-2537)");
        assertEq(out.length, 128, "G1ADD output size");
    }
}
