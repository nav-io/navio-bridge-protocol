# NBP Prototype — Implementation Plan

**Status:** Draft v1 (2026-07-07)
**Audience:** implementation agents (human or AI) building a working
prototype of the Navio Bridge Protocol on top of
[`nav-io/navio-core`](https://github.com/nav-io/navio-core) (`master`,
CMake build), plus the Ethereum-side contracts and operational tooling.
**Normative sources:** `DESIGN.md` (protocol), `CRYPTO.md` (crypto
arguments), `spec/bridge/tla/NBP.tla` (state machine),
`spec/bridge/lean/` (core theorems). Where this plan and `DESIGN.md`
disagree, `DESIGN.md` wins; file an issue instead of improvising.

---

## 0. Scope and definition of the prototype

The prototype is a **regtest + local-Ethereum devnet** implementation of
the full protocol loop:

```
register guardians → sign checkpoints → LC on devnet ETH follows Navio
→ deposit ERC20 → attest → mint confidential wrapped token on Navio
→ (fraud drill: challenge + resolve + slash)
→ burn on Navio → checkpoint carries PegOutRoot → withdraw on ETH
```

In scope:

- All consensus changes C1–C10 (`DESIGN.md` §12) activated on **regtest**
  (and buildable for testnet, but no testnet deployment in this plan).
- Solidity contracts `NavioLightClient.sol` + `NavioBridgeVault.sol`
  running on a local EIP-2537-capable devnet (anvil, Prague hardfork).
- A Python **guardian sidecar** and **relayer** driving the loop.
- **Ethereum node management tooling** (`nbpdev` CLI, §14) to bring up,
  fund, deploy, snapshot, and monitor the devnet and the Navio regtest
  cluster.
- An **e2e harness** that runs the scenario matrix (§16) and asserts the
  formal invariants (PegSolvency etc.) after every scenario.

Out of scope for the prototype (tracked in §18 "productionization debt"):
audits, testnet/mainnet activation, DoS hardening of gossip, fee-pool
payouts (§11 of DESIGN — stubbed to zero fees), NFT/subid bridging,
peg cap enforcement beyond a constant, key-management hardening.

### 0.1 Explicitly allowed prototype simplifications

Each simplification is behind a **regtest-only flag** and marked
`// NBP-PROTO:` in code so it is greppable before any testnet build.

| ID | Simplification | Flag / guard |
|---|---|---|
| P1 | SPP may initially be a **mock proof** (constant accepted on regtest) so the registry/finality pipeline is testable before WP1d lands real proofs | `-nbpsppmode=mock\|real` (regtest only; `real` mandatory elsewhere) |
| P2 | Guardian Ethereum-watching + signing loops live in a **Python sidecar** (`nbp-guardiand`) calling wallet RPCs, not inside `navio-staker` C++ | none needed (non-consensus); porting into the staker daemon is production debt |
| P3 | Ethereum finality = anvil `finalized` tag (instant). Optional kurtosis mode (§14.5) for real beacon finality | sidecar config `eth_finality: tag\|depth:N` |
| P4 | Bridge fees = 0 (`BRIDGE_FEE_BPS = 0`), no fee pool | chainparams constant |
| P5 | Single bridged ERC20 token in e2e scenarios (contracts support many) | harness-level |
| P6 | Hash-to-curve in Solidity may be replaced by an off-chain-supplied G2 point **checked against a precompile-mapped recomputation**, or use the two-`MAP_FP2_TO_G2` construction directly (§13.2) | contract constant |

Nothing else may be simplified without updating this table.

---

## 1. Repositories and layout

Two work surfaces:

1. **Fork of `nav-io/navio-core`**, branch `nbp-prototype`. All C++
   consensus + wallet + RPC work. New code under `src/blsct/bridge/`,
   tests under `src/test/blsct/bridge/` and `test/functional/nbp_*.py`.
2. **This repo (`navio-bridge-protocol`)**, new top-level `prototype/`
   directory. Everything non-consensus:

```
prototype/
├── contracts/                  # Foundry project
│   ├── src/NavioLightClient.sol
│   ├── src/NavioBridgeVault.sol
│   ├── src/lib/BLS.sol         # EIP-2537 wrappers + hash-to-G2
│   ├── src/lib/NbpMerkle.sol   # Merkle verifier (must mirror C++ exactly, §3.4)
│   ├── test/                   # forge tests incl. cross-impl vectors
│   └── script/Deploy.s.sol
├── sidecar/                    # Python package `nbp`
│   ├── nbp/guardiand.py        # guardian duties loop
│   ├── nbp/relayer.py          # checkpoint/attestation/withdrawal relaying
│   ├── nbp/naviorpc.py         # authproxy-style Navio RPC client
│   ├── nbp/ethclient.py        # web3.py wrapper (finality-aware)
│   ├── nbp/messages.py         # byte-exact message builders (§3) — single source shared by tests
│   └── pyproject.toml
├── devnet/
│   ├── nbpdev                  # CLI, §14
│   ├── compose.yaml            # optional dockerized mode
│   └── kurtosis/               # optional real-beacon-finality mode
├── e2e/
│   ├── scenarios/              # §16 matrix
│   └── invariants.py           # PegSolvency & friends, §17
└── vectors/                    # cross-implementation test vectors (§3.6)
```

Cross-repo pinning: `prototype/NAVIO_CORE_COMMIT` records the exact fork
commit the tooling was tested against; CI checks out that commit.

---

## 2. Prerequisites and build

- **navio-core fork:** CMake ≥ 3.22, C++20 toolchain. Build per upstream
  `INSTALL.md`; presets in `CMakePresets.json`. Required components:
  daemon, wallet, RPC, functional-test support
  (`cmake -B build --preset <default> && cmake --build build -j`).
  Functional tests: `build/test/functional/test_runner.py`.
- **Contracts:** Foundry (forge/anvil/cast) ≥ 1.0 with **Prague**
  hardfork support (`anvil --hardfork prague` must expose EIP-2537
  precompiles at 0x0b–0x11). Solidity ^0.8.30.
