// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {NavioLightClient} from "../src/NavioLightClient.sol";
import {NavioBridgeVault} from "../src/NavioBridgeVault.sol";
import {TestERC20} from "../src/TestERC20.sol";

contract LightClientVaultTest is Test {
    using stdJson for string;

    NavioLightClient lc;
    string j;

    function setUp() public {
        j = vm.readFile("../vectors/checkpoint.json");
        lc = new NavioLightClient();

        NavioLightClient.Member[] memory committee = _committee();
        lc.initialize(
            j.readBytes32(".chain_id"),
            j.readBytes(".dst"),
            uint32(j.readUint(".epochs_per_period")),
            /*period0=*/ 0,
            committee,
            /*genesisEpoch=*/ 0
        );
    }

    function _committee() internal view returns (NavioLightClient.Member[] memory) {
        uint256 n = 3;
        NavioLightClient.Member[] memory c = new NavioLightClient.Member[](n);
        for (uint256 i = 0; i < n; i++) {
            string memory b = string.concat(".committee[", vm.toString(i), "]");
            c[i] = NavioLightClient.Member({pk: j.readBytes(string.concat(b, ".pk")), bond: uint64(j.readUint(string.concat(b, ".bond")))});
        }
        return c;
    }

    function _cp() internal view returns (NavioLightClient.CheckpointFields memory) {
        return NavioLightClient.CheckpointFields({
            epoch: uint64(j.readUint(".checkpoint.epoch")),
            blockHash: j.readBytes32(".checkpoint.block_hash"),
            height: uint64(j.readUint(".checkpoint.height")),
            committeeRoot: j.readBytes32(".checkpoint.committee_root"),
            pegOutRoot: j.readBytes32(".checkpoint.pegout_root")
        });
    }

    function testInitializedCommitteeRootMatchesVector() public view {
        assertEq(lc.currentCommitteeRoot(), j.readBytes32(".committee_root"));
        assertEq(lc.totalWeight(), 300);
        assertEq(lc.committeeSize(), 3);
    }

    function testSubmitCheckpointAcceptsQuorum() public {
        lc.submitCheckpoint(_cp(), j.readBytes(".bitfield"), j.readBytes(".agg_sig"));
        assertEq(lc.latestFinalizedEpoch(), 2);
        assertEq(lc.pegOutRoot(2), j.readBytes32(".checkpoint.pegout_root"));
        // Epoch 2 is period-final (3 epochs/period), so the committee rotates.
        assertEq(lc.currentPeriod(), 1);
    }

    function testUnderweightQuorumRejected() public {
        // Bitfield with a single signer (100 of 300 < 2/3) — even with a valid
        // aggregate it must fail the weight check first.
        bytes memory oneSigner = hex"01";
        vm.expectRevert(bytes("weight below 2/3"));
        lc.submitCheckpoint(_cp(), oneSigner, j.readBytes(".agg_sig"));
    }

    function testTamperedRootRejected() public {
        NavioLightClient.CheckpointFields memory cp = _cp();
        cp.pegOutRoot = bytes32(uint256(cp.pegOutRoot) ^ 1);
        vm.expectRevert(bytes("bad aggregate signature"));
        lc.submitCheckpoint(cp, j.readBytes(".bitfield"), j.readBytes(".agg_sig"));
    }

    function testMonotoneEpochRejected() public {
        lc.submitCheckpoint(_cp(), j.readBytes(".bitfield"), j.readBytes(".agg_sig"));
        vm.expectRevert(bytes("epoch not increasing"));
        lc.submitCheckpoint(_cp(), j.readBytes(".bitfield"), j.readBytes(".agg_sig"));
    }

    // --- vault ---

    function testDepositAndWithdraw() public {
        // Finalize the epoch carrying the peg-out root.
        lc.submitCheckpoint(_cp(), j.readBytes(".bitfield"), j.readBytes(".agg_sig"));

        NavioBridgeVault vault = new NavioBridgeVault(address(lc), 31337);
        TestERC20 token = new TestERC20();
        // 18-decimal token: scale 10^10, cap large.
        vault.configureToken(address(token), 1_000_000e18);

        // A real deposit escrows funds (bumps totalLocked) so the later
        // withdrawal of 20 u64 units (20 * 10^10 base) can be paid out.
        token.mint(address(this), 1_000e18);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(address(token), 1e18, bytes32(uint256(0xdead)));

        NavioBridgeVault.PegOutEvent memory ev = NavioBridgeVault.PegOutEvent({
            txid: j.readBytes32(".pegout.txid"),
            tokenId: j.readBytes32(".pegout.token_id"),
            amount: uint64(j.readUint(".pegout.amount")),
            ethRecipient: address(uint160(uint256(bytes32(j.readBytes(".pegout.eth_recipient"))) >> 96)),
            outIndex: uint32(j.readUint(".pegout.out_index")),
            token: address(token)
        });
        bytes32[] memory sib = j.readBytes32Array(".pegout.siblings");
        uint256[] memory dirsU = j.readUintArray(".pegout.directions");
        uint8[] memory dirs = new uint8[](dirsU.length);
        for (uint256 i = 0; i < dirsU.length; i++) dirs[i] = uint8(dirsU[i]);

        uint256 scale = vault.tokenScale(address(token));
        uint256 expected = uint256(ev.amount) * scale;
        address recipient = ev.ethRecipient;

        vault.withdraw(uint64(j.readUint(".checkpoint.epoch")), ev, sib, dirs);
        assertEq(token.balanceOf(recipient), expected, "recipient paid");

        // Double-withdraw is rejected.
        vm.expectRevert(bytes("already withdrawn"));
        vault.withdraw(uint64(j.readUint(".checkpoint.epoch")), ev, sib, dirs);
    }

    function testWithdrawUnfinalizedEpochRejected() public {
        NavioBridgeVault vault = new NavioBridgeVault(address(lc), 31337);
        TestERC20 token = new TestERC20();
        vault.configureToken(address(token), 1_000_000e18);
        NavioBridgeVault.PegOutEvent memory ev;
        ev.token = address(token);
        bytes32[] memory sib;
        uint8[] memory dirs;
        vm.expectRevert(bytes("epoch not finalized"));
        vault.withdraw(99, ev, sib, dirs);
    }

    function testDepositScaleAndCap() public {
        NavioBridgeVault vault = new NavioBridgeVault(address(lc), 31337);
        TestERC20 token = new TestERC20();
        vault.configureToken(address(token), 50e18);
        token.mint(address(this), 1_000e18);
        token.approve(address(vault), type(uint256).max);

        // Dust below scale (10^10) is rejected.
        vm.expectRevert(bytes("amount not scale-aligned"));
        vault.deposit(address(token), 1, bytes32(uint256(1)));

        // Over the cap is rejected.
        vm.expectRevert(bytes("peg cap exceeded"));
        vault.deposit(address(token), 51e18, bytes32(uint256(1)));

        // A clean deposit succeeds.
        vault.deposit(address(token), 10e18, bytes32(uint256(1)));
        assertEq(vault.totalLocked(address(token)), 10e18);
    }
}
