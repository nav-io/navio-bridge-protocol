# Navio Bridge Protocol (NBP) — Design

**Status:** Draft v1 (2026-07-07)
**Scope:** Trust-minimized two-way bridge between Navio and external EVM chains
(Ethereum first), using Navio's staking participants as an opt-in, bonded
guardian committee. Wrapped assets live on Navio as confidential BLSCT tokens.
Formal artifacts: `spec/bridge/tla/` (TLA+, model-checked), `spec/bridge/lean/`
(Lean 4, machine-checked theorems), plus the paper-style security arguments in
§13 of this document.

---

## 1. Goals and non-goals

Goals:

1. **G1 — Peg solvency.** For every bridged token, the ERC20 amount locked in
   the Ethereum vault is always ≥ the circulating wrapped supply on Navio
   (net of finalized withdrawals in flight).
2. **G2 — Trust minimization.** Navio→Ethereum transfers are verified by an
   on-chain light client of Navio consensus (no committee trust for
   withdrawals beyond Navio finality itself). Ethereum→Navio transfers rely on
   a bonded, slashable, stake-linked guardian quorum with an on-chain fraud
   window.
3. **G3 — Privacy.** Wrapped assets are full BLSCT confidential tokens
   (hidden amounts, stealth addresses). Bridging reveals only what is
   inherently public: per-event amounts at the peg boundary and aggregate
   supply per token. Guardians never learn more about users than any public
   observer. Stakers who become guardians do not reveal *which* staked
   commitments they own, nor their total stake.
4. **G4 — Accountable safety.** Any safety violation of the finality gadget
   (conflicting finalized checkpoints) is attributable on-chain to ≥⅓ of
   bonded weight, which is then slashable by anyone.
5. **G5 — Liveness under honest supermajority.** With ≥⅔ of bonded weight
   honest and online, deposits become claimable and withdrawals become
   executable within bounded time.

Non-goals: bridging Navio's PoPS anonymity set to Ethereum (peg-boundary
amounts are public); NFT bridging (fungible ERC20 first — the design extends
naturally via `TokenId.subid`); generalized message passing (asset transfers
only in v1).

## 2. Existing primitives this design builds on

| Primitive | Where | Used for |
|---|---|---|
| Staked commitments (Pedersen, hidden amount), staked-set index | `src/primitives/transaction.h:372`, `src/coins.h:207`, `src/txdb.cpp:130` | Guardian eligibility (ZK stake-participation proof); template for the guardian-set index |
| `SetMemProof` one-of-many ring proof with unique tag φ | `src/blsct/pos/proof.cpp`, `src/blsct/set_mem_proof/` | Proving "I own a commitment in the staked set" without revealing which, with double-count protection |
| Bulletproofs+ range/sum proofs | `src/blsct/range_proof/bulletproofs_plus/` | Aggregate "sum of proven stakes ≥ bond" statement |
| `blsct::BalanceProof` | `src/blsct/wallet/balance_proof.h` | Prototype for "prove control of ≥ X and sign a message" |
| BLS12-381 signatures + aggregation | `src/blsct/signature.cpp:23`, `src/blsct/public_keys.cpp:13` | Checkpoint and attestation aggregate signatures |
| Token-id outputs, per-token generators, predicate VM | `src/ctokens/tokenid.h`, `src/blsct/tokens/predicate_exec.cpp`, `verification.cpp:232,278` | Wrapped-asset mint/burn gating |
| Transparent-value outputs (`TRANSPARENT_VALUE_MARKER`) | `src/primitives/transaction.h:300` | Public-amount legs of mint/burn balance equations |
| Tx-level balance signature (`SignBalance`, `VerifyTxCoreImpl`) | `src/blsct/wallet/verification.cpp:236` | Extending the balance equation with public mint/burn pseudo-values |
| Static finality checkpoints | `src/consensus/params.h:184` | Precedent for the dynamic finality rule |
| Height-gated activation | `params.h:157–183`, `src/kernel/chainparams.cpp` | Bridge activation (`nBridgeHeight`) |