- **Sidecar/e2e:** Python 3.11+, `web3>=7`, `pytest`. BLS in Python via
  `blspy` or `py_ecc` **only for test vectors** — all real signing goes
  through navio wallet RPCs (keys never leave the wallet).
- Optional: Docker + kurtosis for the real-finality devnet mode.

Before writing code, every agent must verify the `DESIGN.md` §2 code
anchors still exist at their stated paths on the pinned fork commit
(`git grep` the symbol, not the line number) and update this plan's file
references if upstream moved them.

---

## 3. Wire formats and domain constants (normative for the prototype)

These byte layouts are shared between C++ consensus, Solidity, and the
Python sidecar. **They are defined here once**; every implementation
must consume the shared test vectors (§3.6). All multi-byte integers in
*cross-chain* messages are **big-endian fixed width** (Solidity-friendly);
Navio-internal serialization uses the usual Bitcoin-style `CDataStream`
conventions.

### 3.1 Domain separation tags (BLS signing)

Follow the existing `blsct::Signature` domain mechanism (see how balance
signatures pin their domain in `src/blsct/signature.cpp` /
`src/blsct/wallet/verification.cpp`); add:

| Constant | Value (ASCII) | Signs |
|---|---|---|
| `DST_POP`  | `"NAVIO-NBP-V1-POP"`  | proof of possession over `pk_g` |
| `DST_CKPT` | `"NAVIO-NBP-V1-CKPT"` | checkpoint message (§3.2) |
| `DST_ATT`  | `"NAVIO-NBP-V1-ATT"`  | deposit attestation (§3.3) |
| `DST_RES`  | `"NAVIO-NBP-V1-RES"`  | challenge resolution vote (§3.5) |
| SPP seed   | `"nbp/spp/v1"`        | SPP tag generator (DESIGN §4.1) |

Key/curve convention: guardian keys `pk_g` are **G1 (min-pk)**, matching
existing `blsct::PublicKey`; signatures in G2. This is the orientation
EIP-2537 pairing checks are done in on the LC (§13.2).

### 3.2 Checkpoint message `CP_e` (cross-chain)

```
cp_bytes = chain_id(32) ‖ epoch(u64 BE) ‖ block_hash(32) ‖ height(u64 BE)
           ‖ committee_root(32) ‖ pegout_root(32)          # 144 bytes
```

- `chain_id` = genesis block hash of the Navio chain (regtest genesis on
  the prototype).
- `committee_root` = root for the **next** period iff `epoch` is the last
  epoch of its period, else the current period's root (DESIGN §5.1).
- Signature: BLS over `cp_bytes` with `DST_CKPT`. The LC verifies the
  identical bytes (§13.2).

`CheckpointAttestation` (Navio block field + LC calldata):
`(cp_bytes fields..., bitfield: bytes, agg_sig: G2)`. Bitfield bit `i` =
committee member `i` in the canonical committee ordering (§3.4), LSB of
byte 0 = member 0. Trailing bits beyond committee size must be zero
(consensus rule).

### 3.3 Deposit attestation `Att` (cross-chain)

```
att_bytes = chain_id(32) ‖ eth_chain_id(u64 BE) ‖ deposit_id(32)
            ‖ token(20, ERC20 addr) ‖ amount(u64 BE, token base units clamped — see §12.3)
            ‖ claim_commit(32)                              # 132 bytes
```

`deposit_id = keccak256(vault_address(20) ‖ eth_chain_id(u256 BE) ‖ nonce(u256 BE))`
computed by the vault; `claim_commit = keccak256(dpk_ser(96) ‖ r(32))`
where `dpk_ser` = compressed G1 ‖ compressed G1 of the recipient's
double public key (existing `blsct::DoublePublicKey` serialization) and
`r` is 32 uniformly random bytes chosen by the depositor's wallet.

### 3.4 Merkle trees and committee ordering (both chains)

One Merkle construction everywhere (`NbpMerkle`), immune to the
duplicate-leaf ambiguity:

```
leaf_hash   = SHA256( 0x00 ‖ leaf_bytes )
inner_hash  = SHA256( 0x01 ‖ left(32) ‖ right(32) )
odd node    → promoted unhashed to next level
empty tree  → root = SHA256( 0x02 )        # distinguished empty root
```

- **Committee leaf** (sorted ascending by 48-byte compressed `pk_g`):
  `pk_g(48) ‖ bond(u64 BE)`. The sort order **is** the canonical
  committee ordering used by bitfields.
- **PegOut leaf** (in epoch emission order):
  `navio_txid(32) ‖ token_id(32) ‖ amount(u64 BE) ‖ eth_recipient(20) ‖ out_index(u32 BE)`.

Implementations: C++ `src/blsct/bridge/merkle.{h,cpp}`, Solidity
`NbpMerkle.sol`, Python `nbp/messages.py` — all validated against the
shared vectors.

### 3.5 Resolution vote

```
res_bytes = chain_id(32) ‖ challenge_txid(32) ‖ deposit_id(32) ‖ verdict(u8: 1=uphold, 0=reject)
```

Signed with `DST_RES`. Signing both verdicts for one `challenge_txid`
is S5 evidence.

### 3.6 Cross-implementation test vectors

`prototype/vectors/*.json`: for each message type — field values, exact
bytes, SHA256 of bytes, and (for Merkle) trees of size 0–5 with roots
and proofs. Generated once by the Python implementation, then **frozen**;
C++ unit tests and forge tests load them verbatim. Any format change
requires regenerating vectors in the same PR that changes a consumer.

---

## 4. Prototype parameters (regtest chainparams)

Mainnet values in DESIGN §11 stay authoritative for real deployments;
regtest shrinks everything so e2e runs in minutes:

