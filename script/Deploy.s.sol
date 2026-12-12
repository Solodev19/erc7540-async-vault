// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";

/// @notice Deploys an AsyncERC7540Vault.
/// @dev Required env var: ASSET. Optional: OWNER, MANAGER, VAULT_NAME, VAULT_SYMBOL.
///
/// Example:
///   ASSET=0x... OWNER=0x... MANAGER=0x... \
///   forge script script/Deploy.s.sol:Deploy --rpc-url $RPC_URL --broadcast
contract Deploy is Script {
    function run() external returns (AsyncERC7540Vault vault) {
        address asset = vm.envAddress("ASSET");
        address owner = vm.envOr("OWNER", msg.sender);
        address manager = vm.envOr("MANAGER", owner);
        string memory name = vm.envOr("VAULT_NAME", string("Async ERC-7540 Vault"));
        string memory symbol = vm.envOr("VAULT_SYMBOL", string("a7540"));

        vm.startBroadcast();
        vault = new AsyncERC7540Vault(IERC20(asset), name, symbol, owner, manager);
        vm.stopBroadcast();

        console2.log("AsyncERC7540Vault:", address(vault));
        console2.log("asset:", asset);
        console2.log("owner:", owner);
        console2.log("manager:", manager);
    }
}