Key constraint inherited from PoPS: **block producers are anonymous and stake
amounts are hidden.** There is no on-chain validator set. The guardian set is
therefore a *separate, opt-in, transparent registry* whose members prove (in
zero knowledge) that they are real stakers, and whose public weight is their
transparent bond — not their hidden stake.

## 3. Roles and trust model

- **Staker.** Unchanged. Anonymous PoPS block production.
- **Guardian.** A staker who opted in by posting a transparent bond `B ≥
  MIN_BOND` with a registered BLS key. Duties: sign epoch checkpoints; run an
  Ethereum node and sign deposit attestations; watch for fraud. Rewarded from
  bridge fees (§11); slashed for equivocation or fraud (§9).
- **Relayer.** Untrusted. Carries checkpoints/proofs to Ethereum and
  attestations to Navio mempool. Anyone; incentivized by fee rebates.
- **User.** Deposits ERC20 on Ethereum, claims wrapped tokens on Navio, burns
  to withdraw.

Trust assumptions (stated per direction; W = total registered bond weight):

| Property | Assumption |
|---|---|
| Navio→ETH withdrawal safety | Navio consensus safety + <⅓ W equivocating (else accountable + slashable, G4) |
| Navio→ETH liveness | ≥⅔ W honest-online signing checkpoints |
| ETH→Navio mint safety | <⅓ W willing to sign fraudulent attestations without a successful challenge, OR ≥1 honest watcher + ≥⅔ W honest at resolution (fraud window) |
| ETH→Navio liveness | ≥⅔ W honest-online + Ethereum finality live |
| Privacy | Standard BLSCT assumptions (DDH/DL in BLS12-381 groups, Bulletproofs+ ZK) — no additional trust |

## 4. Guardian registry

### 4.1 Registration transaction

A new predicate-carrying transaction (`PREDICATE_MARKER` extension, executed
in `predicate_exec.cpp`) with:

1. **Bond output.** Transparent value `B ≥ MIN_BOND` (native NAV), script
   `OP_GUARDIAN_BOND <pk_g> <exit_rules>`. Unspendable except via §4.3 exit or
   §9 slash paths.
2. **Guardian BLS key `pk_g`** (G1, min-pk variant matching existing
   `blsPublicKey`), with a **proof of possession**: `PoP = Sign(sk_g,
   DST_POP ‖ pk_g)`. PoP (rather than message augmentation) is required so
   the Ethereum light client can aggregate committee keys by point addition
   over a signer bitfield.
3. **Stake-participation proof (SPP).** Zero-knowledge proof that the
   registrant owns staked commitments in the *current staked set* summing to
   ≥ B, without revealing which ones:
   - k parallel `SetMemProof` instances over the staked-commitment set
     snapshot at a recent block (referenced by height, must be within
     `SPP_MAX_AGE` blocks), each yielding a re-blinded commitment `C'_i` and
     unique tag `φ_i`;
   - one aggregated Bulletproofs+ proof that `Σ C'_i − B·G` commits to a
     value ≥ 0 (i.e. Σ stake ≥ B);
   - the generator seed for the SPP tags is domain-separated from the PoPS
     kernel seed (`"nbp/spp/v1" ‖ registration_epoch`) so SPP tags are
     **unlinkable** to block-production tags;
   - within one registration period, duplicate tags `φ_i` across all
     registrations are rejected — one staked coin cannot back two guardians.
     SPPs expire and must be refreshed every `SPP_REFRESH` periods (a
     registered guardian whose refresh lapses is excluded from the next
     committee snapshot but keeps its bond).

Consensus maintains a **guardian-set index** (analogous to
`CStakedCommitmentsMap`): `GuardianSet: pk_g → {bond B, status ∈ {ACTIVE,
EXITING(h), SLASHED}, registration height, last SPP height}` in
`src/coins.{h,cpp}` + `src/txdb.cpp` (`DB_GUARDIAN_SET`), rebuilt
deterministically from the UTXO/tx history (reorg-safe via undo data).

### 4.2 Committee periods and snapshots