| Param | Regtest value | Mainnet (ref) |
|---|---|---|
| `nBridgeHeight` | 1 (overridable `-nbpheight=<n>`) | TBD |
| `E` epoch | 5 blocks | 30 |
| `P` period | 3 epochs | 24 |
| Quorum | `⌈⅔·W_p⌉` | same |
| `MIN_BOND` | 1 000 NAV | 25 000 |
| `MAX_COMMITTEE` | 16 | 512 |
| `M` mint maturity | 6 blocks | 60 |
| `R_max` resolution | 20 blocks | 360 |
| `U` unbonding | `2P·E + R_max` = 50 blocks | ≈2.5 days |
| `q` finality burial | 2 blocks | 8 |
| `SPP_MAX_AGE` | 16 blocks | 64 |
| `SPP_REFRESH` | 10 periods | 30 |
| `CHALLENGE_BOND` | 100 NAV | TBD |
| `BRIDGE_FEE_BPS` | 0 (P4) | TBD |

All live in `src/consensus/params.h` (`struct Params`, new `nbp` block)
and are set in `src/kernel/chainparams.cpp` per network, following the
`fPoPSHardened` / `nPoPSKernelV2Height` activation style. Every
consensus rule below is gated on `height ≥ nBridgeHeight`.

---

## 5. Work-package overview and dependency DAG

```
WP0 scaffolding
 ├──────────────┬──────────────────────────┬───────────────┐
 WP1 registry   WP11 contracts             WP12a devnet    WP1d SPP(real)
 (a,b,c)        (parallel, vectors-driven) tooling         (parallel after 1a)
 │              │                          │
 WP2 epochs/committees                     │
 │                                         │
 WP3 checkpointData ── WP4 finality rule   │
 │                                         │
 WP5 gossip     WP6 wallet RPCs + sidecar ─┤
 │              │                          │
 WP7 mint (peg-in) ── WP8 challenge ── WP10 slashing
 │
 WP9 burn (peg-out)
 │
 WP12b relayer ── WP13 e2e harness ── WP14 conformance/invariants
```

Parallel tracks for a multi-agent build: **Track A** (C++ consensus:
WP0→1→2→3→4→7→8→9→10), **Track B** (contracts: WP11, only needs §3
vectors), **Track C** (tooling/sidecar: WP12a→6→12b), **Track D**
(crypto: WP1d real SPP), converging at WP13.

Each WP below states: goal, files, key types/rules, tests, acceptance.
"Unit" = `src/test/blsct/bridge/…` (Boost test, wired into
`ctest`/`test_navio`); "Func" = `test/functional/nbp_*.py`.

---

## 6. WP0 — Scaffolding and activation (part of C10)

**Goal:** empty but activated bridge: params struct, height gate, module
skeletons, CI wiring. Everything after this lands behind the gate.

- `src/consensus/params.h`: `struct NbpParams { int nBridgeHeight; uint32_t nEpochBlocks, nPeriodEpochs, nMintMaturity, nResolutionWindow, nUnbondingBlocks, nFinalityBurial, nSppMaxAge, nSppRefreshPeriods; CAmount minBond, challengeBond; uint32_t maxCommittee; };` embedded in `Consensus::Params`.
- `src/kernel/chainparams.cpp`: fill per network (§4); regtest reads
  `-nbpheight`, `-nbpsppmode` (P1) via args (same pattern as existing
  regtest activation overrides).
- New dirs `src/blsct/bridge/{registry,epoch,checkpoint,mint,challenge,pegout,slashing,merkle}.{h,cpp}`
  with compiling stubs; add to `src/CMakeLists.txt` (follow how
  `blsct/pos` sources are listed).
- `src/blsct/bridge/merkle.{h,cpp}` implemented fully here (small, needed
  by everyone): §3.4 construction + proof verify.
- Logging category `BCLog::NBP` (`-debug=nbp`).
- Vectors skeleton: `prototype/vectors/merkle.json` + C++ unit test
  loading it.

**Tests:** unit `bridge_merkle_tests.cpp` (vector-driven); func
`nbp_activation.py` (pre-height: bridge txs rejected `nbp-inactive`;
post-height: accepted-by-form).
**Acceptance:** fork builds green incl. existing test suite; merkle
vectors pass in C++ and Python.

---

## 7. WP1 — Guardian registry (C1 + C2)

### WP1a — Transaction formats and predicate ops

Extend the predicate VM (`src/blsct/tokens/predicate_exec.cpp` and the
predicate parser next to it) with operations:

```
NBP_GUARDIAN_REGISTER (pk_g:48, pop_sig:96, spp_blob, spp_ref_height:u32)
NBP_GUARDIAN_EXIT     (pk_g:48, exit_sig:96)                  # sig over "exit"‖pk_g‖height with DST_POP domain family
NBP_GUARDIAN_SLASH    (evidence_blob)                          # WP10 validates
NBP_BRIDGE_MINT       (…)                                      # WP7
NBP_BRIDGE_BURN       (…)                                      # WP9
NBP_BRIDGE_CHALLENGE  (deposit_id:32)                          # WP8
NBP_BRIDGE_RESOLVE    (res_bytes, bitfield, agg_sig)           # WP8
```

Registration tx form: exactly one **bond output** — transparent value
(`TRANSPARENT_VALUE_MARKER` leg, `src/primitives/transaction.h`) of
`B ≥ MIN_BOND`, script `OP_GUARDIAN_BOND <pk_g>` (new opcode or
predicate-locked script per how token predicates lock outputs — match
existing mint-output gating style). Bond output is unspendable except by
EXIT-matured withdrawal or slash redirection.

### WP1b — Consensus guardian-set index (C2)

- `src/coins.h/.cpp`: `class GuardianSetMap` mirroring
  `CStakedCommitmentsMap` (same cache/flush/undo discipline):
  `pk_g → GuardianEntry { CAmount bond; Status {ACTIVE, EXITING(height), SLASHED}; uint32_t regHeight; uint32_t lastSppHeight; COutPoint bondOutpoint; }`.
- `src/txdb.cpp`: `DB_GUARDIAN_SET` key prefix — **pick an unused byte;
  grep existing `DB_` constants first** and document choice in the
  header.
- `ConnectBlock`/`DisconnectBlock`: apply/undo register, exit, slash,
  SPP-refresh transitions. Undo data appended per the staked-commitments
  precedent so reorgs restore prior entries exactly.
