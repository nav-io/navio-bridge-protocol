#!/usr/bin/env python3
# Copyright (c) 2026 The Navio Core developers
# Distributed under the MIT software license.
"""Generate cross-implementation test vectors shared by the Solidity light
client, the C++ consensus code and the Python tooling.

  * bls.json    — an aggregate BLS12-381 signature (min-pk, basic scheme with
                  a domain-separation tag) that NavioLightClient must accept.
  * merkle.json — NbpMerkle roots/proofs for trees of size 0..5, matching
                  src/blsct/bridge/merkle.cpp.

Run: python3 generate.py
"""
import hashlib
import json
import os

from py_ecc.optimized_bls12_381 import G1, G2, multiply, add, normalize, FQ, FQ2
from py_ecc.bls.hash_to_curve import hash_to_G2

DST = b"NAVIO-NBP-TEST-XMD:SHA-256_SSWU_RO_"
HERE = os.path.dirname(os.path.abspath(__file__))


def fp_bytes(x: int) -> bytes:
    # EIP-2537 Fp element: 16 zero bytes ‖ 48-byte big-endian.
    return b"\x00" * 16 + int(x).to_bytes(48, "big")


def _fq(v) -> int:
    return v.n if hasattr(v, "n") else int(v)


def g1_encode(pt) -> bytes:
    x, y = normalize(pt)
    return fp_bytes(_fq(x)) + fp_bytes(_fq(y))


def g2_encode(pt) -> bytes:
    x, y = normalize(pt)
    # FQ2 coeffs are [c0, c1] (real, imag); EIP-2537 uses c0 ‖ c1.
    return (
        fp_bytes(_fq(x.coeffs[0])) + fp_bytes(_fq(x.coeffs[1]))
        + fp_bytes(_fq(y.coeffs[0])) + fp_bytes(_fq(y.coeffs[1]))
    )


def gen_bls():
    sks = [12345, 67890, 424242]
    pk_agg = None
    sig_agg = None
    message = b"nbp-light-client-checkpoint-vector"
    hm = hash_to_G2(message, DST, hashlib.sha256)
    for sk in sks:
        pk = multiply(G1, sk)
        pk_agg = pk if pk_agg is None else add(pk_agg, pk)
        sig = multiply(hm, sk)
        sig_agg = sig if sig_agg is None else add(sig_agg, sig)
    return {
        "dst": "0x" + DST.hex(),
        "message": "0x" + message.hex(),
        "pk_agg": "0x" + g1_encode(pk_agg).hex(),
        "sig": "0x" + g2_encode(sig_agg).hex(),
        "hm": "0x" + g2_encode(hm).hex(),
    }


# --- NbpMerkle (mirror of src/blsct/bridge/merkle.cpp) ---

def leaf_hash(b: bytes) -> bytes:
    return hashlib.sha256(b"\x00" + b).digest()


def inner_hash(l: bytes, r: bytes) -> bytes:
    return hashlib.sha256(b"\x01" + l + r).digest()


def empty_root() -> bytes:
    return hashlib.sha256(b"\x02").digest()


def merkle_root(leaves):
    if not leaves:
        return empty_root()
    level = [leaf_hash(x) for x in leaves]
    while len(level) > 1:
        nxt = []
        i = 0
        while i + 1 < len(level):
            nxt.append(inner_hash(level[i], level[i + 1]))
            i += 2
        if len(level) % 2 == 1:
            nxt.append(level[-1])
        level = nxt
    return level[0]


def merkle_proof(leaves, index):
    level = [leaf_hash(x) for x in leaves]
    pos = index
    sib, dirs = [], []
    while len(level) > 1:
        if pos % 2 == 0:
            if pos + 1 < len(level):
                sib.append(level[pos + 1]); dirs.append(0)
        else:
            sib.append(level[pos - 1]); dirs.append(1)
        nxt = []
        i = 0
        while i + 1 < len(level):
            nxt.append(inner_hash(level[i], level[i + 1])); i += 2
        if len(level) % 2 == 1:
            nxt.append(level[-1])
        level = nxt
        pos //= 2
    return sib, dirs


def gen_merkle():
    trees = []
    for n in range(0, 6):
        leaves = [f"leaf-{i}".encode() for i in range(n)]
        root = merkle_root(leaves)
        entry = {"n": n, "leaves": ["0x" + x.hex() for x in leaves], "root": "0x" + root.hex(), "proofs": []}
        for i in range(n):
            sib, dirs = merkle_proof(leaves, i)
            entry["proofs"].append({
                "index": i,
                "leaf": "0x" + leaves[i].hex(),
                "siblings": ["0x" + s.hex() for s in sib],
                "directions": dirs,
            })
        trees.append(entry)
    return trees