- **Epoch** `E = 30` blocks (1 h at mainnet 120 s spacing).
- **Committee period** `P = 24` epochs (1 day). The committee for period `p`
  is the set of ACTIVE guardians with valid SPP at the last block of period
  `p−2` (two-period lookahead so the Ethereum light client always knows the
  next committee before it activates). Member weight = bond `B`.
- `CommitteeRoot_p` = Merkle root over the sorted list `[(pk_g, B)]`.
  Committee size is capped at `MAX_COMMITTEE = 512` by descending bond
  (deterministic tie-break by pk); excess guardians remain registered but
  inactive for that period.

### 4.3 Exit and unbonding

`GuardianExit` tx (signed by `sk_g`) flips status to `EXITING(h)`. The bond
becomes spendable by its owner at height `h + U` where `U = 2P + R_max` (two
committee periods plus the maximum challenge-resolution window), so every
message the guardian ever signed is challengeable while its bond is intact.
Slashing claims take priority over exit withdrawal.

## 5. Finality gadget: sync-committee checkpoints

### 5.1 Checkpoint message

At each epoch boundary block `T_e` (last block of epoch `e`), committee
members sign:

```
CP_e = H( DST_CKPT ‖ chain_id ‖ epoch e ‖ hash(T_e) ‖ height(T_e)
          ‖ CommitteeRoot_{p+1 if e is last epoch of period p, else current}
          ‖ PegOutRoot_e )
```

- `PegOutRoot_e`: Merkle root of all peg-out events (§8) in epoch `e`
  (empty root if none).
- Signature: BLS on `CP_e` with domain tag `DST_CKPT` (distinct from PoPS,
  tx-sig, PoP, and attestation domains).

### 5.2 Aggregation and inclusion in blocks

Any relayer collects individual signatures (gossiped on a new p2p inv type,
non-consensus) and, once accumulated weight ≥ `⌈⅔·W_p⌉`, assembles
`CheckpointAttestation = (e, hash(T_e), roots, bitfield, aggSig)`.

Consensus change: blocks gain an **optional** `checkpointData` field
(placed like `posProof`, `src/primitives/block.h:97`). Validity rules in
`ConnectBlock`:

- the referenced `T_e` must be an ancestor of the including block;
- bitfield resolves against the on-chain committee for the containing period;
  aggregate pubkey = Σ bitfield pks (sound because of PoP); signature verifies;
  weight ≥ ⅔ threshold;
- roots must match the chain's own computed `PegOutRoot_e` and committee
  snapshot — **a checkpoint that lies about its roots is invalid in-consensus**,
  so signing a wrong `PegOutRoot` can only appear on a fork (and is
  independently slashable, §9);
- first valid inclusion per epoch wins; later duplicates are non-standard.

Inclusion is **not required** for block validity (liveness fallback: if the
committee stalls, the chain continues and only the bridge pauses).

### 5.3 Fork-choice / finality rule (consensus change)

Let `F` be the highest epoch-boundary block referenced by a valid embedded
checkpoint that is buried ≥ `q = 8` blocks. Rule: **a node never reorganizes
below `F`** (extends the static `finalityCheckpoints` mechanism,
`params.h:184`, to dynamic checkpoints). Longest-chain (most-work) selection
is unchanged above `F`.

Accountable safety: two conflicting finalized checkpoints for the same epoch
require two ⅔-weight quorums over different `hash(T_e)`; by quorum
intersection ≥⅓ of bonded weight signed both — each such signature pair is an
objective, self-verifying equivocation proof, slashable by anyone (§9,
mechanized in Lean, §14). This is the standard accountable-finality argument;
the chain can still *halt* if >⅓ weight goes offline (bridge pauses, chain
itself continues on longest-chain).

### 5.4 Ethereum light client (`NavioLightClient.sol`)

State: `currentPeriod`, `committeeRoot`, aggregate committee key material
(committee published once per period, verified against the root), latest
finalized `(epoch, blockHash, PegOutRoot)`.

`submitCheckpoint(cp, bitfield, aggSig, committeeData)`:
1. resolve signer set from stored committee (published once per period, ~512
   G1 points; amortized);