- SPP tag uniqueness per registration period: consensus set of used tags
  `φ_i` keyed by period; duplicate tag ⇒ reject (`nbp-spp-dup-tag`).

### WP1c — Proof-of-possession verification

`PoP = Sign(sk_g, DST_POP ‖ pk_g)`; verified at registration. Reuse the
aggregate-safety rationale in CRYPTO.md C1 — reject registration without
valid PoP (`nbp-bad-pop`). Unit-test rogue-key scenario: adversarial
`pk' = pk_target^{-1}·pk_agg` registration must fail PoP.

### WP1d — Real SPP (parallel track)

Implements DESIGN §4.1(3) on top of existing primitives:

- k parallel `SetMemProof` instances (`src/blsct/set_mem_proof/`) over
  the staked-set snapshot at `spp_ref_height` (must satisfy
  `height − spp_ref_height ≤ SPP_MAX_AGE`), producing re-blinded `C'_i`
  and tags `φ_i` with generator seed `"nbp/spp/v1" ‖ period` (distinct
  from the PoPS kernel seed — check `src/blsct/pos/` for the existing
  seed derivation and diverge domains).
- One aggregated Bulletproofs+ proof
  (`src/blsct/range_proof/bulletproofs_plus/`) that `Σ C'_i − B·G`
  commits to a non-negative value.
- Prover side in wallet (`src/blsct/wallet/`), reusing `BalanceProof`
  machinery as the template.
- `-nbpsppmode=mock` (P1): regtest-only bypass that accepts a
  well-formed placeholder blob; **the verify entrypoint is the same
  function** so switching to `real` exercises identical call paths.

**Tests (WP1 all):** unit `bridge_registry_tests.cpp` (register/exit/
slash state transitions incl. reorg-undo; PoP negative; tag-dup
negative; SPP real+mock verify), func `nbp_guardian_registry.py`
(register via RPC, restart node → index persists, reorg across a
registration, exit + premature-withdraw rejection until `U`).
**Acceptance:** guardian set deterministically rebuilt from block data
after `-reindex`; all negatives rejected with distinct reject strings.

---

## 8. WP2 — Epoch machinery and committee snapshots (C5)

Files: `src/blsct/bridge/epoch.{h,cpp}` + hooks in `ConnectBlock` /
`DisconnectBlock`.

- Epoch/period arithmetic from height:
  `epoch(h) = (h − nBridgeHeight) / E`, boundary = last block of epoch.
  Helper functions with exhaustive unit tests (off-by-one is the #1
  bug risk in this WP).
- **Committee snapshot**: at the last block of period `p−2`, freeze the
  committee for period `p`: ACTIVE guardians with
  `lastSppHeight` within `SPP_REFRESH` periods, top `MAX_COMMITTEE` by
  bond desc (tie-break: pk asc), canonical ordering per §3.4. Persist
  snapshot (`DB_NBP_COMMITTEE`, height-keyed) with undo; must be
  reconstructible on `-reindex`.
- `CommitteeRoot_p` computed via `NbpMerkle`.
- **PegOutRoot accumulation**: per-epoch ordered list of `PegOutEvent`s
  (populated by WP9; empty list ⇒ empty root §3.4), root finalized at
  the epoch boundary and persisted with undo.
- RPCs (read-only): `getnbpcommittee <period>`, `getnbpepochinfo`.

**Tests:** unit `bridge_epoch_tests.cpp` (boundaries, snapshot
selection incl. cap/tie-break, SPP-lapse exclusion); func
`nbp_committee_rotation.py` (3 periods, guardians join/exit/lapse,
snapshot lookahead of 2 periods observed, reorg across a period
boundary).
**Acceptance:** committee for period p known at the p−2 boundary and
identical across restart/reindex/reorg replay.

---

## 9. WP3 — Checkpoint block field and validation (C3)

Files: `src/primitives/block.h` (+ serialization),
`src/blsct/bridge/checkpoint.{h,cpp}`, `src/validation.cpp`.

- `CBlock`/`CBlockHeader` gain **optional** `checkpointData`
  (placement and optional-serialization pattern copied from `posProof`
  at `src/primitives/block.h`): `{ epoch:u64, hashT:uint256, heightT:u64, committeeRoot:uint256, pegOutRoot:uint256, bitfield:bytes, aggSig:G2 }`.
- `ConnectBlock` validity rules (evaluate in this order, cheap→expensive):
  1. height ≥ `nBridgeHeight`; epoch boundary block `T_e` referenced by
     `hashT` is an **ancestor** of this block at `heightT` (`nbp-ckpt-not-ancestor`);
  2. no earlier valid checkpoint for this epoch already on this branch
     (`nbp-ckpt-duplicate`; consensus index of included epochs, undo-tracked);
  3. bitfield length matches committee size for `T_e`'s period; no stray
     bits; weight(bitfield) ≥ `⌈⅔·W_p⌉` (`nbp-ckpt-weight`);
  4. `committeeRoot`/`pegOutRoot` equal the chain's own computed values
     for `T_e` (`nbp-ckpt-root-mismatch`) — this is what makes a lying
     checkpoint invalid in-consensus (DESIGN §5.2);
  5. aggregate pubkey = Σ bitfield pks (point addition, sound due PoP);
     verify BLS over `cp_bytes` (§3.2) with `DST_CKPT` (`nbp-ckpt-badsig`).
- Inclusion **never required** for block validity (liveness fallback).
- Mempool/relay policy: later duplicates non-standard.
- RPC: `getnbpcheckpoint <epoch>`; `submitnbpcheckpoint <hex>` for the
  relayer to hand a assembled attestation to a mining node (stored in a
  non-consensus pending slot the miner embeds — extend the block
  assembler in `src/node/miner.cpp`).

