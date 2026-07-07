# NBP Prototype

Working prototype of the Navio Bridge Protocol: the Navio-side consensus lives
on the [`nbp-prototype`](https://github.com/nav-io/navio-core/tree/nbp-prototype)
branch of `navio-core`; this directory holds the Ethereum side and the devnet
tooling. The `navio-core` commit this was built against is pinned in
[`NAVIO_CORE_COMMIT`](NAVIO_CORE_COMMIT).

## Layout

| Path | Contents |
|---|---|
| `contracts/` | Foundry project: `NavioLightClient.sol` (EIP-2537 aggregate-BLS checkpoint verifier + committee rotation), `NavioBridgeVault.sol` (deposit/withdraw against finalized PegOutRoots), `lib/BLS.sol` (EIP-2537 wrappers + RFC 9380 hash-to-G2), `lib/NbpMerkle.sol` (byte-identical to the C++ tree), `TestERC20.sol`, `script/Deploy.s.sol`, and vector-driven tests |
| `vectors/` | `generate.py` emits `bls.json`, `merkle.json`, `checkpoint.json` — cross-implementation vectors shared by the Solidity, C++ and Python code |
| `devnet/nbpdev` | Devnet manager: anvil (Prague/EIP-2537) + Navio `blsctregtest`, deploy, fund, mine, doctor |

## Quickstart

```sh
# 1. Toolchain check
prototype/devnet/nbpdev doctor

# 2. Regenerate the shared test vectors (needs py_ecc)
prototype/devnet/nbpdev vectors

# 3. Ethereum side: run the contract tests (needs foundry with Prague)
cd prototype/contracts && forge test --evm-version prague

# 4. Bring up the devnet and deploy
prototype/devnet/nbpdev eth up
prototype/devnet/nbpdev eth deploy      # writes ~/.nbpdev/default/eth/addresses.json
prototype/devnet/nbpdev eth status --json

# With a naviod on PATH (or NAVIOD=/path/to/naviod), also:
prototype/devnet/nbpdev up              # eth up + deploy + navio up
prototype/devnet/nbpdev navio mine 5

prototype/devnet/nbpdev down
```

## What the contract tests prove

`forge test --evm-version prague` (14 tests, all passing):

- **BLS/EIP-2537** — an aggregate min-pk signature over a domain-separated
  message verifies on-chain via the pairing precompile; `hashToG2` reproduces
  py_ecc's RFC 9380 output exactly; a tampered message is rejected.
- **NbpMerkle** — roots and proofs for trees of size 0–5 match the C++/Python
  construction byte for byte.
- **Light client** — committee-root check on init; a ⅔-weight checkpoint is
  accepted, its PegOutRoot recorded, and the committee rotates on the
  period-final epoch; underweight quorum, tampered roots and non-monotone
  epochs are rejected.
- **Vault** — deposit scale-alignment and peg-cap enforcement; a withdrawal
  proven against a finalized PegOutRoot pays out; double-withdrawal reverts.

## Integration debt (prototype)

These are the seams between this self-tested Ethereum side and live `naviod`:

1. **Signature scheme.** The contracts verify the **basic** aggregate scheme
   (aggregate pubkey by point-sum + single pairing, rogue-key-safe via the
   registration PoP), which is what DESIGN.md §5.4 specifies. The Navio-side
   `VerifyQuorum` currently uses the message-augmentation scheme; reconciling
   the two (switch checkpoint/attestation signing to basic) is the main wiring
   step.
2. **Hash-to-curve DST.** `NavioLightClient` takes the hash-to-curve DST as an
   init parameter; it must be set to the exact tag herumi/mcl uses in
   `BLS_ETH` mode for the checkpoint domain.
3. **Committee leaf encoding.** The light client hashes committee leaves over
   the **uncompressed** 128-byte G1 encoding; the Navio `CommitteeLeaf` uses
   the compressed 48-byte form (DESIGN §3.4). A relayer supplying both forms
   (with an on-chain recompression check) closes this.
4. **Relayer.** Not yet built: it would collect gossiped checkpoint signatures,
   assemble the aggregate, call `submitCheckpoint`, and drive `withdraw`.

None of this is audited or activated on any network — research prototype.
