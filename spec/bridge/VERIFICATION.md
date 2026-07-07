# NBP Formal Verification — Results

Protocol: `docs/bridge/DESIGN.md`. Crypto layer: `docs/bridge/CRYPTO.md`.
This file records what was actually checked, with what tools, and the
results. Layering:

1. **Crypto (paper)** — signature/proof soundness reduces protocol messages
   to honest-behavior constraints (CRYPTO.md C1–C5).
2. **Protocol (TLA+/TLC, model-checked)** — the guardian/bridge state
   machine under Byzantine and lazy-honest behavior (`spec/bridge/tla`).
3. **Core theorems (Lean 4, machine-checked)** — the unbounded
   combinatorial facts the protocol layer instantiates (`spec/bridge/lean`).

## TLA+ / TLC

Spec: `tla/NBP.tla`, harness `tla/MC.tla`, runner `tla/run.sh`
(needs a JRE; auto-downloads `tla2tools.jar`).
Checked 2026-07-07, TLC 2.19 (rev 5a47802), OpenJDK 26, Apple Silicon
(12 workers). All runs exhaustive (breadth-first, no depth bound, no
symmetry reduction); fingerprint-collision probability ≤ 3.6e-5.

| Config | Scenario (4 guardians, weight 1, quorum 3) | Checked | Result | States (distinct) | Time |
|---|---|---|---|---|---|
| `MC_main` | 1 Byzantine (< ⅓); 2 epochs, 2 fork hashes, 1 real + 1 fake deposit, 1 burn | TypeOK, PegSolvency, CirculatingNonNeg, LCSafety, NoHonestSlashable, Accountable | **PASS** | 8 462 412 | 45 s |
| `MC_fraud` | 1 Byzantine + 2 lazy-honest (fake attestation quorum reachable); 1 diligent watcher | same six invariants | **PASS** — fraud window alone saves the peg | 1 420 755 | 7 s |
| `MC_byz3` | 3 Byzantine (¾): conflicting checkpoint quorums reachable; peg stripped | TypeOK, NoHonestSlashable, Accountable | **PASS** — every conflict pins ≥ 2q−W slashable weight | 34 040 | < 1 s |
| `MC_attack` | 3 Byzantine, negative test | PegSolvency **expected to fail** | **Violation found** (as designed: peg-in safety needs < ⅔ corrupt bond) | 5 340 432 explored to first trace | 15 s |
| `MC_live` | as `MC_main`, `LiveSpec` (no fail-safe timeout, weak fairness on honest actions) | RealMinted (`∀ real d: ◇ matured`), BurnWithdrawn (`onchain ~> withdrawn`) | **PASS** | 4 994 892 | 16 m 36 s |

Model abstractions (see header comment of `NBP.tla`): one token, unit
amounts, single committee period, cumulative peg-out root, fraud window
modeled synchronously (mint matures only after every diligent guardian
inspected), challenge timeout present in the safety spec and excluded
from the liveness spec. Deposit ids are consumed at most once and each
burn withdraws at most once *structurally* (per-id status fields), so
NoDoubleClaim/NoDoubleWithdraw hold by construction and are additionally
reflected in `PegSolvency`/`CirculatingNonNeg`.

Reproduce: `cd spec/bridge/tla && ./run.sh` (exit 0 = all positive
configs pass and the negative config finds its violation).

## Lean 4 (machine-checked, core Lean only — no Mathlib)

Package: `lean/` (`lake build`, toolchain pinned `leanprover/lean4:v4.15.0`).
Built clean 2026-07-07 (no `sorry`, no warnings).

| Theorem | File | Statement (informal) |
|---|---|---|
| **L1a** `quorum_intersection` | `NbpProofs/QuorumIntersection.lean` | Any two ≥q-weight quorums overlap in weight ≥ 2q − W (stated additively over ℕ) |
| **L1** `accountable_safety`, `accountable_weight_lower_bound` | same | Conflicting checkpoint quorums for one epoch pin ≥ 2q − W of bond weight, each member holding self-verifying S1 evidence (two signatures, same epoch, different hashes). With q = ⌈⅔W⌉: ≥ ⅓W slashable — design goal G4. No crypto assumptions; pure weight arithmetic |
| **L2** `peg_solvency`, `inv_reachable`, `vault_nonneg` | `NbpProofs/PegConservation.lean` | Inductive invariant of the peg accounting machine: in every reachable state, vault (deposits − withdrawals) ≥ circulating supply (matured − burned); vault never overdrawn. Preconditions of the `mint`/`withdraw` transitions encode the guarantees discharged by the TLA+ and crypto layers (backed mints, finalized burns) |
| **L3** `no_honest_slash` | `NbpProofs/NoHonestSlash.lean` | A single-valued signing log (honest discipline) can never contain S1/S5 equivocation evidence — honest guardians are unslashable under the objective conditions, given signature unforgeability (CRYPTO.md C1) |

## What is NOT formally verified (and where it is argued instead)

- Cryptographic soundness/ZK of BLS aggregation, SPP, balance rules,
  stealth addresses — paper reductions in `docs/bridge/CRYPTO.md`
  (assumptions: co-CDH, DL/DDH, Bulletproofs+ properties, ROM).
- Committee rotation across periods (single-period model); rotation is a
  snapshot-and-handoff of the same quorum argument, L1 applies per period.
- The C++/Solidity implementations (none exist yet); the specs here are
  the reference for implementation review and future refinement checking.
- Ethereum consensus itself (beacon finality assumed; see CRYPTO.md
  "out of scope").