2. verify weight ≥ ⅔ and BLS aggregate via **EIP-2537 precompiles**
   (`BLS12_G1ADD`, `BLS12_PAIRING_CHECK`; live since Pectra);
3. accept monotonically increasing epochs; on a period's final checkpoint,
   rotate `committeeRoot` to the embedded next-committee root.

The light client only *requires* one checkpoint per period to keep committee
continuity (missed epochs merely delay withdrawals). It is sound against the
same <⅓-equivocation assumption as Navio-side finality, and it can never be
rolled back (monotone epochs).

## 6. Wrapped assets as confidential BLSCT tokens

- `tokenId.token = SHA256("nbp/v1" ‖ source_chain_id ‖ erc20_address)`,
  `subid = 0`. Per-token generators (existing mechanism,
  `verification.cpp:278`) keep commitments of different tokens in disjoint
  bases, so cross-token substitution is impossible.
- Mint and burn are gated by a **bridge predicate** (new opcodes in the
  predicate VM): only a valid peg-in claim can mint (§7), only a burn
  declaration can destroy (§8). Ordinary transfers of wrapped tokens are
  standard BLSCT: hidden amounts, stealth addresses, view keys — identical
  privacy to NAV.
- Public per-token aggregate: cumulative minted and burned amounts (needed
  for G1 auditability). Individual balances and transfer graphs stay hidden.

## 7. Peg-in (Ethereum → Navio)

### 7.1 Deposit (Ethereum)

`NavioBridgeVault.sol: deposit(token, amount, claimCommit)` escrows the
ERC20 and emits `Deposit(depositId, token, amount, claimCommit)` where
`claimCommit = keccak256(dpk_recipient ‖ r)` — a *commitment* to the Navio
recipient's double public key with blinding `r`. The recipient identity is
not revealed on Ethereum.

### 7.2 Attestation (guardians)

After the deposit's Ethereum block is finalized (beacon finality), each
guardian signs:

```
Att = H( DST_ATT ‖ chain_id ‖ depositId ‖ token ‖ amount ‖ claimCommit )
```

Attestations are gossiped; a relayer aggregates to ≥⅔ committee weight.

### 7.3 Mint claim (Navio, consensus-validated)

Mint tx contents:
1. `(depositId, token, amount v, claimCommit)` + `(bitfield, aggSig)` —
   verified in consensus against the current on-chain committee (same code
   path as checkpoint verification);
2. preimage `(dpk, r)` opening `claimCommit`, and outputs paying token
   `tokenId(token)` to stealth (sub)addresses derived from `dpk` — so only
   the committed recipient can claim, and front-running a broadcast claim is
   useless;
3. **balance rule extension** (`VerifyTxCoreImpl`): the public amount `v`
   enters the balance equation as a transparent pseudo-input:
   `Σ C_out = v·G_token + γ_sum·H`, proven by the existing balance signature
   mechanism — so hidden outputs are consensus-forced to sum to exactly `v`;
4. each `depositId` mints at most once (consensus index of consumed ids;
   a *revoked* mint, §7.4, does not consume its id).

### 7.4 Fraud window and challenge

Minted outputs are immature for `M = 60` blocks (2 h), like coinbase
maturity. During immaturity:

- **Challenge**: any guardian may post `ChallengeTx(depositId)` with a
  challenge bond `B_c = CHALLENGE_BOND`, freezing the mint.
- **Resolution**: within `R_max = 360` blocks, committee members vote
  (BLS-signed, `DST_RES`); the first side to reach ⅔ committee weight wins,
  recorded on-chain:
  - challenge upheld → mint **revoked** (outputs permanently unspendable),
    every attester of the fraudulent `Att` is slashed, challenger repaid +
    rewarded from slashed funds;
  - challenge rejected → challenger's bond slashed, half to attesters, half
    burned;
  - no ⅔ within `R_max` → **fail-safe: mint revoked, nobody slashed**
    (safety over liveness; a genuine deposit keeps its unconsumed
    `depositId` and can be re-attested).
