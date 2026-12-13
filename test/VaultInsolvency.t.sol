// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";

/// @dev Token whose balance can shrink, modelling a negative rebase or a token-level slash.
contract LossyERC20 is ERC20 {
    constructor() ERC20("Lossy USD", "lUSD") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function slash(address account, uint256 amount) external {
        _burn(account, amount);
    }
}

/// @notice Regression suite for losses larger than NAV.
///
///         A public report claimed that `totalAssets()` underflows (panic 0x11) after any
///         balance drop, bricking `fulfillDeposits` and `fulfillRedeems`. The first half was
///         reproducible: a loss larger than NAV made the checked subtraction revert. This
///         suite pins the hardened behaviour: NAV floors at zero, the deficit is reported by
///         `navShortfall()`, and fulfillment functions never panic.
contract AsyncERC7540VaultInsolvencyTest is Test {
    LossyERC20 internal asset;
    AsyncERC7540Vault internal vault;

    address internal alice;
    address internal bob;
    address internal manager;

    uint256 internal constant ONE = 1e18;

    uint256 internal pending;
    uint256 internal reserves;
    uint256 internal navBefore;

    function setUp() public {
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        manager = makeAddr("manager");

        asset = new LossyERC20();
        vault = new AsyncERC7540Vault(IERC20(address(asset)), "Async Vault", "avUSD", address(this), manager);

        _fundAndApprove(alice, 1_000_000 * ONE);
        _fundAndApprove(bob, 1_000_000 * ONE);
        _fundAndApprove(manager, 1_000_000 * ONE);

        _seed();
    }

    // ---------------------------------------------------------------------
    // Views never panic
    // ---------------------------------------------------------------------

    function testLossAboveNavFloorsNavAndReportsShortfall() public {
        _setVaultBalance(pending + reserves - 1);

        assertEq(vault.totalAssets(), 0, "NAV floors at zero");
        assertEq(vault.navShortfall(), 1, "one wei deficit");
    }

    function testLossBelowNavSimplyReducesNav() public {
        uint256 halfNav = navBefore / 2;
        _setVaultBalance(pending + reserves + halfNav);

        assertEq(vault.totalAssets(), halfNav, "NAV reflects the loss");
        assertEq(vault.navShortfall(), 0, "still solvent");
    }

    function testFuzzTotalAssetsNeverReverts(uint96 rawBalance) public {
        _setVaultBalance(uint256(rawBalance));

        uint256 liabilities = pending + reserves;
        uint256 expectedNav = uint256(rawBalance) > liabilities ? uint256(rawBalance) - liabilities : 0;
        uint256 expectedShortfall = liabilities > uint256(rawBalance) ? liabilities - uint256(rawBalance) : 0;

        assertEq(vault.totalAssets(), expectedNav, "floored NAV");
        assertEq(vault.navShortfall(), expectedShortfall, "shortfall");
    }

    // ---------------------------------------------------------------------
    // Fulfillments no longer panic
    // ---------------------------------------------------------------------

    function testFulfillmentsDoNotPanicAfterLossAboveNav() public {
        _setVaultBalance(pending + reserves - 1);

        // Redemptions convert to zero assets while insolvent, so they stay pending and
        // remain cancellable instead of reverting.
        uint256 pendingBefore = vault.pendingRedeemShares(alice);
        uint256 claimableSharesBefore = vault.claimableRedeemShares(alice);
        uint256 claimableAssetsBefore = vault.claimableRedeemAssets(alice);

        vm.prank(manager);
        vault.fulfillRedeems(_single(alice));
        assertEq(vault.pendingRedeemShares(alice), pendingBefore, "redeem stays pending");
        assertEq(vault.claimableRedeemShares(alice), claimableSharesBefore, "no new claim ticket");
        assertEq(vault.claimableRedeemAssets(alice), claimableAssetsBefore, "no assets reserved");

        // Deposits can still be fulfilled. At NAV zero this is a recapitalization: the
        // incoming assets first cover the deficit, then back the new shares.
        vm.prank(manager);
        vault.fulfillDeposits(_single(bob));
        assertGt(vault.claimableDepositShares(bob), 0, "deposit fulfilled");
        assertEq(vault.navShortfall(), 0, "deficit covered by the deposit");
    }

    function testPendingDepositRemainsCancellableDuringShortfall() public {
        _setVaultBalance(pending + reserves - 1);

        uint256 before = asset.balanceOf(bob);
        vm.prank(bob);
        vault.cancelDepositRequest(bob);
        assertEq(asset.balanceOf(bob) - before, pending, "bob recovered pending assets");
    }

    function testRecapitalizationRestoresNav() public {
        _setVaultBalance(pending + reserves - 1);
        assertEq(vault.navShortfall(), 1, "insolvent");

        vm.prank(manager);
        vault.reportYield(navBefore + 1);

        assertEq(vault.navShortfall(), 0, "solvent again");
        assertEq(vault.totalAssets(), navBefore, "original NAV restored");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _seed() internal {
        // Alice deposits 1000 and claims shares.
        vm.prank(alice);
        vault.requestDeposit(1_000 * ONE, alice, alice);
        vm.prank(manager);
        vault.fulfillDeposits(_single(alice));
        vm.prank(alice);
        vault.deposit(1_000 * ONE, alice);

        // Bob has a pending deposit of 500.
        vm.prank(bob);
        vault.requestDeposit(500 * ONE, bob, bob);

        // Alice redeems ~200 assets worth of shares; that becomes a redemption reserve.
        uint256 redeemShares = vault.convertToShares(200 * ONE);
        vm.prank(alice);
        vault.requestRedeem(redeemShares, alice, alice);
        vm.prank(manager);
        vault.fulfillRedeems(_single(alice));

        // Alice leaves a second redemption pending.
        uint256 secondShares = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        vault.requestRedeem(secondShares, alice, alice);

        pending = vault.totalPendingDepositAssets();
        reserves = vault.redeemReserves();
        navBefore = asset.balanceOf(address(vault)) - pending - reserves;
    }

    /// @dev Move the vault's balance to `target` with a real mint/slash, not a storage cheat.
    function _setVaultBalance(uint256 target) internal {
        uint256 current = asset.balanceOf(address(vault));
        if (current > target) {
            asset.slash(address(vault), current - target);
        } else if (current < target) {
            asset.mint(address(vault), target - current);
        }
    }

    function _fundAndApprove(address account, uint256 amount) internal {
        asset.mint(account, amount);
        vm.prank(account);
        asset.approve(address(vault), type(uint256).max);
    }

    function _single(address account) internal pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }
}
