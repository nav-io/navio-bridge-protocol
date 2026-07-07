// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title BLS
/// @notice BLS12-381 verification over the EIP-2537 precompiles (live since
/// Prague). Orientation matches navio-core: guardian public keys are G1
/// (min-pk), signatures are G2. The committee aggregate key is the point-sum
/// of the signers' G1 keys (sound against rogue keys because each guardian's
/// proof of possession is checked at registration on Navio), so a checkpoint
/// verifies with a single pairing check:
///
///     e(pkAgg, H(m)) == e(g1, sig)   <=>   e(pkAgg, H(m)) * e(-g1, sig) == 1
///
/// Points use the EIP-2537 encoding: an Fp element is 64 bytes (16 zero bytes
/// ‖ 48-byte big-endian value); G1 is 128 bytes, G2 is 256 bytes (c0 ‖ c1 per
/// Fp2, i.e. real part first).
library BLS {
    // Precompile addresses (EIP-2537).
    address internal constant G1ADD = address(0x0b);
    address internal constant G2ADD = address(0x0d);
    address internal constant PAIRING = address(0x0f);
    address internal constant MAP_FP2_TO_G2 = address(0x11);
    address internal constant MODEXP = address(0x05);

    // Base field prime p.
    bytes internal constant P =
        hex"000000000000000000000000000000001a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab";

    /// @dev G1 generator in EIP-2537 encoding (128 bytes).
    function g1Generator() internal pure returns (bytes memory) {
        return
            hex"0000000000000000000000000000000017f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb0000000000000000000000000000000008b3f481e3aaa0f1a09e30ed741d8ae4fcf5e095d5d00af600db18cb2c04b3edd03cc744a2888ae40caa232946c5e7e1";
    }

    /// @dev Negated G1 generator (same x, y' = p - y). Used as the fixed pair
    /// e(-g1, sig) in the verification equation.
    function g1GeneratorNeg() internal pure returns (bytes memory) {
        return
            hex"0000000000000000000000000000000017f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb00000000000000000000000000000000114d1d6855d545a8aa7d76c8cf2e21f267816aef1db507c96655b9d5caac42364e6f38ba0ecb751bad54dcd6b939c2ca";
    }

    /// @notice Add two G1 points (EIP-2537 0x0b). Inputs/outputs are 128 bytes.
    function g1Add(bytes memory a, bytes memory b) internal view returns (bytes memory) {
        (bool ok, bytes memory out) = G1ADD.staticcall(abi.encodePacked(a, b));
        require(ok && out.length == 128, "G1ADD");
        return out;
    }

    /// @notice Add two G2 points (EIP-2537 0x0d). Inputs/outputs are 256 bytes.
    function g2Add(bytes memory a, bytes memory b) internal view returns (bytes memory) {
        (bool ok, bytes memory out) = G2ADD.staticcall(abi.encodePacked(a, b));
        require(ok && out.length == 256, "G2ADD");
        return out;
    }

    /// @notice Map an Fp2 element (128 bytes) to G2 (EIP-2537 0x11, 256 bytes).
    function mapFp2ToG2(bytes memory fp2) internal view returns (bytes memory) {
        (bool ok, bytes memory out) = MAP_FP2_TO_G2.staticcall(fp2);
        require(ok && out.length == 256, "MAP_FP2");
        return out;
    }

    /// @notice Pairing check over `pairs` (each 384 bytes: G1 ‖ G2). Returns
    /// true iff the product of pairings is 1 (EIP-2537 0x0f).
    function pairingCheck(bytes memory pairs) internal view returns (bool) {
        (bool ok, bytes memory out) = PAIRING.staticcall(pairs);
        require(ok && out.length == 32, "PAIRING");
        return abi.decode(out, (uint256)) == 1;
    }

    /// @dev Reduce a 64-byte big-endian integer mod p via the modexp
    /// precompile (x^1 mod p), returning the 64-byte EIP-2537 Fp encoding.
    function _reduceModP(bytes memory x64) private view returns (bytes memory) {
        // modexp input: len(base)=64, len(exp)=1, len(mod)=64, base, exp=0x01, mod=p(48-byte core).
        bytes memory pCore = new bytes(48);
        bytes memory p = P;
        for (uint256 i = 0; i < 48; i++) pCore[i] = p[16 + i];
        bytes memory input =
            abi.encodePacked(uint256(64), uint256(1), uint256(48), x64, bytes1(0x01), pCore);
        (bool ok, bytes memory out) = MODEXP.staticcall(input);
        require(ok && out.length == 48, "MODEXP");
        return abi.encodePacked(bytes16(0), out); // pad to 64-byte Fp encoding
    }

    /// @dev RFC 9380 expand_message_xmd with SHA-256, producing `lenInBytes`
    /// (here always 256: 2 field elements × Fp2 × 64-byte uniform bytes).
    function _expandMessageXmd(bytes memory message, bytes memory dst)
        private
        pure
        returns (bytes memory)
    {
        require(dst.length <= 255, "dst");
        uint256 lenInBytes = 256;
        uint256 ell = 8; // ceil(256/32)
        bytes memory dstPrime = abi.encodePacked(dst, uint8(dst.length));
        bytes memory zPad = new bytes(64); // r_in_bytes for SHA-256 = 64
        bytes32 b0 =
            sha256(abi.encodePacked(zPad, message, uint16(uint256(lenInBytes)), uint8(0), dstPrime));
        bytes memory out = new bytes(lenInBytes);
        bytes32 bi = sha256(abi.encodePacked(b0, uint8(1), dstPrime));
        for (uint256 i = 0; i < 32; i++) out[i] = bi[i];
        for (uint256 i = 2; i <= ell; i++) {
            bytes32 xored;
            assembly {
                xored := xor(b0, bi)
            }
            bi = sha256(abi.encodePacked(xored, uint8(i), dstPrime));
            uint256 off = (i - 1) * 32;
            for (uint256 j = 0; j < 32 && off + j < lenInBytes; j++) out[off + j] = bi[j];
        }
        return out;
    }

    /// @notice Hash a message to G2 (RFC 9380 BLS12381G2_XMD:SHA-256_SSWU_RO_).
    /// `dst` must equal the domain-separation tag the signer used.
    function hashToG2(bytes memory message, bytes memory dst)
        internal
        view
        returns (bytes memory)
    {
        bytes memory uniform = _expandMessageXmd(message, dst); // 256 bytes = 4 × 64
        // Two Fp2 field elements: u0 = (a0, a1), u1 = (a2, a3).
        bytes memory a0 = _slice64(uniform, 0);
        bytes memory a1 = _slice64(uniform, 64);
        bytes memory a2 = _slice64(uniform, 128);
        bytes memory a3 = _slice64(uniform, 192);
        // EIP-2537 Fp2 encoding is (c0 ‖ c1). map each Fp2 element, then add.
        bytes memory q0 = mapFp2ToG2(abi.encodePacked(a0, a1));
        bytes memory q1 = mapFp2ToG2(abi.encodePacked(a2, a3));
        return g2Add(q0, q1);
    }

    function _slice64(bytes memory src, uint256 off) private view returns (bytes memory) {
        bytes memory chunk = new bytes(64);
        for (uint256 i = 0; i < 64; i++) chunk[i] = src[off + i];
        return _reduceModP(chunk);
    }

    /// @notice Verify an aggregate signature: e(pkAgg, H(m)) == e(g1, sig).
    /// `pkAgg` is 128-byte G1, `sig` is 256-byte G2, `dst` the hash-to-curve
    /// domain-separation tag.
    function verify(bytes memory pkAgg, bytes memory message, bytes memory sig, bytes memory dst)
        internal
        view
        returns (bool)
    {
        bytes memory hm = hashToG2(message, dst);
        // pairs: (pkAgg, H(m)) and (-g1, sig).
        bytes memory pairs = abi.encodePacked(pkAgg, hm, g1GeneratorNeg(), sig);
        return pairingCheck(pairs);
    }
}
