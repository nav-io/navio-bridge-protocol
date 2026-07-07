# NBP — Cryptographic Security Arguments

Companion to `DESIGN.md` §13. Paper-level, game-based statements for the
cryptographic components; the combinatorial/protocol layers are mechanized
separately (TLA+ in `spec/bridge/tla`, Lean in `spec/bridge/lean`). Notation:
BLS12-381 groups `(G1, G2, GT)` with pairing `e`, generators `g1, g2`;
`H_i` are independent random oracles obtained from the domain-separation
tags `DST_POP, DST_CKPT, DST_ATT, DST_RES` and the SPP generator seed
`"nbp/spp/v1"`.

## Assumptions

- **co-CDH** in (G1, G2): given `(g1^a, g2^b)` computing `g1^{ab}` is hard.
- **DL / DDH** in G1 (Pedersen hiding/binding, stealth-address privacy).
- **Bulletproofs+**: computational soundness (under DL) and honest-verifier
  zero-knowledge, as inherited from the existing BLSCT implementation
  (`src/blsct/range_proof/bulletproofs_plus/`).
- **SetMemProof**: soundness with a knowledge extractor and special HVZK,
  as used by PoPS consensus today (`src/blsct/set_mem_proof/`).
- Random-oracle model for all `H_i`.

## C1 — Aggregate checkpoint/attestation unforgeability

**Statement.** No PPT adversary controlling any set `C` of registered
guardian keys with `weight(C) < ⅔·W` can produce
`(msg, bitfield, aggSig)` accepted by the checkpoint (resp. attestation)
verifier unless every honest key in `bitfield` produced a signature on
`msg` under the corresponding domain tag.

**Argument.** Registration requires a proof of possession `PoP =
Sign(sk, DST_POP ‖ pk)` (DESIGN.md §4.1). In the ROM, PoP-based aggregate
BLS is secure against rogue-key attacks (Ristenpart–Yilek; Boneh–
Drijvers–Neven treatment): a forger that makes the verifier accept an
aggregate over `Σ_{i∈bitfield} pk_i` without a contribution from honest
`pk*` yields a co-CDH solver by programming `H(DST ‖ msg)` with the
challenge point and simulating all PoPs for adversarial keys via their
extracted secret keys (extractable because the adversary must produce
valid PoPs on registration, each a BLS signature that in the ROM binds a
known `sk`). Domain separation (`DST_CKPT` vs `DST_ATT` vs `DST_RES` vs
`DST_POP`) makes signatures non-transplantable across contexts; epoch and
`chain_id` inside the message prevent cross-epoch/cross-chain replay.

Since quorum acceptance requires `weight(bitfield) ≥ ⅔·W` and
`weight(C) < ⅔·W`, any accepted message carries ≥ 1 honest signature ⇒
honest-behavior constraints (canonical hash only, real deposits only)
apply to every accepted quorum message. This is the hypothesis under
which TLA+ configs `MC_main`/`MC_fraud` and Lean L1/L2 operate.

## C2 — Stake-participation proof (SPP)

Statement of the relation proven at registration (DESIGN.md §4.1):

```
R_SPP = { (StakedSet, B ; {(C_i, open_i)}_{i≤k}) :
          ∀i: C_i ∈ StakedSet ∧ open_i opens C_i = v_i·G + γ_i·H
          ∧ Σ v_i ≥ B }
```

- **Soundness.** From a convincing prover, run the SetMemProof extractor
  per instance to obtain `C_i ∈ StakedSet` and the re-blinded commitment
  openings; the aggregated BP+ extractor yields `Σ v_i − B ≥ 0` (binding
  of Pedersen under DL prevents opening `C_i` to different values). The
  per-instance tags `φ_i = H_spp(C_i)`-style images are deterministic per
  (coin, registration period): duplicate-tag rejection therefore enforces
  distinctness of the underlying coins **within and across registrations
  of the same period** — one staked coin backs at most one guardian
  (Sybil bound: `Σ bonds ≤ Σ eligible stake` per period).
- **Zero knowledge.** Compose the SetMemProof simulator (ring hides which
  member) with the BP+ simulator (hides `v_i, γ_i`). Published values:
  ring description, tags `φ_i`, `B`. Tags are PRF-like images under the
  ROM seed `"nbp/spp/v1" ‖ period`; the PoPS kernel uses a different seed
  (`eta_phi`, `src/blsct/pos/pos.cpp:191`), so linking a registration tag
  to a block-production tag of the same coin contradicts DDH
  (unlinkability of staking activity to guardian identity, goal G3).

Residual leak (accepted): a guardian's *bond* B is public, and B lower-
bounds their stake. This is by design (public committee weight).

## C3 — Peg-in recipient privacy

Game: adversary picks two recipient double-public-keys `dpk_0, dpk_1`,
observes a deposit with `claimCommit = H(dpk_b ‖ r)` and, later, the
claiming transaction; guesses `b`.

- Before the claim: `claimCommit` is a random-oracle commitment with
  high-entropy `r` — hiding is information-theoretic in the ROM.
- The claim reveals `(dpk_b, r)` **inside the mint transaction only**,
  whose outputs are fresh stealth outputs derived via
  `nonce = viewKey·blindingKey` (existing BLSCT derivation,
  `txfactory_global.cpp:104`); under DDH these outputs are unlinkable to
  `dpk_b` for anyone not holding the view key. So the on-chain linkage is
  deposit → mint event, not deposit → spendable coins; post-mint history
  is standard BLSCT-private. What remains public is exactly `(token,
  amount, time)` — the inherent peg-boundary leak stated in DESIGN.md §10.

## C4 — Balance-rule soundness for mint/burn

Mint: consensus requires `Σ C_out = v·G_token + γ_sum·H` where `v` is the
attested public amount, via the existing balance-signature mechanism
(`SignBalance` / `VerifyTxCoreImpl`): the balance key proves knowledge of
`γ_sum` such that the aggregate output commitment minus `v·G_token` lies
in `⟨H⟩`. Under Pedersen binding (DL), no adversary can make hidden
outputs sum to `v' ≠ v`; BP+ range proofs exclude negative-value overflow
wraparound. Burn is the mirror equation on inputs. Hence on-chain
cumulative `minted[token]` and `burned[token]` are sound public
aggregates — the bridge between the crypto layer and the Nat-arithmetic
counters proven solvent in Lean L2.

## C5 — Light-client soundness (Ethereum side)

`NavioLightClient.sol` accepts `(cp, bitfield, aggSig)` iff C1's verifier
accepts with weight ≥ ⅔·W_p against the stored committee root, epochs
strictly increase, and committee rotation follows the signed next-root.
Under C1 + the <⅓-equivocation assumption, every accepted checkpoint is
Navio-canonical (TLA+ `LCSafety`); if the assumption is violated, Lean L1
guarantees ≥ 2q−W of bond is attributably slashable on Navio
(accountable safety, G4). EIP-2537 precompiles implement the pairing
check; gas is O(committee) once per period + O(1) per checkpoint.

## Explicitly out of scope (v1)

- Adaptive corruption during a single epoch (assumed static per epoch).
- Ethereum consensus failures (beacon finality reversion) — the fraud
  window `M` must exceed the deposit-finality depth used by attesters.
- Denial-of-service on the p2p signature-gossip layer (liveness only,
  degrades to bridge pause; chain unaffected).
- Long-range attacks on Navio itself — unchanged, handled by the existing
  static `finalityCheckpoints` plus the new dynamic rule (§5.3).
