// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {NbpMerkle} from "./lib/NbpMerkle.sol";
import {NavioLightClient} from "./NavioLightClient.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
}

/// @title NavioBridgeVault
/// @notice Escrows ERC20 deposits and pays out withdrawals authorized by a
/// PegOutRoot finalized in the light client (navio-bridge-protocol §7.1/§8).
///
/// Amounts crossing the bridge are Navio-side u64 base units. The vault scales
/// each token so a deposit maps to a whole u64 amount and rejects dust
/// (§12.3), and enforces a per-token peg cap (locked <= cap) so corrupting the
/// committee is never profitable (DESIGN §11).
contract NavioBridgeVault {
    NavioLightClient public immutable lightClient;
    uint256 public immutable ethChainId;
    address public owner;

    // token => scale factor (10^(decimals-8)); 0 = not configured.
    mapping(address => uint256) public tokenScale;
    mapping(address => uint256) public totalLocked;
    mapping(address => uint256) public capPerToken;
    uint256 public nonce;

    // PegOut leaf hash => already withdrawn.
    mapping(bytes32 => bool) public withdrawn;

    event Deposit(
        bytes32 indexed depositId,
        address indexed token,
        uint64 amount,
        bytes32 claimCommit,
        uint256 nonce
    );
    event Withdrawal(address indexed token, address indexed to, uint64 amount, bytes32 leafHash);
    event TokenConfigured(address indexed token, uint256 scale, uint256 cap);

    /// @notice A peg-out event as accumulated on Navio (§3.4 leaf fields).
    struct PegOutEvent {
        bytes32 txid;
        bytes32 tokenId; // Navio-side wrapped token id (unused by the vault beyond the leaf)
        uint64 amount;
        address ethRecipient;
        uint32 outIndex;
        address token; // ERC20 to pay out (vault-local mapping from tokenId)
    }

    constructor(address _lightClient, uint256 _ethChainId) {
        lightClient = NavioLightClient(_lightClient);
        ethChainId = _ethChainId;
        owner = msg.sender;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    function configureToken(address token, uint256 cap) external onlyOwner {
        uint8 dec = IERC20(token).decimals();
        require(dec >= 8, "decimals < 8");
        tokenScale[token] = 10 ** (uint256(dec) - 8);
        capPerToken[token] = cap;
        emit TokenConfigured(token, tokenScale[token], cap);
    }

    /// @notice `deposit_id = keccak256(vault ‖ eth_chain_id ‖ nonce)` (§3.3).
    function computeDepositId(uint256 n) public view returns (bytes32) {
        return keccak256(abi.encodePacked(address(this), ethChainId, n));
    }

    /// @notice Escrow `amount` (token base units) and emit a Deposit the
    /// guardians attest. `claimCommit` commits to the Navio recipient.
    function deposit(address token, uint256 amount, bytes32 claimCommit) external returns (bytes32) {
        uint256 scale = tokenScale[token];
        require(scale != 0, "token not configured");
        require(amount % scale == 0, "amount not scale-aligned");
        uint256 u64amount = amount / scale;
        require(u64amount > 0 && u64amount <= type(uint64).max, "amount out of range");
        require(totalLocked[token] + amount <= capPerToken[token], "peg cap exceeded");

        require(IERC20(token).transferFrom(msg.sender, address(this), amount), "transferFrom failed");
        totalLocked[token] += amount;

        bytes32 depositId = computeDepositId(nonce);
        emit Deposit(depositId, token, uint64(u64amount), claimCommit, nonce);
        nonce += 1;
        return depositId;
    }

    /// @notice PegOut Merkle leaf (§3.4): txid ‖ token_id ‖ amount(u64 BE) ‖
    /// eth_recipient(20) ‖ out_index(u32 BE).
    function pegOutLeaf(PegOutEvent calldata ev) public pure returns (bytes memory) {
        return abi.encodePacked(ev.txid, ev.tokenId, ev.amount, ev.ethRecipient, ev.outIndex);
    }

    /// @notice Pay out a burn that is committed in a finalized epoch's
    /// PegOutRoot. Double-withdrawal is impossible (spent-leaf map).
    function withdraw(
        uint64 epoch,
        PegOutEvent calldata ev,
        bytes32[] calldata siblings,
        uint8[] calldata directions
    ) external {
        bytes32 root = lightClient.pegOutRoot(epoch);
        require(root != bytes32(0), "epoch not finalized");

        bytes memory leaf = pegOutLeaf(ev);
        bytes32 leafHash = keccak256(leaf);
        require(!withdrawn[leafHash], "already withdrawn");
        require(NbpMerkle.verify(root, leaf, siblings, directions), "bad merkle proof");

        withdrawn[leafHash] = true;
        uint256 scale = tokenScale[ev.token];
        require(scale != 0, "token not configured");
        uint256 amount = uint256(ev.amount) * scale;
        require(totalLocked[ev.token] >= amount, "insufficient locked");
        totalLocked[ev.token] -= amount;

        require(IERC20(ev.token).transfer(ev.ethRecipient, amount), "transfer failed");
        emit Withdrawal(ev.token, ev.ethRecipient, ev.amount, leafHash);
    }
}