- Unchallenged mints mature at `M` and become ordinary confidential tokens.

Note the honesty structure: a fraudulent mint requires ⅓+ weight to sign a
false attestation **and** either no honest challenger within `M`, or ⅓+
weight additionally voting to reject an honest challenge. Resolution votes
are on-chain and permanently attributable — a wrong resolution vote is
socially/retroactively slashable evidence even beyond protocol rules.

## 8. Peg-out (Navio → Ethereum)

1. **Burn tx** (bridge predicate): spends wrapped-token inputs (shielded),
   declares transparent `(token, amount v, ethRecipient)`; balance rule is
   the mirror of §7.3-(3): `Σ C_in = v·G_token + γ_sum·H`. Reveals only the
   burned amount and destination — source coins/history stay hidden.
2. Consensus appends `PegOutEvent = H(txid ‖ token ‖ v ‖ ethRecipient ‖ n)`
   to the epoch's event list; `PegOutRoot_e` (Merkle) is committed by
   checkpoint `CP_e` (§5.1) and — because checkpoint roots are
   consensus-validated — cannot diverge from the canonical chain on any
   finalized branch.
3. **Withdrawal**: anyone submits `withdraw(event, merkleProof)` to the
   vault against a light-client-finalized `PegOutRoot`; the vault pays
   `ethRecipient`, marks the event spent (double-withdrawal impossible).

Withdrawal trust = light client trust only (G2): no committee discretion —
guardians cannot censor a burn that is already in a finalized checkpoint,
and cannot fake one that isn't.

## 9. Slashing conditions

| # | Offense | Proof | Verifiable on Navio? | Penalty |
|---|---|---|---|---|
| S1 | Checkpoint equivocation: two signatures by same `pk_g`, same epoch, different `hash(T_e)` | the two signed messages | **Objective** (pure crypto check) | 100 % bond; 10 % to reporter |
| S2 | Signing a checkpoint with wrong `PegOutRoot`/committee root for the signed block hash | signed checkpoint + chain state | **Objective** (roots recomputable) | 100 % bond; 10 % to reporter |
| S3 | Fraudulent deposit attestation | upheld challenge (§7.4) | Adjudicated by ⅔ committee vote | 100 % bond; challenger reward |
| S4 | Frivolous challenge | rejected challenge | Adjudicated | challenge bond `B_c` |
| S5 | Resolution-vote equivocation (both sides of one challenge) | two signed votes | **Objective** | 100 % bond |

`SlashTx` is a normal transaction anyone can build; consensus verifies the
embedded evidence and redirects the bond output (reporter share transparent,
remainder burned). Slashing works against EXITING bonds throughout `U`.

## 10. Privacy analysis

| Surface | Revealed | Hidden |
|---|---|---|
| Guardian registration | `pk_g`, bond `B` (public role, by design) | which staked commitments back it, total stake (SPP is ZK; tags domain-separated from PoPS kernel tags → unlinkable to block production) |
| Wrapped-token holding/transfers | nothing beyond ordinary BLSCT | amounts, addresses, graph |
| Peg-in | on ETH: depositor, token, `v`, `claimCommit`; on Navio: token, `v`, depositId | recipient identity (committed, opened only inside the claim to fresh stealth outputs); linkage beyond (amount, time) correlation |
| Peg-out | token, `v`, `ethRecipient` | source coins, sender, history |
| Aggregate | per-token cumulative mint/burn totals | individual balances |

Residual risk: amount/time correlation across the peg boundary is inherent
to any solvency-auditable bridge. Mitigations (non-consensus, wallet-level):
optional standard denominations, randomized claim delay within the deposit's
validity, and the fact that post-mint funds immediately enter the shielded
pool. PoPS staker anonymity is **strictly preserved**: nothing in NBP
requires revealing stake ownership, amounts, or block authorship.

## 11. Incentives and parameters

Bridge fee: peg-in and peg-out pay a transparent fee (`BRIDGE_FEE_BPS` of
`v`, floor `nBLSCTDefaultFee`-style constant) into a per-period fee pool paid
pro-rata (by bond) to committee members whose signatures appeared in ≥⅔ of
the period's included checkpoints (participation measured by bitfields —
lazy guardians earn nothing).