DST_CKPT = b"NAVIO-NBP-V1-CKPT"


def u64be(x):
    return int(x).to_bytes(8, "big")


def u32be(x):
    return int(x).to_bytes(4, "big")


def committee_leaf(pk_uncompressed: bytes, bond: int) -> bytes:
    return pk_uncompressed + u64be(bond)


def committee_root(members):
    return merkle_root([committee_leaf(pk, bond) for (pk, bond) in members])


def pegout_leaf(txid, token_id, amount, eth_recipient, out_index):
    return txid + token_id + u64be(amount) + bytes.fromhex(eth_recipient[2:]) + u32be(out_index)


def gen_checkpoint():
    """A committee, a 2/3-weight aggregate checkpoint signature, and a peg-out
    tree with a withdrawal proof — the full NavioLightClient + vault path."""
    chain_id = hashlib.sha256(b"nbp-regtest-genesis").digest()
    epochs_per_period = 3

    # 3 guardians, bonds 100/100/100; sign with all 3 (>= 2/3).
    sks = [111, 222, 333]
    bonds = [100, 100, 100]
    members = []
    for sk, bond in zip(sks, bonds):
        pk = multiply(G1, sk)
        members.append((g1_encode(pk), bond))
    # Canonical order: ascending by pk bytes (matches §3.4 / the LC).
    order = sorted(range(len(members)), key=lambda i: members[i][0])
    members = [members[i] for i in order]
    sks = [sks[i] for i in order]

    croot = committee_root(members)

    # One peg-out event; build its tree + proof.
    eth_recipient = "0x" + "bb" * 20
    ev = dict(
        txid=hashlib.sha256(b"burn-tx").digest(),
        token_id=hashlib.sha256(b"nbp/v1/token").digest(),
        amount=20,
        eth_recipient=eth_recipient,
        out_index=0,
    )
    leaves = [pegout_leaf(ev["txid"], ev["token_id"], ev["amount"], ev["eth_recipient"], ev["out_index"])]
    proot = merkle_root(leaves)
    sib, dirs = merkle_proof(leaves, 0)

    # cp_bytes for epoch 2 (period-final: (2+1)%3==0 -> rotates committee).
    epoch, block_hash, height = 2, hashlib.sha256(b"boundary-block").digest(), 14
    cp_bytes = chain_id + u64be(epoch) + block_hash + u64be(height) + croot + proot

    # Aggregate signature over DST_CKPT ‖ cp_bytes.
    msg = DST_CKPT + cp_bytes
    hm = hash_to_G2(msg, DST, hashlib.sha256)
    pk_agg = None
    sig_agg = None
    for sk in sks:
        pk = multiply(G1, sk)
        pk_agg = pk if pk_agg is None else add(pk_agg, pk)
        s = multiply(hm, sk)
        sig_agg = s if sig_agg is None else add(sig_agg, s)

    bitfield = bytes([0b00000111])  # all 3 members set (LSB = member 0)

    return {
        "chain_id": "0x" + chain_id.hex(),
        "dst": "0x" + DST.hex(),
        "epochs_per_period": epochs_per_period,
        "committee": [{"pk": "0x" + pk.hex(), "bond": bond} for (pk, bond) in members],
        "committee_root": "0x" + croot.hex(),
        "checkpoint": {
            "epoch": epoch,
            "block_hash": "0x" + block_hash.hex(),
            "height": height,
            "committee_root": "0x" + croot.hex(),
            "pegout_root": "0x" + proot.hex(),
        },
        "bitfield": "0x" + bitfield.hex(),
        "agg_sig": "0x" + g2_encode(sig_agg).hex(),
        "pegout": {
            "txid": "0x" + ev["txid"].hex(),
            "token_id": "0x" + ev["token_id"].hex(),
            "amount": ev["amount"],
            "eth_recipient": eth_recipient,
            "out_index": ev["out_index"],
            "root": "0x" + proot.hex(),
            "siblings": ["0x" + s.hex() for s in sib],
            "directions": dirs,
        },
    }


def main():
    with open(os.path.join(HERE, "bls.json"), "w") as f:
        json.dump(gen_bls(), f, indent=2)
    with open(os.path.join(HERE, "merkle.json"), "w") as f:
        json.dump(gen_merkle(), f, indent=2)
    with open(os.path.join(HERE, "checkpoint.json"), "w") as f:
        json.dump(gen_checkpoint(), f, indent=2)
    print("wrote bls.json, merkle.json, checkpoint.json")


if __name__ == "__main__":
    main()
