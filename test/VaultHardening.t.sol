// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";

/// @dev ERC-20 that burns a fee out of every transfer, used to prove the vault only
///      credits assets that actually arrive.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public immutable feeBps;
    address public constant SINK = address(0xdead);

    constructor(string memory name_, string memory symbol_, uint256 feeBps_) ERC20(name_, symbol_) {
        feeBps = feeBps_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && feeBps > 0) {
            uint256 fee = value * feeBps / 10_000;
            if (fee > 0) {
                super._update(from, SINK, fee);
                value -= fee;
            }
        }
        super._update(from, to, value);
    }
}

contract AsyncERC7540VaultHardeningTest is Test {
    MockERC20 internal asset;
    AsyncERC7540Vault internal vault;

    address internal alice;
    address internal bob;
    address internal manager;

    uint256 internal constant ONE = 1e18;

    function setUp() public {
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        manager = makeAddr("manager");

        asset = new MockERC20("Mock USD", "mUSD");
        vault = new AsyncERC7540Vault(IERC20(address(asset)), "Async Vault", "avUSD", address(this), manager);

        _fundAndApprove(alice, 1_000_000 * ONE);
        _fundAndApprove(bob, 1_000_000 * ONE);
        _fundAndApprove(manager, 1_000_000 * ONE);
    }

    // ---------------------------------------------------------------------
    // Ownership
    // ---------------------------------------------------------------------

    function testOwnershipTransferIsTwoStep() public {
        address newOwner = makeAddr("newOwner");

        vault.transferOwnership(newOwner);
        assertEq(vault.owner(), address(this), "old owner retains control");
        assertEq(vault.pendingOwner(), newOwner, "pending owner recorded");

        vm.prank(newOwner);
        vault.acceptOwnership();

        assertEq(vault.owner(), newOwner, "ownership moved");
        assertEq(vault.pendingOwner(), address(0), "pending owner cleared");
    }

    function testOnlyPendingOwnerCanAcceptOwnership() public {
        address newOwner = makeAddr("newOwner");
        vault.transferOwnership(newOwner);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        vault.acceptOwnership();

        assertEq(vault.owner(), address(this), "ownership unchanged");
    }

    // ---------------------------------------------------------------------
    // Cancellation
    // ---------------------------------------------------------------------

    function testCancelPendingDepositReturnsAssets() public {
        vm.prank(alice);
        vault.requestDeposit(100 * ONE, alice, alice);

        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        uint256 refunded = vault.cancelDepositRequest(alice);

        assertEq(refunded, 100 * ONE, "refund amount");
        assertEq(asset.balanceOf(alice), before + 100 * ONE, "assets returned");
        assertEq(vault.pendingDepositAssets(alice), 0, "pending cleared");
        assertEq(vault.totalPendingDepositAssets(), 0, "total pending cleared");
        assertEq(vault.totalAssets(), 0, "NAV unaffected");
    }

    function testCancelPendingRedeemReturnsShares() public {
        uint256 shares = _seedShares(alice, 1_000 * ONE);

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        assertEq(vault.balanceOf(alice), 0, "shares escrowed");

        vm.prank(alice);
        uint256 returned = vault.cancelRedeemRequest(alice);

        assertEq(returned, shares, "shares returned");
        assertEq(vault.balanceOf(alice), shares, "balance restored");
        assertEq(vault.pendingRedeemShares(alice), 0, "pending cleared");
    }

    function testOperatorCanCancel() public {
        vm.prank(alice);
        vault.setOperator(bob, true);

        vm.prank(bob);
        vault.requestDeposit(50 * ONE, alice, alice);

        vm.prank(bob);
        uint256 refunded = vault.cancelDepositRequest(alice);

        assertEq(refunded, 50 * ONE, "operator cancelled deposit");
        assertEq(asset.balanceOf(alice), 1_000_000 * ONE, "assets back to controller");
    }

    function testUnauthorizedCancelReverts() public {
        vm.prank(alice);
        vault.requestDeposit(10 * ONE, alice, alice);

        vm.prank(bob);
        vm.expectRevert(AsyncERC7540Vault.Unauthorized.selector);
        vault.cancelDepositRequest(alice);
    }

    function testCancelWithNothingPendingReverts() public {
        vm.prank(alice);
        vm.expectRevert(AsyncERC7540Vault.ZeroAmount.selector);
        vault.cancelDepositRequest(alice);

        vm.prank(alice);
        vm.expectRevert(AsyncERC7540Vault.ZeroAmount.selector);
        vault.cancelRedeemRequest(alice);
    }

    // ---------------------------------------------------------------------
    // Batch fulfillment must never brick on dust
    // ---------------------------------------------------------------------

    function testFulfillDepositsSkipsDust() public {
        // Seed a tiny shareholder, then inflate NAV so a 1 wei deposit rounds to 0 shares.
        _seedShares(alice, 1);

        vm.prank(manager);
        vault.reportYield(1_000_000 * ONE);

        vm.prank(bob);
        vault.requestDeposit(1, bob, bob);

        // Fulfilling bob must not revert; his dust stays pending.
        vm.prank(manager);
        vault.fulfillDeposits(_single(bob));

        assertEq(vault.pendingDepositAssets(bob), 1, "dust left pending");
        assertEq(vault.claimableDepositShares(bob), 0, "no shares minted");

        vm.prank(bob);
        vault.cancelDepositRequest(bob);
        assertEq(vault.pendingDepositAssets(bob), 0, "dust reclaimed");
    }

    function testFulfillWithNoPendingIsNoOp() public {
        vm.prank(manager);
        vault.fulfillDeposits(_single(bob));
        vm.prank(manager);
        vault.fulfillRedeems(_single(bob));

        assertEq(vault.totalPendingDepositAssets(), 0, "nothing pending");
        assertEq(vault.redeemReserves(), 0, "no reserves");
    }

    // ---------------------------------------------------------------------
    // Batch conversion
    // ---------------------------------------------------------------------

    function testBatchFulfillDepositsUsesConsistentRate() public {
        _seedShares(alice, 1_000 * ONE);

        uint256 bobAssets = 500 * ONE;
        uint256 managerAssets = 250 * ONE;
        vm.prank(bob);
        vault.requestDeposit(bobAssets, bob, bob);
        vm.prank(manager);
        vault.requestDeposit(managerAssets, manager, manager);

        uint256 expectedBob = vault.convertToShares(bobAssets);
        uint256 expectedManager = vault.convertToShares(managerAssets);

        address[] memory batch = new address[](2);
        batch[0] = bob;
        batch[1] = manager;
        vm.prank(manager);
        vault.fulfillDeposits(batch);

        assertEq(vault.claimableDepositShares(bob), expectedBob, "first conversion exact");
        assertApproxEqAbs(vault.claimableDepositShares(manager), expectedManager, 1, "rate stays constant");
        assertEq(
            vault.claimableDepositShares(bob) + vault.claimableDepositShares(manager),
            vault.totalSupply() - vault.balanceOf(alice),
            "supply reconciles"
        );
    }

    function testBatchFulfillRedeemsUsesConsistentRate() public {
        uint256 aliceShares = _seedShares(alice, 1_000 * ONE);
        uint256 bobShares = _seedShares(bob, 500 * ONE);

        vm.prank(alice);
        vault.requestRedeem(aliceShares, alice, alice);
        vm.prank(bob);
        vault.requestRedeem(bobShares, bob, bob);

        uint256 expectedAlice = vault.convertToAssets(aliceShares);
        uint256 expectedBob = vault.convertToAssets(bobShares);

        address[] memory batch = new address[](2);
        batch[0] = alice;
        batch[1] = bob;
        vm.prank(manager);
        vault.fulfillRedeems(batch);

        assertEq(vault.claimableRedeemAssets(alice), expectedAlice, "first conversion exact");
        assertApproxEqAbs(vault.claimableRedeemAssets(bob), expectedBob, 1, "rate stays constant");
        assertEq(
            vault.redeemReserves(),
            vault.claimableRedeemAssets(alice) + vault.claimableRedeemAssets(bob),
            "reserves reconcile"
        );

        uint256 aliceClaim = vault.claimableRedeemShares(alice);
        uint256 bobClaim = vault.claimableRedeemShares(bob);
        vm.prank(alice);
        vault.redeem(aliceClaim, alice, alice);
        vm.prank(bob);
        vault.redeem(bobClaim, bob, bob);
        assertEq(vault.redeemReserves(), 0, "all reserves paid");
    }

    // ---------------------------------------------------------------------
    // Fee-on-transfer safety
    // ---------------------------------------------------------------------

    function testFeeOnTransferDepositCreditsReceivedAmount() public {
        FeeOnTransferERC20 feeToken = new FeeOnTransferERC20("Fee", "FEE", 100); // 1%
        AsyncERC7540Vault feeVault =
            new AsyncERC7540Vault(IERC20(address(feeToken)), "Fee Vault", "fv", address(this), manager);

        feeToken.mint(alice, 1_000 * ONE);
        vm.prank(alice);
        feeToken.approve(address(feeVault), type(uint256).max);

        vm.prank(alice);
        feeVault.requestDeposit(1_000 * ONE, alice, alice);

        assertEq(feeVault.pendingDepositAssets(alice), 990 * ONE, "credits received assets");
        assertEq(feeToken.balanceOf(address(feeVault)), 990 * ONE, "vault balance matches");

        vm.prank(manager);
        feeVault.fulfillDeposits(_single(alice));
        assertEq(feeVault.claimableDepositAssets(alice), 990 * ONE, "claimable equals received");
        assertEq(feeVault.totalAssets(), 990 * ONE, "NAV equals received");
    }

    function testFeeOnTransferYieldCreditsReceivedAmount() public {
        FeeOnTransferERC20 feeToken = new FeeOnTransferERC20("Fee", "FEE", 100);
        AsyncERC7540Vault feeVault =
            new AsyncERC7540Vault(IERC20(address(feeToken)), "Fee Vault", "fv", address(this), manager);

        feeToken.mint(alice, 1_000 * ONE);
        vm.prank(alice);
        feeToken.approve(address(feeVault), type(uint256).max);
        vm.prank(alice);
        feeVault.requestDeposit(1_000 * ONE, alice, alice);
        vm.prank(manager);
        feeVault.fulfillDeposits(_single(alice));

        feeToken.mint(manager, 1_000 * ONE);
        vm.prank(manager);
        feeToken.approve(address(feeVault), type(uint256).max);

        uint256 navBefore = feeVault.totalAssets();
        vm.prank(manager);
        feeVault.reportYield(100 * ONE);

        assertEq(feeVault.totalAssets(), navBefore + 99 * ONE, "only received yield counts");
    }

    // ---------------------------------------------------------------------
    // Partial claim accounting
    // ---------------------------------------------------------------------

    function testFuzzPartialDepositClaims(uint96 firstRaw, uint96 secondRaw) public {
        uint256 assets = 1_000 * ONE;
        _requestAndFulfill(alice, assets);

        uint256 totalShares = vault.claimableDepositShares(alice);

        // First claim by assets, second by shares, remainder by assets.
        uint256 first = bound(uint256(firstRaw), 1, assets - 1);
        vm.prank(alice);
        vault.deposit(first, alice);

        uint256 remainingAssets = vault.claimableDepositAssets(alice);
        assertEq(remainingAssets, assets - first, "assets tracking");

        uint256 remainingShares = vault.claimableDepositShares(alice);
        uint256 second = bound(uint256(secondRaw), 1, remainingShares);
        vm.prank(alice);
        vault.mint(second, alice);

        uint256 leftAssets = vault.claimableDepositAssets(alice);

        if (leftAssets > 0) {
            vm.prank(alice);
            vault.deposit(leftAssets, alice);
        }

        assertEq(vault.claimableDepositAssets(alice), 0, "all assets claimed");
        assertEq(vault.claimableDepositShares(alice), 0, "all shares claimed");
        assertEq(vault.balanceOf(alice), totalShares, "received exactly the minted shares");
    }

    function testFuzzPartialRedeemClaims(uint96 firstRaw, uint96 secondRaw) public {
        uint256 shares = _seedShares(alice, 1_000 * ONE);

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        vm.prank(manager);
        vault.fulfillRedeems(_single(alice));

        uint256 totalAssets = vault.claimableRedeemAssets(alice);

        // First claim by assets, second by assets, then sweep the remaining share ticket.
        uint256 first = bound(uint256(firstRaw), 1, totalAssets - 1);
        vm.prank(alice);
        vault.withdraw(first, alice, alice);

        uint256 remainingAssets = vault.claimableRedeemAssets(alice);
        uint256 second = bound(uint256(secondRaw), 1, remainingAssets);
        vm.prank(alice);
        vault.withdraw(second, alice, alice);

        uint256 leftShares = vault.claimableRedeemShares(alice);
        if (leftShares > 0) {
            vm.prank(alice);
            vault.redeem(leftShares, alice, alice);
        }

        assertEq(vault.claimableRedeemAssets(alice), 0, "all assets claimed");
        assertEq(vault.claimableRedeemShares(alice), 0, "all shares claimed");
        assertEq(vault.redeemReserves(), 0, "reserves cleared");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _fundAndApprove(address account, uint256 amount) internal {
        asset.mint(account, amount);
        vm.prank(account);
        asset.approve(address(vault), type(uint256).max);
    }

    function _seedShares(address account, uint256 assets) internal returns (uint256 shares) {
        _requestAndFulfill(account, assets);
        shares = vault.claimableDepositShares(account);
        vm.prank(account);
        vault.deposit(assets, account);
    }

    function _requestAndFulfill(address controller, uint256 assets) internal {
        vm.prank(controller);
        vault.requestDeposit(assets, controller, controller);
        vm.prank(manager);
        vault.fulfillDeposits(_single(controller));
    }

    function _single(address account) internal pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }
}