| Parameter | Value (mainnet) | Rationale |
|---|---|---|
| `E` epoch | 30 blocks (1 h) | withdrawal latency vs checkpoint overhead |
| `P` period | 24 epochs (1 day) | LC committee-rotation cost amortization |
| Quorum | `⌈⅔·W_p⌉` bond weight | accountable safety (≥⅓ overlap) |
| `MIN_BOND` | 25 000 NAV | ≥ min stake (10 000) → guardians are meaningful stakers |
| `MAX_COMMITTEE` | 512 | EIP-2537 aggregation cost bound |
| `M` mint maturity | 60 blocks (2 h) | fraud-window watch time |
| `R_max` resolution | 360 blocks (12 h) | committee coordination time |
| `U` unbonding | `2P + R_max` (≈ 2.5 days) | all signed messages challengeable while bonded |
| `q` finality burial | 8 blocks | checkpoint-embedding fork games |
| `SPP_MAX_AGE` / `SPP_REFRESH` | 64 blocks / 30 periods | fresh stake evidence, monthly re-proof |

Economic safety note: total bonded weight `W` is public; the vault can (and
should, v1) enforce a **peg cap**: total locked value ≤ κ·W (κ ≈ ⅓) so
corrupting ⅓ of bonds is never profitable even if every other defense fails.

## 12. Precise consensus-change list

Hard fork, height-gated per repo convention (`consensus.nBridgeHeight`,
following `fPoPSHardened`/`nPoPSKernelV2Height` style, `params.h:167–183`).

| # | Change | Code touchpoints |
|---|---|---|
| C1 | Guardian registry txs (register / exit / slash), `OP_GUARDIAN_BOND`, PoP + SPP verification | new `src/blsct/bridge/registry.{h,cpp}`; predicate VM `src/blsct/tokens/predicate_exec.cpp`; SPP on `src/blsct/set_mem_proof/` + `range_proof/bulletproofs_plus/` |
| C2 | Guardian-set consensus index + undo | `src/coins.{h,cpp}` (à la `CStakedCommitmentsMap`), `src/txdb.cpp` (`DB_GUARDIAN_SET`) |
| C3 | Optional `checkpointData` block field + validation (committee resolution, ⅔ weight, aggregate BLS, root equality) | `src/primitives/block.h`; `src/validation.cpp` `ConnectBlock` (near PoS proof checks, `validation.cpp:2544`) |
| C4 | Dynamic finality fork-choice rule (never reorg below buried checkpoint) | `src/validation.cpp` (extends `finalityCheckpoints` handling); `src/consensus/params.h` |
| C5 | Epoch machinery: committee snapshots, `PegOutRoot` accumulation per epoch | new `src/blsct/bridge/epoch.{h,cpp}`; hooks in `ConnectBlock`/`DisconnectBlock` |
| C6 | Bridge mint tx: attestation quorum check, claimCommit opening, transparent-pseudo-input balance rule, depositId uniqueness index, output immaturity `M` | `src/blsct/wallet/verification.cpp` (`VerifyTxCoreImpl`), predicate VM, `src/coins.*` (maturity à la coinbase) |
| C7 | Challenge / resolution / revocation state machine | `src/blsct/bridge/challenge.{h,cpp}`; consensus rules in `ConnectBlock` |
| C8 | Bridge burn tx: mirrored balance rule + `PegOutEvent` emission | `verification.cpp`, `epoch.cpp` |
| C9 | Slashing tx validation (S1–S5 evidence checks) | `src/blsct/bridge/slashing.{h,cpp}` |
| C10 | Chainparams: `nBridgeHeight`, `E`, `P`, quorum, `MIN_BOND`, `M`, `R_max`, `U`, `q`, fee params | `src/consensus/params.h`, `src/kernel/chainparams.cpp` |

