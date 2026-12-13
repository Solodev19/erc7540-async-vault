// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";
import { MockERC20 } from "../test/mocks/MockERC20.sol";

/// @notice Narrated end-to-end demo of the async ERC-7540 vault on a local chain.
///         Runs the full lifecycle twice: async deposit (request -> fulfill -> claim) and
///         async redeem (request -> fulfill -> claim), with a yield report in between.
/// @dev Run against Anvil:
///
///   OWNER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 \
///   forge script script/LocalDemo.s.sol:LocalDemo \
///     --rpc-url http://127.0.0.1:8545 \
///     --private-key 0xac0974... --broadcast -vv
contract LocalDemo is Script {
    uint256 internal constant ONE_ASSET = 1e18;
    uint256 internal constant ONE_SHARE = 1e21; // 18 asset decimals + _decimalsOffset() = 3

    uint256 internal constant DEPOSIT_ASSETS = 100_000 * ONE_ASSET;
    uint256 internal constant YIELD_ASSETS = 10_000 * ONE_ASSET;

    function run() external {
        address owner = vm.envAddress("OWNER");

        vm.startBroadcast();

        // 1. Demo ERC-20 + the async vault (owner is also the request manager).
        MockERC20 asset = new MockERC20("Mock USD", "mUSD");
        asset.mint(owner, 1_000_000 * ONE_ASSET);
        AsyncERC7540Vault vault =
            new AsyncERC7540Vault(IERC20(address(asset)), "Async ERC-7540 Vault", "a7540", owner, owner);
        asset.approve(address(vault), type(uint256).max);

        console2.log("");
        console2.log("=== Async ERC-7540 vault ===");
        console2.log("Mock asset:  ", address(asset));
        console2.log("Vault:       ", address(vault));
        console2.log("owner/manager:", owner);
        console2.log("share token (ERC-7575 share()):", vault.share());
        console2.log("asset decimals / share decimals:", uint256(asset.decimals()), uint256(vault.decimals()));

        // -----------------------------------------------------------------
        // Phase 1: asynchronous deposit
        // -----------------------------------------------------------------
        console2.log("");
        console2.log("--- Phase 1: async deposit ---");
        console2.log("asset balance before deposit:", asset.balanceOf(owner) / ONE_ASSET);

        vault.requestDeposit(DEPOSIT_ASSETS, owner, owner);
        console2.log("requested deposit:          ", DEPOSIT_ASSETS / ONE_ASSET, "mUSD");
        console2.log("pending deposit:            ", vault.pendingDepositRequest(0, owner) / ONE_ASSET, "mUSD");
        console2.log("claimable before fulfill:   ", vault.claimableDepositRequest(0, owner) / ONE_ASSET, "mUSD");
        console2.log("share balance before claim: ", vault.balanceOf(owner) / ONE_SHARE);

        address[] memory one = new address[](1);
        one[0] = owner;
        vault.fulfillDeposits(one);
        console2.log("claimable after fulfill:    ", vault.claimableDepositRequest(0, owner) / ONE_ASSET, "mUSD");
        console2.log("claimable shares:           ", vault.claimableDepositShares(owner) / ONE_SHARE);

        uint256 shares = vault.deposit(DEPOSIT_ASSETS, owner, owner);
        console2.log("claimed shares:             ", shares / ONE_SHARE);
        console2.log("share balance after claim:  ", vault.balanceOf(owner) / ONE_SHARE);
        console2.log("vault totalAssets:          ", vault.totalAssets() / ONE_ASSET, "mUSD");

        // -----------------------------------------------------------------
        // Phase 2: manager reports yield, share price goes up
        // -----------------------------------------------------------------
        console2.log("");
        console2.log("--- Phase 2: manager reports yield ---");
        asset.mint(owner, YIELD_ASSETS);
        vault.reportYield(YIELD_ASSETS);
        console2.log("yield reported:             ", YIELD_ASSETS / ONE_ASSET, "mUSD");
        console2.log("vault totalAssets after yield:", vault.totalAssets() / ONE_ASSET, "mUSD");
        console2.log("totalSupply (shares):       ", vault.totalSupply() / ONE_SHARE);

        // -----------------------------------------------------------------
        // Phase 3: asynchronous redeem
        // -----------------------------------------------------------------
        console2.log("");
        console2.log("--- Phase 3: async redeem ---");
        uint256 redeemShares = shares / 2;
        vault.requestRedeem(redeemShares, owner, owner);
        console2.log("requested redeem (shares):  ", redeemShares / ONE_SHARE);
        console2.log("pending redeem (shares):    ", vault.pendingRedeemRequest(0, owner) / ONE_SHARE);

        vault.fulfillRedeems(one);
        console2.log("claimable redeem (shares):  ", vault.claimableRedeemRequest(0, owner) / ONE_SHARE);

        uint256 assetsOut = vault.redeem(redeemShares, owner, owner);
        console2.log("assets received on redeem:  ", assetsOut / ONE_ASSET, "mUSD");
        console2.log("asset balance after redeem: ", asset.balanceOf(owner) / ONE_ASSET, "mUSD");
        console2.log("remaining share balance:    ", vault.balanceOf(owner) / ONE_SHARE);
        console2.log("remaining vault totalAssets:", vault.totalAssets() / ONE_ASSET, "mUSD");

        // Machine-readable footer so the shell driver can query the real chain.
        console2.log(string.concat("demo.asset=", vm.toString(address(asset))));
        console2.log(string.concat("demo.vault=", vm.toString(address(vault))));

        vm.stopBroadcast();
    }
}
