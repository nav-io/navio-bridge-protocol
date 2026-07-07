// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {NavioLightClient} from "../src/NavioLightClient.sol";
import {NavioBridgeVault} from "../src/NavioBridgeVault.sol";
import {TestERC20} from "../src/TestERC20.sol";

/// @notice Deploys the NBP devnet contracts. The light client is left
/// uninitialized here — `nbpdev` initializes it with the genesis committee
/// read from `getnbpcommittee` on the Navio regtest node. Env:
///   ETH_CHAIN_ID  (default 31337)
///   PEG_CAP       (default 1e30)
contract Deploy is Script {
    function run() external {
        uint256 ethChainId = vm.envOr("ETH_CHAIN_ID", uint256(31337));
        uint256 pegCap = vm.envOr("PEG_CAP", uint256(1e30));

        vm.startBroadcast();
        NavioLightClient lc = new NavioLightClient();
        NavioBridgeVault vault = new NavioBridgeVault(address(lc), ethChainId);
        TestERC20 token = new TestERC20();
        vault.configureToken(address(token), pegCap);
        token.mint(msg.sender, 1_000_000e18);
        vm.stopBroadcast();

        console.log("NavioLightClient", address(lc));
        console.log("NavioBridgeVault", address(vault));
        console.log("TestERC20", address(token));
    }
}