Non-consensus: p2p gossip for signatures/attestations (new inv types,
`src/net_processing.cpp`); guardian duties in the staker daemon
(`src/navio-staker.cpp`): Ethereum RPC watcher, signing loops; wallet RPCs
(`registerguardian`, `claimdeposit`, `burntoeth`, …); fuzz allow-list entries
for every new RPC (`src/test/fuzz/rpc.cpp`). Ethereum side:
`NavioLightClient.sol`, `NavioBridgeVault.sol` (EIP-2537; out of scope of
Navio consensus but in scope of the TLA+ model).

## 13. Security arguments (paper level)

Sketches here; the quorum-intersection and peg-conservation arguments are
mechanized in Lean (§14), and the protocol state machine is model-checked in
TLA+. Full game-based statements in `docs/bridge/CRYPTO.md` companion
(assumptions: co-CDH for BLS unforgeability; DL/DDH + Bulletproofs+ ZK/
soundness for SPP and balance rules; random oracle for hash domains).

- **Checkpoint unforgeability.** A valid `CheckpointAttestation` with weight
  ≥⅔ implies ≥⅓ honest-weight signatures unless <⅓-corruption is violated;
  BLS aggregate over PoP'd keys is unforgeable under co-CDH (Boneh–Drijvers–
  Neven; PoP defeats rogue-key attacks — enforced at registration, C1).
- **Accountable finality (Theorem L1, Lean).** Two conflicting ⅔-quorums
  intersect in ≥⅓ weight; every intersecting signer produced an S1-slashable
  evidence pair. Pure weight arithmetic — no crypto assumptions.
- **Peg conservation (Theorem L2, Lean; invariant `PegSolvency`, TLA+).**
  In every reachable state: `vaultBalance ≥ mintedMatured − burned` per
  token, given attestation soundness (⅓ assumption or fraud window catches).
  Mechanized as an inductive invariant of the joint transition system.
- **No honest slash (Theorem L3, Lean).** A guardian following the protocol
  never satisfies S1/S2/S5 (objective conditions are equivocation-shaped;
  honest signers sign at most one message per slot/context).
- **SPP soundness & ZK.** Soundness: extractor for SetMemProof yields staked
  commitments with distinct tags; BP+ soundness gives Σ ≥ B; duplicate-tag
  rule prevents double-counting (one coin → one tag per registration
  period). ZK: simulator composes SetMemProof and BP+ simulators; tag
  domain-separation gives unlinkability to PoPS kernels under DDH.
- **Peg-in recipient privacy.** `claimCommit` is a hiding commitment; the
  opening appears only in the claiming tx whose outputs are stealth
  addresses; an adversary linking deposit→recipient beyond (v, time) breaks
  commitment hiding or BLSCT key privacy.

## 14. Formal verification artifacts

| Artifact | Path | What it establishes | How to run |
|---|---|---|---|
| TLA+ spec `NBP.tla` | `spec/bridge/tla/` | Safety invariants (`PegSolvency`, `NoDoubleClaim`, `NoDoubleWithdraw`, `LCSafety`, `NoHonestSlash`) + liveness under fairness, model-checked with TLC over Byzantine subsets ≤⅓ weight | `spec/bridge/tla/run.sh` |
| Lean 4 package | `spec/bridge/lean/` | Theorems L1 (quorum intersection ⇒ attributable equivocation), L2 (peg conservation inductive invariant), L3 (no honest slash) | `lake build` in that dir |
| Crypto arguments | §13 + `docs/bridge/CRYPTO.md` | reductions to co-CDH / DL / BP+ properties | paper review |

Verification results as of this draft are recorded in
`spec/bridge/VERIFICATION.md` (model sizes, checker versions, run times).

## 15. Phasing

1. **Phase 0** — this spec + formal artifacts; parameter review.
2. **Phase 1** — consensus changes C1–C5 on testnet (registry + finality
   gadget only); Ethereum LC on Sepolia tracking testnet checkpoints.
3. **Phase 2** — C6–C10, vault with conservative peg cap κ·W; audits
   (consensus diff + contracts + SPP cryptography).
4. **Phase 3** — mainnet activation at `nBridgeHeight`; raise cap gradually.
