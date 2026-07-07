# Navio Bridge Protocol (NBP)

> ⚠️ **RESEARCH — WORK IN PROGRESS.**
> This repository contains a protocol design and formal-verification
> artifacts only. Nothing here is implemented, audited, activated on any
> network, or endorsed for production use. Parameters, message formats and
> consensus rules are all subject to change.

A trust-minimized two-way bridge between [Navio](https://github.com/nav-io/navio-core)
and external EVM chains (Ethereum first), using Navio's staking
participants as an opt-in, bonded, slashable guardian committee — while
preserving Navio's privacy guarantees (anonymous Proof-of-Private-Stake,
confidential amounts).

## Design in one paragraph

Stakers opt in as **guardians** by posting a transparent bond and proving
in zero knowledge that they hold at least that much in (hidden) staked
commitments. Guardians BLS-sign hourly **checkpoints** that give Navio
accountable finality and drive an **on-chain light client on Ethereum**
(EIP-2537), which alone authorizes withdrawals. Deposits flow the other
way via a ⅔-bond **attestation quorum** with a fraud window: one honest
watcher plus an on-chain challenge suffices to stop a fraudulent mint and
slash its signers. Wrapped assets live on Navio as fully **confidential
BLSCT tokens**.

## Layout

| Path | Contents |
|---|---|
| [`docs/bridge/DESIGN.md`](docs/bridge/DESIGN.md) | Full protocol design: guardian registry, finality gadget, peg-in/peg-out, slashing, privacy analysis, precise consensus-change list (C1–C10) mapped to `navio-core` code, parameters |
| [`docs/bridge/CRYPTO.md`](docs/bridge/CRYPTO.md) | Paper-level cryptographic security arguments (C1–C5) and assumptions |
| [`docs/bridge/IMPLEMENTATION.md`](docs/bridge/IMPLEMENTATION.md) | Prototype implementation plan: work-package DAG for agents, wire formats & test vectors, regtest parameters, navio-core consensus touchpoints, Solidity contracts, devnet/Ethereum-node tooling (`nbpdev`), e2e scenario matrix, formal-spec conformance |
| [`spec/bridge/VERIFICATION.md`](spec/bridge/VERIFICATION.md) | What was formally verified, with which tools, and the recorded results |
| [`spec/bridge/tla/`](spec/bridge/tla) | TLA+ spec of the protocol state machine + 5 TLC model-checking configurations (safety, fraud window, accountability, negative attack test, liveness) |
| [`spec/bridge/lean/`](spec/bridge/lean) | Lean 4 machine-checked theorems: quorum-intersection accountability (L1), peg conservation (L2), no-honest-slash (L3). Core Lean only, no Mathlib |

Source-code references of the form `src/...:line` throughout the docs
point into [`nav-io/navio-core`](https://github.com/nav-io/navio-core).

## Reproducing the verification

```sh
# TLA+ / TLC (needs a JRE; downloads tla2tools.jar on first run)
cd spec/bridge/tla && ./run.sh

# Lean 4 (needs elan; toolchain pinned in lean-toolchain)
cd spec/bridge/lean && lake build
```

Both also run in CI (`.github/workflows/verify.yml`).

## Status / roadmap

Phase 0 (this repo): specification + formal artifacts + parameter review.
See `DESIGN.md` §15 for the testnet → audit → mainnet phasing. Feedback
and adversarial review welcome — please open an issue.

## License

MIT — see [LICENSE](LICENSE).
