// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";

/// @dev Drives the vault through randomized request / fulfill / claim / cancel / yield flows
///      while tracking per-actor ledgers independently of the vault's global counters.
contract VaultHandler is Test {
    AsyncERC7540Vault public immutable vault;
    MockERC20 public immutable asset;
    address public immutable manager;
    address[] public actors;

    uint256 public ghostPending;
    uint256 public ghostReserves;
    uint256 public ghostVaultShares;

    constructor(AsyncERC7540Vault vault_, MockERC20 asset_, address manager_) {
        vault = vault_;
        asset = asset_;
        manager = manager_;

        actors.push(makeAddr("h-alice"));
        actors.push(makeAddr("h-bob"));
        actors.push(makeAddr("h-carol"));

        for (uint256 i; i < actors.length; ++i) {
            asset.mint(actors[i], 1e36);
            vm.prank(actors[i]);
            asset.approve(address(vault), type(uint256).max);
        }
        asset.mint(manager, 1e36);
        vm.prank(manager);
        asset.approve(address(vault), type(uint256).max);
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function requestDeposit(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 bal = asset.balanceOf(a);
        if (bal == 0) return;
        uint256 amt = bound(uint256(amount), 1, bal);

        vm.prank(a);
        try vault.requestDeposit(amt, a, a) {
            ghostPending += amt;
        } catch { }
    }

    function cancelDeposit(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        uint256 pending = vault.pendingDepositAssets(a);
        if (pending == 0) return;

        vm.prank(a);
        try vault.cancelDepositRequest(a) {
            ghostPending -= pending;
        } catch { }
    }

    function fulfillDeposits(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        uint256 pendingBefore = vault.pendingDepositAssets(a);
        if (pendingBefore == 0) return;
        uint256 sharesBefore = vault.claimableDepositShares(a);

        vm.prank(manager);
        try vault.fulfillDeposits(_single(a)) {
            ghostPending -= (pendingBefore - vault.pendingDepositAssets(a));
            ghostVaultShares += (vault.claimableDepositShares(a) - sharesBefore);
        } catch { }
    }

    function claimDepositByAssets(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 claimable = vault.claimableDepositAssets(a);
        if (claimable == 0) return;
        uint256 amt = bound(uint256(amount), 1, claimable);
        uint256 sharesBefore = vault.claimableDepositShares(a);

        vm.prank(a);
        try vault.deposit(amt, a) {
            ghostVaultShares -= (sharesBefore - vault.claimableDepositShares(a));
        } catch { }
    }

    function claimDepositByShares(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 claimable = vault.claimableDepositShares(a);
        if (claimable == 0) return;
        uint256 amt = bound(uint256(amount), 1, claimable);
        uint256 sharesBefore = vault.claimableDepositShares(a);

        vm.prank(a);
        try vault.mint(amt, a) {
            ghostVaultShares -= (sharesBefore - vault.claimableDepositShares(a));
        } catch { }
    }

    function requestRedeem(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 bal = vault.balanceOf(a);
        if (bal == 0) return;
        uint256 amt = bound(uint256(amount), 1, bal);

        vm.prank(a);
        try vault.requestRedeem(amt, a, a) {
            ghostVaultShares += amt;
        } catch { }
    }

    function cancelRedeem(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        uint256 pending = vault.pendingRedeemShares(a);
        if (pending == 0) return;

        vm.prank(a);
        try vault.cancelRedeemRequest(a) {
            ghostVaultShares -= pending;
        } catch { }
    }

    function fulfillRedeems(uint256 actorSeed) external {
        address a = _actor(actorSeed);
        uint256 pending = vault.pendingRedeemShares(a);
        if (pending == 0) return;
        uint256 assetsBefore = vault.claimableRedeemAssets(a);

        vm.prank(manager);
        try vault.fulfillRedeems(_single(a)) {
            if (vault.pendingRedeemShares(a) == 0) {
                ghostVaultShares -= pending;
                ghostReserves += (vault.claimableRedeemAssets(a) - assetsBefore);
            }
        } catch { }
    }

    function claimRedeemByShares(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 claimable = vault.claimableRedeemShares(a);
        if (claimable == 0) return;
        uint256 amt = bound(uint256(amount), 1, claimable);
        uint256 assetsBefore = vault.claimableRedeemAssets(a);

        vm.prank(a);
        try vault.redeem(amt, a, a) {
            ghostReserves -= (assetsBefore - vault.claimableRedeemAssets(a));
        } catch { }
    }

    function claimRedeemByAssets(uint256 actorSeed, uint96 amount) external {
        address a = _actor(actorSeed);
        uint256 claimable = vault.claimableRedeemAssets(a);
        if (claimable == 0) return;
        uint256 amt = bound(uint256(amount), 1, claimable);
        uint256 assetsBefore = vault.claimableRedeemAssets(a);

        vm.prank(a);
        try vault.withdraw(amt, a, a) {
            ghostReserves -= (assetsBefore - vault.claimableRedeemAssets(a));
        } catch { }
    }

    function reportYield(uint96 amount) external {
        uint256 amt = bound(uint256(amount), 1, 1e12);
        vm.prank(manager);
        try vault.reportYield(amt) { } catch { }
    }

    function _single(address account) internal pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }
}

contract AsyncERC7540VaultInvariantTest is Test {
    MockERC20 internal asset;
    AsyncERC7540Vault internal vault;
    VaultHandler internal handler;

    address internal manager;

    function setUp() public {
        manager = makeAddr("manager");
        asset = new MockERC20("Mock USD", "mUSD");
        vault = new AsyncERC7540Vault(IERC20(address(asset)), "Async Vault", "avUSD", address(this), manager);
        handler = new VaultHandler(vault, asset, manager);

        targetContract(address(handler));
    }

    /// @notice The vault can always cover every pending deposit and reserved redemption.
    function invariant_solvent() public view {
        uint256 liabilities = vault.totalPendingDepositAssets() + vault.redeemReserves();
        assertGe(asset.balanceOf(address(vault)), liabilities, "insolvent");
        // totalAssets must never underflow.
        vault.totalAssets();
    }

    /// @notice Global pending counter equals the sum tracked per actor.
    function invariant_pendingAccounting() public view {
        assertEq(vault.totalPendingDepositAssets(), handler.ghostPending(), "pending mismatch");
    }

    /// @notice Global reserve counter equals the sum tracked per actor.
    function invariant_reserveAccounting() public view {
        assertEq(vault.redeemReserves(), handler.ghostReserves(), "reserve mismatch");
    }

    /// @notice The vault's own share balance is exactly escrowed redeems + unclaimed deposit shares.
    function invariant_escrowedShares() public view {
        assertEq(vault.balanceOf(address(vault)), handler.ghostVaultShares(), "escrow mismatch");
    }

    /// @notice The vault never holds fewer shares than it escrows.
    function invariant_supplyCoversEscrow() public view {
        assertGe(vault.totalSupply(), vault.balanceOf(address(vault)), "supply < escrow");
    }
}
