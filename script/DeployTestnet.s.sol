// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";
import { MockERC20 } from "../test/mocks/MockERC20.sol";

/// @notice One-shot testnet demo: deploys a mock ERC-20 asset and an AsyncERC7540Vault,
///         and mints demo tokens to the owner so the lifecycle can be exercised.
/// @dev Required env vars: OWNER (and usually MANAGER). Optional: VAULT_NAME, VAULT_SYMBOL.
///
///   OWNER=0x... MANAGER=0x... \
///   forge script script/DeployTestnet.s.sol:DeployTestnet \
///     --rpc-url $RPC_URL --private-key $PRIVATE_KEY --broadcast
contract DeployTestnet is Script {
    function run() external returns (MockERC20 asset, AsyncERC7540Vault vault) {
        address owner = vm.envAddress("OWNER");
        address manager = vm.envOr("MANAGER", owner);
        string memory name = vm.envOr("VAULT_NAME", string("Async ERC-7540 Vault"));
        string memory symbol = vm.envOr("VAULT_SYMBOL", string("a7540"));

        vm.startBroadcast();
        asset = new MockERC20("Mock USD", "mUSD");
        asset.mint(owner, 1_000_000e18);
        vault = new AsyncERC7540Vault(IERC20(address(asset)), name, symbol, owner, manager);
        vm.stopBroadcast();

        console2.log("MockERC20:", address(asset));
        console2.log("AsyncERC7540Vault:", address(vault));
        console2.log("owner:", owner);
        console2.log("manager:", manager);
        console2.log("demo tokens minted to owner:", uint256(1_000_000e18));
    }
}