**Tests:** unit `bridge_checkpoint_tests.cpp` (each rule negative +
vector-driven signature check); func `nbp_checkpoints.py` (assemble
quorum via wallet signing RPCs across 4 nodes, embed, verify persisted;
< ⅔ weight rejected; wrong-root rejected).
**Acceptance:** checkpoint embedded on regtest by the sidecar+miner
pipeline with 3-of-4 guardian weight; all negative rules hit distinct
reject strings.

---

## 10. WP4 — Dynamic finality fork-choice rule (C4)

Files: `src/validation.cpp` (fork-choice / `ActivateBestChain` area
where static `finalityCheckpoints` from `src/consensus/params.h` are
enforced), `src/blsct/bridge/checkpoint.h` (tracking of `F`).

- Track `F` = highest epoch-boundary block referenced by a valid
  embedded checkpoint buried ≥ `q` blocks on the active chain.
- Rule: candidate chains that do not contain `F` are rejected in
  fork-choice (never reorg below `F`), extending the static
  finality-checkpoint mechanism. Most-work selection unchanged above `F`.
- `F` must regress correctly on `DisconnectBlock` only within the
  not-yet-buried window (once buried ≥ q it is final by definition;
  invalidateblock of finalized range must fail cleanly, matching how
  static checkpoints behave).
- RPC: `getnbpfinality` → `{epoch, hash, height, buried}`.

