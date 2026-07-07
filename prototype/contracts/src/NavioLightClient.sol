// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {BLS} from "./lib/BLS.sol";
import {NbpMerkle} from "./lib/NbpMerkle.sol";

/// @title NavioLightClient
/// @notice On-chain light client of Navio consensus (navio-bridge-protocol
/// DESIGN.md §5.4). It follows the guardian committee and accepts aggregate
/// BLS checkpoints, exposing each finalized epoch's PegOutRoot so the vault
/// can authorize withdrawals. Sound against the same <⅓-equivocation
/// assumption as Navio-side finality; monotone in epoch, so it can never be
/// rolled back.
///
/// Prototype scope: the committee is bootstrapped by a trusted `initialize`
/// (production would anchor it to an SPP-verified genesis). Committee members
/// are stored as uncompressed EIP-2537 G1 points so the aggregate signer key
/// is a cheap point-sum; the committee Merkle root the LC checks a checkpoint
/// against is computed over the same uncompressed encoding (the relayer must
/// use a matching leaf encoding on the Navio side).
contract NavioLightClient {
    struct Member {
        bytes pk; // 128-byte uncompressed G1 (EIP-2537)
        uint64 bond;
    }

    struct CheckpointFields {
        uint64 epoch;
        bytes32 blockHash;
        uint64 height;
        bytes32 committeeRoot; // committee for the *next* period on a period-final checkpoint, else current
        bytes32 pegOutRoot;
    }

    bytes32 public chainId; // Navio genesis block hash
    bytes public hashToCurveDst; // BLS hash-to-curve DST matching the Navio signer
    uint32 public epochsPerPeriod;

    uint64 public currentPeriod;
    bytes32 public currentCommitteeRoot; // root the current committee's members hash to
    Member[] private committee;
    uint64 public totalWeight;

    uint64 public latestFinalizedEpoch;
    bool public initialized;

    // epoch => committed PegOutRoot (0 if none).
    mapping(uint64 => bytes32) public pegOutRoot;
    mapping(uint64 => bytes32) public finalizedBlockHash;

    event CommitteeRotated(uint64 indexed period, bytes32 committeeRoot);
    event CheckpointAccepted(uint64 indexed epoch, bytes32 blockHash, bytes32 pegOutRoot);

    /// @dev "NAVIO-NBP-V1-CKPT" — prepended to cp_bytes before hashing, mirroring
    /// the Navio consensus verifier's DST_CKPT domain.
    bytes internal constant DST_CKPT = "NAVIO-NBP-V1-CKPT";

    function initialize(
        bytes32 _chainId,
        bytes calldata _hashToCurveDst,
        uint32 _epochsPerPeriod,
        uint64 _period0,
        Member[] calldata _committee,
        uint64 _genesisEpoch
    ) external {
        require(!initialized, "already initialized");
        require(_committee.length > 0, "empty committee");
        chainId = _chainId;
        hashToCurveDst = _hashToCurveDst;
        epochsPerPeriod = _epochsPerPeriod;
        currentPeriod = _period0;
        latestFinalizedEpoch = _genesisEpoch;
        _setCommittee(_committee);
        currentCommitteeRoot = _committeeRoot(_committee);
        initialized = true;
        emit CommitteeRotated(_period0, currentCommitteeRoot);
    }

    /// @notice cp_bytes (144 bytes) exactly as signed on Navio (§3.2).
    function checkpointBytes(CheckpointFields calldata cp) public view returns (bytes memory) {
        return abi.encodePacked(
            chainId,
            cp.epoch, // uint64 -> 8 bytes big-endian
            cp.blockHash,
            cp.height,
            cp.committeeRoot,
            cp.pegOutRoot
        );
    }

    /// @notice Verify and record a checkpoint. Epochs must strictly increase;
    /// signer weight must reach ⅔ of the committee's total bond; the aggregate
    /// signature must verify. On a period-final checkpoint the committee root
    /// rotates to the embedded next-committee root.
    function submitCheckpoint(
        CheckpointFields calldata cp,
        bytes calldata bitfield,
        bytes calldata aggSig
    ) external {
        require(initialized, "not initialized");
        require(cp.epoch > latestFinalizedEpoch, "epoch not increasing");
        require(bitfield.length == (committee.length + 7) / 8, "bad bitfield length");

        // Aggregate the selected signer keys and sum their weight.
        bytes memory pkAgg;
        uint64 weight = 0;
        bool first = true;
        for (uint256 i = 0; i < committee.length; i++) {
            if ((uint8(bitfield[i / 8]) >> (i % 8)) & 1 == 1) {
                weight += committee[i].bond;
                pkAgg = first ? committee[i].pk : BLS.g1Add(pkAgg, committee[i].pk);
                first = false;
            }
        }
        // Trailing bits beyond the committee must be zero.
        for (uint256 i = committee.length; i < bitfield.length * 8; i++) {
            require((uint8(bitfield[i / 8]) >> (i % 8)) & 1 == 0, "stray bitfield bit");
        }
        require(!first, "empty signer set");
        require(uint256(weight) * 3 >= uint256(totalWeight) * 2, "weight below 2/3");

        bytes memory message = abi.encodePacked(DST_CKPT, checkpointBytes(cp));
        require(BLS.verify(pkAgg, message, aggSig, hashToCurveDst), "bad aggregate signature");

        latestFinalizedEpoch = cp.epoch;
        pegOutRoot[cp.epoch] = cp.pegOutRoot;
        finalizedBlockHash[cp.epoch] = cp.blockHash;
        emit CheckpointAccepted(cp.epoch, cp.blockHash, cp.pegOutRoot);

        // Period-final checkpoint carries the next committee's root.
        if ((cp.epoch + 1) % epochsPerPeriod == 0) {
            currentCommitteeRoot = cp.committeeRoot;
            currentPeriod += 1;
            emit CommitteeRotated(currentPeriod, currentCommitteeRoot);
        }
    }

    /// @notice Install the committee whose members hash to the current
    /// committee root (rotated in by the previous period's final checkpoint).
    function submitCommittee(Member[] calldata members) external {
        require(initialized, "not initialized");
        require(_committeeRoot(members) == currentCommitteeRoot, "committee root mismatch");
        _setCommittee(members);
    }

    function committeeSize() external view returns (uint256) {
        return committee.length;
    }

    function _setCommittee(Member[] calldata members) internal {
        delete committee;
        uint64 w = 0;
        for (uint256 i = 0; i < members.length; i++) {
            require(members[i].pk.length == 128, "bad pk length");
            committee.push(Member({pk: members[i].pk, bond: members[i].bond}));
            w += members[i].bond;
        }
        totalWeight = w;
    }

    /// @dev Committee Merkle root over leaves `pk(128) ‖ bond(u64 BE)`, sorted
    /// ascending by pk (the canonical bitfield order). NbpMerkle construction.
    function _committeeRoot(Member[] calldata members) internal pure returns (bytes32) {
        uint256 n = members.length;
        if (n == 0) return NbpMerkle.emptyRoot();
        bytes32[] memory level = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            level[i] = NbpMerkle.leafHash(abi.encodePacked(members[i].pk, members[i].bond));
        }
        while (n > 1) {
            uint256 m = 0;
            for (uint256 i = 0; i + 1 < n; i += 2) {
                level[m++] = NbpMerkle.innerHash(level[i], level[i + 1]);
            }
            if (n % 2 == 1) {
                level[m++] = level[n - 1];
            }
            n = m;
        }
        return level[0];
    }
}