**Tests:** func `nbp_finality.py`: build fork below `F` on a second
node with **more work**, reconnect → node must reject reorg (log +
`getchaintips` shows fork as `invalid`/`headers-only`); reorg above `F`
still works; restart preserves `F`.
**Acceptance:** the TLA+ `LCSafety`-side premise ("finalized on Navio
never reverts absent ⅓ equivocation") holds mechanically on regtest.

---

## 11. WP5 — P2P gossip for signatures and attestations (non-consensus)

Files: `src/net_processing.cpp`, `src/protocol.{h,cpp}`.

- New inv/message types: `nbpcksig` (individual checkpoint signature:
  `epoch, pk_g, sig`), `nbpatt` (individual deposit attestation:
  `att_bytes, pk_g, sig`), `nbpressig` (resolution vote). Standard
  inv/getdata flow; per-peer + global rate limits; validity check before
  relay (committee membership + signature) so invalid spam isn't
  propagated.
- In-memory pools with per-epoch / per-deposit caps and eviction;
  exposed via RPC `getnbppendingsigs` for the relayer/sidecar to poll
  and aggregate.
- **Prototype fallback:** the sidecar can also aggregate purely via RPC
  polling of each guardian node (no p2p needed) — implement RPC path
  first (WP6), gossip second; e2e must pass with gossip enabled.

**Tests:** func `nbp_gossip.py` (sig injected on node0 arrives at node3;
invalid sig not relayed; flood capped).
**Acceptance:** checkpoint quorum assembles via gossip alone with the
relayer connected to a single node.

---

## 12. WP6 — Wallet RPCs and guardian sidecar

### 12.1 C++ wallet/node RPCs (fork)

Signing RPCs keep `sk_g` inside the wallet (P2). Register every new RPC
in the fuzz allow-list (`src/test/fuzz/rpc.cpp`) per repo convention.

| RPC | Args → Result | Notes |
|---|---|---|
| `nbpregisterguardian bond [sppmode]` | funds bond, builds SPP (real or mock), broadcasts registration | wallet |
| `nbpexitguardian` | broadcasts exit | wallet |
| `nbpsigncheckpoint epoch` | → `{cp_bytes, pk_g, sig}` | signs only the node's own canonical view; refuses non-boundary epochs; **never signs two hashes for one epoch** (persisted signing log → L3 discipline) |
| `nbpsignattestation att_bytes_hex` | → sig | sidecar supplies bytes it built from the ETH event; wallet enforces one-attestation-per-deposit_id signing log |
| `nbpsignresolution challenge_txid verdict` | → sig | one-verdict-per-challenge signing log (S5 protection) |
| `nbpclaimdeposit deposit_json quorum_hex dpk r` | builds+broadcasts mint tx (WP7) | wallet |
| `nbpburntoeth token amount eth_recipient` | builds+broadcasts burn tx (WP9) | wallet |
| `nbpchallenge deposit_id` | posts challenge with bond (WP8) | wallet |
| `nbpslash evidence_hex` | builds slash tx (WP10) | anyone |
| read-only | `getnbpcommittee`, `getnbpepochinfo`, `getnbpcheckpoint`, `getnbpfinality`, `getnbpdeposit <id>`, `getnbppegouts <epoch>`, `getnbppendingsigs`, `getnbptokeninfo <token>` (cumulative minted/burned) | node |

The wallet **signing log** (new small sqlite/flat record in the wallet
DB: context ‖ key → message hash) is the concrete implementation of the
"single-valued log" hypothesis of Lean L3 — an honest node physically
cannot produce S1/S5 evidence.

### 12.2 `nbp-guardiand` (Python sidecar)

Config: navio RPC endpoint(s), ETH RPC endpoint, vault/LC addresses,
finality mode (P3), poll intervals. Loops:

1. **Checkpoint loop:** on epoch boundary (poll `getnbpepochinfo`),
   call `nbpsigncheckpoint`, submit sig to gossip (`sendnbpsig` thin
   RPC) or expose to relayer.
2. **Deposit watcher:** poll vault `Deposit` events with the configured
   finality rule; build `att_bytes` via `nbp/messages.py`; call
   `nbpsignattestation`; publish.
3. **Fraud watcher:** for every mint observed in blocks
   (`getnbpdeposit`), recompute expected `att_bytes` against the ETH
   log; if the deposit does not exist / mismatches → `nbpchallenge`.
4. **Resolution loop:** for open challenges, verify against ETH and
   `nbpsignresolution` accordingly.
5. **Slash watcher:** scan gossip/blocks for S1/S2/S5 evidence pairs;
   submit `nbpslash`.

### 12.3 Amount convention

Navio amounts are `CAmount` (u64-scale); ERC20 amounts are u256. The
vault enforces `amount % 10^(decimals−8) == 0` and ≤ u64 after scaling
(reject otherwise), so `att_bytes.amount` is the u64 Navio-side base
units. Document per-token scale in the vault (`tokenScale(token)`).

**Tests:** sidecar unit tests with mocked RPCs; func
`nbp_signing_log.py` (second `nbpsigncheckpoint` for same epoch +
different hash refused even across restart).
**Acceptance:** 4 guardian nodes + sidecars produce embedded checkpoints
unattended for 3+ periods on regtest.

---

## 13. Ethereum side

### 13.1 WP11 — Contracts

`NavioBridgeVault.sol`:

- `deposit(token, amount, claimCommit)`: `transferFrom`, scale-check
  (§12.3), `depositId` per §3.3, emit
  `Deposit(depositId, token, amount, claimCommit, nonce)`.
- `withdraw(PegOutEvent ev, bytes32[] proof, uint64 epoch)`: verify
  `NbpMerkle` proof against `lightClient.pegOutRoot(epoch)` (must be a
  finalized epoch), mark `withdrawn[leafHash]`, pay `ev.ethRecipient`.
  Double-withdraw impossible by the spent-map.
- Peg cap: `totalLocked[token] ≤ capPerToken[token]` (constant, owner-set
  in prototype; κ·W automation is production debt).

`NavioLightClient.sol` (state per DESIGN §5.4):

- `initialize(chainId, period0, committee[] (pk_g uncompressed G1 128B, bond u64), genesisEpoch)` — trusted setup point of the prototype (production debt: on-chain SPP-anchored bootstrap).
- `submitCommittee(period, members[])`: accepted iff
  `merkleRoot(members) == nextCommitteeRoot` recorded from the previous
  period's final checkpoint; stores points + weights + prefix-sums.
- `submitCheckpoint(cpFields, bitfield, aggSigG2)`:
  1. epoch strictly increasing, height consistent;
  2. weight(bitfield) ≥ ⅔·W_p over stored committee;
  3. aggregate pk = Σ selected G1 points via `BLS12_G1ADD` (0x0b);
  4. message → G2 via hash-to-curve (§13.2), verify
     `e(pk_agg, H(m)) == e(g1, sig)` with `BLS12_PAIRING_CHECK` (0x0f);
  5. store `(epoch → blockHash, pegOutRoot)`; if final epoch of period,
     rotate `committeeRoot ← cp.committeeRoot`.
- View: `pegOutRoot(epoch)`, `latestFinalized()`.

`BLS.sol`: thin wrappers over precompiles 0x0b (`G1ADD`), 0x0f
(`PAIRING_CHECK`), 0x11 (`MAP_FP2_TO_G2`), plus
`hashToG2(bytes msg, bytes dst)` implementing
`expand_message_xmd(SHA-256)` + two map calls + `G2ADD` — **must match
the C++ signer's hash-to-curve exactly**; lock with vectors
(sign in navio wallet → verify in forge test).

**Tests (forge):** vector-driven BLS + Merkle equivalence; committee
rotation over 3 periods; < ⅔ rejected; monotone-epoch replay rejected;
deposit/withdraw happy path; double-withdraw revert; scale-check
reverts; gas snapshot for `submitCheckpoint` at committee = 16 and 512.
**Acceptance:** full forge suite green on `anvil --hardfork prague`;
cross-impl vectors pass.

### 13.2 BLS orientation note

Guardian keys G1 / signatures G2 (min-pk) ⇒ pairing check
`e(pk_agg, H2(m)) · e(−g1, σ) == 1` via one `BLS12_PAIRING_CHECK` call
with two pairs. Committee stored as **uncompressed 128-byte** G1 points
(EIP-2537 encoding, top bytes zero-padded); decompression from Navio's
48-byte compressed form happens off-chain in the relayer, and
`submitCommittee` verifies against the root computed over the
**compressed** encoding (§3.4) — so the relayer must supply both;
contract recompresses? No: prototype rule — committee Merkle **leaf uses
compressed bytes**, and `submitCommittee` takes `(compressed48,
uncompressed128, bond)` per member, checks the uncompressed point's
compressed form matches (cheap: recompression = sign-bit + x-coordinate
truncation, pure calldata/memory op in Solidity library `G1Codec.sol`),
Merkle-verifies compressed leaves, stores uncompressed points.

---

## 14. WP12a — Ethereum node & devnet management tooling

`prototype/devnet/nbpdev` — one CLI (bash or Python/click) managing the
whole local environment. Commands (all idempotent, state under
`~/.nbpdev/<profile>/`):

```
nbpdev eth up            # anvil --hardfork prague --block-time 2 (pidfile, logfile)
nbpdev eth down|status   # process mgmt + RPC health probe (eth_chainId, precompile smoke-call)
nbpdev eth reset         # wipe state, restart
nbpdev eth fund <addr> [--eth 10] [--erc20 TOKEN 1e6]
nbpdev eth deploy        # forge script Deploy.s.sol: TestERC20, Vault, LightClient
                         #   → writes addresses.json consumed by sidecar/e2e
nbpdev eth snapshot|restore <name>     # evm_snapshot / evm_revert wrappers
nbpdev eth watch         # tail Deposit/Checkpoint/Withdraw events, human-readable

nbpdev navio up [-n 4]   # regtest cluster: naviod ×N, connected mesh,
                         #   -nbpheight=1 -nbpsppmode=mock, wallets created, funded via mining
nbpdev navio down|status|cli <n> <rpc...>
nbpdev navio mine [n]    # generate blocks (drives epochs)

nbpdev up                # eth up + deploy + navio up + LC initialize(committee from getnbpcommittee)
nbpdev down              # everything
nbpdev guardians start   # nbp-guardiand per node (pidfiles)
nbpdev relayer start
nbpdev demo pegin|pegout|fraud|slash    # scripted end-to-end demos (thin wrappers over e2e scenarios)
nbpdev doctor            # version/tool checks: anvil hardfork, precompile 0x0b probe,
                         #   naviod -version, python deps, vectors freshness
```

Design rules: every command exits non-zero with a one-line reason on
failure; `status` prints machine-readable JSON with `--json`; logs per
component under the profile dir; no global state outside the profile
dir. `compose.yaml` provides the same topology dockerized (optional).

### 14.5 Real-finality mode (optional, P3 escape hatch)

`nbpdev eth up --mode kurtosis`: launches
`ethpandaops/ethereum-package` (geth+lighthouse minimal preset, Prague)
so `finalized` tag has real ~13-min semantics; sidecar `eth_finality:
tag` then exercises genuine finality lag. Used only in scenario E-07;
CI runs anvil mode.

**Acceptance:** `nbpdev up && nbpdev demo pegin` succeeds from a clean
checkout on macOS and Linux; `nbpdev doctor` catches a non-Prague anvil.

---

## 15. Consensus work packages WP7–WP10 (peg-in, challenge, peg-out, slashing)

### WP7 — Bridge mint (C6)

Files: `src/blsct/bridge/mint.{h,cpp}`,
`src/blsct/wallet/verification.cpp` (`VerifyTxCoreImpl`), predicate VM,
`src/coins.*`.

Mint tx (`NBP_BRIDGE_MINT` payload): `(deposit_id, token(20), amount v,
claim_commit, dpk, r, bitfield, agg_sig)` + BLSCT outputs. Consensus
rules (ordered):

1. `deposit_id` not in the consumed-ids index (`DB_NBP_DEPOSITS`;
   `nbp-mint-dup-deposit`); revoked mints do **not** consume (WP8).
2. `keccak256(dpk ‖ r) == claim_commit` (`nbp-mint-bad-open`).
3. Rebuild `att_bytes` (§3.3) from payload fields; verify quorum
   `(bitfield, agg_sig)` against the current committee — same code path
   as WP3 rule 3+5 (`nbp-mint-bad-quorum`).
4. Outputs restricted to `tokenId.token = SHA256("nbp/v1" ‖ eth_chain_id
   ‖ token)`, `subid = 0`, per-token generators (existing mechanism near
   `verification.cpp` token checks); outputs must be derivable from
   `dpk` (stealth derivation — enforce claim-to-committed-recipient).
5. **Balance rule extension** in `VerifyTxCoreImpl`: public `v` enters as
   transparent pseudo-input: `Σ C_out = v·G_token + γ_sum·H`, checked by
   the existing balance-signature mechanism (`SignBalance` /
   `VerifyTxCoreImpl` — mirror how `TRANSPARENT_VALUE_MARKER` legs enter
   the equation today) (`nbp-mint-balance`).
6. Outputs immature for `M` blocks (coinbase-maturity pattern in
   `src/coins.*` / `CheckTxInputs`); frozen/revocable during immaturity
   (state machine in WP8).
7. Cumulative `minted[token] += v` (consensus counter, undo-tracked) —
   the C4/L2 accounting anchor.

**Tests:** unit `bridge_mint_tests.cpp` (each rule negative; balance
soundness: outputs ≠ v rejected); func `nbp_pegin.py` (full RPC path
with mock quorum on regtest: deposit fixture → attest via 3 wallets →
`nbpclaimdeposit` → spend blocked until `M` → spendable, amounts
invisible to third-party wallet, view-key wallet sees them).

### WP8 — Challenge / resolution / revocation (C7)

Files: `src/blsct/bridge/challenge.{h,cpp}` + `ConnectBlock` hooks.

State machine per `deposit_id` (persisted, undo-tracked — mirror the
TLA+ deposit status field): `MINTED_IMMATURE → {MATURED |
CHALLENGED(h_c) → {REVOKED, REJECTED} | REVOKED_TIMEOUT}`.

- `NBP_BRIDGE_CHALLENGE(deposit_id)`: valid only from a registered
  ACTIVE/EXITING guardian, only while target mint immature, carries
  transparent challenge bond `CHALLENGE_BOND`; freezes maturation.
- `NBP_BRIDGE_RESOLVE(res_bytes, bitfield, agg_sig)`: ⅔-weight quorum on
  a verdict (§3.5), same verification path as WP3/WP7. First valid
  resolution wins:
  - uphold → mint **REVOKED**: outputs permanently unspendable
    (tombstone in coins view), `minted[token] −= v` rollback of the
    counter, attesters of the fraudulent `Att` slashed 100% bond
    (redirect via WP10 path), challenger bond returned + reward from
    slashed funds;
  - reject → challenge bond slashed (half to attesters aggregate output,
    half to fees/burn).
- No resolution within `R_max` of the challenge → at height
  `h_c + R_max` the mint auto-transitions **REVOKED_TIMEOUT** (fail-safe:
  revoked, nobody slashed, `deposit_id` **not consumed** so a genuine
  deposit can be re-attested) — enforced as a height-triggered state
  read (no tx needed), matching the TLA+ timeout action.

**Tests:** unit state-machine exhaustive (every transition + reorg
undo across each); func `nbp_fraud_challenge.py` (fraudulent mint via
mock quorum → sidecar auto-challenges → uphold → revoked + slash + reward;
reject path; timeout path; re-attestation after timeout).

### WP9 — Bridge burn / peg-out (C8)

Files: `src/blsct/bridge/pegout.{h,cpp}`, `verification.cpp`,
`epoch.cpp`.

- `NBP_BRIDGE_BURN` payload: `(token(20), amount v, eth_recipient(20))`;
  spends wrapped-token BLSCT inputs (shielded).
- Balance mirror of WP7-5: `Σ C_in = v·G_token + γ_sum·H`
  (`nbp-burn-balance`). Range proofs on any change outputs as usual.
- Consensus appends `PegOutEvent(txid, tokenId, v, eth_recipient, n)` to
  the epoch's list (WP2); `burned[token] += v`.
- Wallet: `nbpburntoeth` coin-selects wrapped tokens, builds proofs.

**Tests:** unit balance negatives (v mismatch, cross-token generator
substitution attempt); func `nbp_pegout.py` (burn → event in
`getnbppegouts` → next checkpoint's `PegOutRoot` includes it → Merkle
proof verifies in Python against root).

### WP10 — Slashing (C9)

Files: `src/blsct/bridge/slashing.{h,cpp}`.

`NBP_GUARDIAN_SLASH(evidence)` — evidence is a tagged union:

| Tag | Evidence | Check (consensus, objective) |
|---|---|---|
| S1 | two `(cp_bytes, sig)` same epoch, different `block_hash`, same `pk_g` | both sigs verify under `DST_CKPT`; hashes differ |
| S2 | `(cp_bytes, sig)` where roots ≠ chain's computed roots for that `hash(T_e)` **on this chain** | sig verifies; recompute roots |
| S5 | two `(res_bytes, sig)` same challenge, different verdicts | both verify under `DST_RES` |

(S3/S4 are effected by WP8 resolution, not by standalone SlashTx.)
Effect: bond output redirected — 10% to reporter (transparent output to
reporter's address), 90% burned; guardian status → SLASHED; works
against EXITING bonds during `U`; idempotence (second slash of same
guardian invalid, `nbp-slash-already`).

**Tests:** unit per-tag positive/negative (incl. cross-domain
transplant: an `Att` sig presented as S1 must fail via DST); func
`nbp_slashing.py` (S1 end-to-end: force equivocation with a test-only
wallet flag `-nbpunsafesigning` (regtest-only) → sidecar detects →
slash tx → bond redirected; exit-then-slash inside `U`).

---

## 16. WP12b + WP13 — Relayer and e2e scenario matrix

Relayer (`nbp/relayer.py`): stateless-restartable loops — (1) collect
checkpoint sigs (RPC or gossip) → assemble → `submitnbpcheckpoint` to a
mining node **and** `submitCheckpoint` to the LC (with `submitCommittee`
at period boundaries); (2) collect attestations → hand assembled quorum
to claiming wallet; (3) watch finalized `PegOutRoot`s → optionally
auto-`withdraw` for demo recipients.

Scenario matrix (each = pytest in `prototype/e2e/scenarios/`, run over
`nbpdev` profile; invariants §17 asserted at end of every scenario):

| ID | Scenario | Proves |
|---|---|---|
| E-01 | Happy peg-in: deposit → attest(3/4) → claim → mature → confidential transfer | C6 path, G3 |
| E-02 | Happy peg-out: burn → checkpoint → LC accepts → withdraw | C8, G2 |
| E-03 | Fraud drill: fake attestation quorum (mock 3 colluding wallets) → honest challenge → uphold → revoke + slash | fraud window (TLA `MC_fraud`) |
| E-04 | Frivolous challenge → reject → challenge bond slashed | S4 |
| E-05 | Resolution timeout → fail-safe revoke, re-attestation succeeds | fail-safe |
| E-06 | Checkpoint equivocation (unsafe-signing node) → S1 slash on Navio; LC unaffected (monotone) | G4, L1 premise |
| E-07 | Committee rotation across 3 periods with join/exit/SPP-lapse; LC follows | C5, LC rotation; kurtosis variant optional |
| E-08 | Finality: majority-work fork below `F` rejected by all nodes | C4 |
| E-09 | Double-claim + double-withdraw attempts rejected | NoDoubleClaim/Withdraw |
| E-10 | Restart everything mid-flow (nodes, sidecars, relayer, anvil snapshot/restore) → loop completes | crash-recovery |
| E-11 | Real SPP mode: register with `-nbpsppmode=real`, duplicate-tag Sybil attempt rejected | C2 crypto (WP1d) |

CI (`prototype/.github` or fork CI): unit + func suites on the fork;
forge suite; vectors check; E-01/02/03/08/09 in anvil mode on every PR;
full matrix nightly.

---

## 17. WP14 — Conformance to the formal spec

- **Invariant module** (`e2e/invariants.py`), asserted post-scenario and
  optionally polled continuously:
  - `PegSolvency`: `vault.totalLocked(token) ≥ mintedMatured(token) −
    burned(token)` (Navio counters via `getnbptokeninfo`, matured =
    minted − revoked − immature).
  - `CirculatingNonNeg`, `NoDoubleClaim` (consumed-ids set strictly
    grows, no id twice), `NoDoubleWithdraw` (vault spent-map),
    `LCSafety` (every LC-accepted `(epoch, blockHash)` is on Navio's
    finalized chain), `NoHonestSlash` (no configured-honest guardian
    ever SLASHED).
- **Event mapping table** (`docs/bridge/CONFORMANCE.md`, written in this
  WP): each TLA+ action in `NBP.tla` ↔ implementation event (tx type /
  state transition / contract call), each TLA invariant ↔ invariant
  check or consensus rule. Reviewed against `spec/bridge/VERIFICATION.md`
  abstractions — any place the implementation is *less* restrictive than
  the model is a finding.
- Optional stretch: structured JSONL event log from the harness replayed
  as a TLC trace check.

**Acceptance:** full matrix green with all invariants; CONFORMANCE.md
has no unexplained gaps.

---

## 18. Productionization debt (explicitly deferred)

Tracked as issues at prototype completion: move guardian duties into
`navio-staker` C++ (P2); real fee pool & participation accounting
(DESIGN §11); peg cap κ·W automation; LC trusted-setup replacement;
compressed-point handling gas optimization + committee=512 gas audit;
gossip DoS hardening; adaptive-corruption analysis; testnet activation
plan (DESIGN §15 Phase 1–2); audits (consensus diff, contracts, SPP);
mainnet parameters review; hash-to-curve Solidity implementation audit
against RFC 9380 vectors.

---

## 19. Definition of done (prototype)

1. `nbpdev up && pytest prototype/e2e` green from clean checkout (anvil
   mode), including E-11 (real SPP).
2. Fork's full existing test suite still green (no regression outside
   `nbp-*` gates); all new consensus rules have distinct reject strings
   and negative tests.
3. Cross-impl vectors pass in C++, Solidity, Python.
4. CONFORMANCE.md complete; invariants hold across the matrix.
5. `README` of `prototype/` contains a 10-minute quickstart reproducing
   E-01 and E-02 by hand with `nbpdev demo`.
