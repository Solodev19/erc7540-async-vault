// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AsyncERC7540Vault } from "../src/AsyncERC7540Vault.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";

contract AsyncERC7540VaultTest is Test {
    MockERC20 internal asset;
    AsyncERC7540Vault internal vault;

    address internal alice;
    address internal bob;
    address internal manager;

    uint256 internal constant ONE = 1e18;

    event DepositRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets
    );

    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);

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
    // Deposit lifecycle
    // ---------------------------------------------------------------------

    function testPendingDepositIsExcludedFromNavAndFulfillmentMintsClaimableShares() public {
        uint256 assets = 1_000 * ONE;

        vm.expectEmit(true, true, true, true, address(vault));
        emit DepositRequest(alice, alice, 0, alice, assets);

        vm.prank(alice);
        uint256 requestId = vault.requestDeposit(assets, alice, alice);

        assertEq(requestId, 0, "requestId");
        assertEq(vault.pendingDepositAssets(alice), assets, "pending assets");
        assertEq(vault.totalPendingDepositAssets(), assets, "total pending");
        assertEq(vault.totalAssets(), 0, "pending assets must be excluded from NAV");
        assertEq(asset.balanceOf(address(vault)), assets, "vault holds pending assets");

        uint256 expectedShares = vault.convertToShares(assets);
        assertEq(expectedShares, assets * 1_000, "virtual share offset");

        _fulfillDeposits(alice);

        assertEq(vault.pendingDepositAssets(alice), 0, "pending cleared");
        assertEq(vault.totalPendingDepositAssets(), 0, "total pending cleared");
        assertEq(vault.claimableDepositAssets(alice), assets, "claimable assets");
        assertEq(vault.claimableDepositShares(alice), expectedShares, "claimable shares");
        assertEq(vault.totalAssets(), assets, "assets enter NAV at fulfillment");
        assertEq(vault.totalSupply(), expectedShares, "claimable shares are minted");
        assertEq(vault.balanceOf(address(vault)), expectedShares, "vault escrows shares");
    }

    function testClaimDepositTransfersShares() public {
        uint256 assets = 1_000 * ONE;
        _requestAndFulfillDeposit(alice, assets);

        uint256 expectedShares = vault.claimableDepositShares(alice);

        vm.prank(alice);
        uint256 shares = vault.deposit(assets, alice);

        assertEq(shares, expectedShares, "claimed shares");
        assertEq(vault.balanceOf(alice), expectedShares, "alice share balance");
        assertEq(vault.claimableDepositAssets(alice), 0, "no claimable assets left");
        assertEq(vault.claimableDepositShares(alice), 0, "no claimable shares left");
        assertEq(vault.maxDeposit(alice), 0, "maxDeposit follows claimable");
    }

    function testClaimMintByShares() public {
        uint256 assets = 1_000 * ONE;
        _requestAndFulfillDeposit(alice, assets);

        uint256 sharesToClaim = vault.claimableDepositShares(alice);

        vm.prank(alice);
        uint256 assetsUsed = vault.mint(sharesToClaim, alice);

        assertEq(assetsUsed, assets, "assets used");
        assertEq(vault.balanceOf(alice), sharesToClaim, "share balance");
        assertEq(vault.claimableDepositAssets(alice), 0, "claimable assets cleared");
    }

    function testDepositOverloadAllowsOperator() public {
        vm.prank(alice);
        vault.setOperator(bob, true);

        vm.prank(bob);
        vault.requestDeposit(100 * ONE, alice, alice);

        _fulfillDeposits(alice);

        vm.prank(bob);
        uint256 shares = vault.deposit(100 * ONE, bob, alice);

        assertGt(shares, 0, "bob received shares");
        assertEq(vault.balanceOf(bob), shares, "bob share balance");
        assertEq(vault.balanceOf(alice), 0, "alice did not receive shares");
        assertEq(vault.claimableDepositAssets(alice), 0, "claim cleared");
    }

    function testOperatorCanRequestRedeemWithoutShareAllowance() public {
        uint256 shares = _seedAliceShares(1_000 * ONE);
        vm.prank(alice);
        vault.setOperator(bob, true);

        uint256 half = shares / 2;
        vm.prank(bob);
        vault.requestRedeem(half, alice, alice);

        assertEq(vault.pendingRedeemShares(alice), half, "pending redeem shares");
        assertEq(vault.balanceOf(address(vault)), half, "shares escrowed in vault");
        assertEq(vault.balanceOf(alice), shares - half, "alice shares reduced");
    }

    // ---------------------------------------------------------------------
    // Redeem lifecycle
    // ---------------------------------------------------------------------

    function testRedeemFulfillmentLocksRate() public {
        uint256 shares = _seedAliceShares(1_000 * ONE);

        vm.prank(manager);
        vault.reportYield(100 * ONE);

        assertEq(vault.totalAssets(), 1_100 * ONE, "yield increases NAV");
        uint256 expectedAssets = vault.convertToAssets(shares);

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        _fulfillRedeems(alice);

        assertEq(vault.claimableRedeemAssets(alice), expectedAssets, "locked assets");
        assertEq(vault.claimableRedeemShares(alice), shares, "claim ticket shares");
        assertEq(vault.totalSupply(), 0, "shares burned at fulfillment");
        assertEq(vault.redeemReserves(), expectedAssets, "reserve booked");
        assertEq(vault.totalAssets(), 1_100 * ONE - expectedAssets, "reserve excluded from NAV");

        // Yield after fulfillment must not change the locked claim.
        vm.prank(manager);
        vault.reportYield(100 * ONE);
        assertEq(vault.claimableRedeemAssets(alice), expectedAssets, "rate stays locked");

        uint256 balanceBefore = asset.balanceOf(alice);
        vm.prank(alice);
        uint256 assetsOut = vault.redeem(shares, alice, alice);
        uint256 balanceAfter = asset.balanceOf(alice);

        assertEq(assetsOut, expectedAssets, "redeem output");
        assertEq(balanceAfter - balanceBefore, expectedAssets, "assets transferred");
        assertEq(vault.claimableRedeemAssets(alice), 0, "claim cleared");
        assertEq(vault.redeemReserves(), 0, "reserve cleared");
    }

    function testWithdrawByAssets() public {
        uint256 shares = _seedAliceShares(1_000 * ONE);

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        _fulfillRedeems(alice);

        uint256 claimableAssets = vault.claimableRedeemAssets(alice);

        vm.prank(alice);
        uint256 sharesBurned = vault.withdraw(claimableAssets, alice, alice);

        assertEq(sharesBurned, shares, "shares ticket consumed");
        assertEq(vault.claimableRedeemAssets(alice), 0, "assets claim cleared");
        assertEq(vault.claimableRedeemShares(alice), 0, "shares claim cleared");
    }

    function testMaxViewsMirrorClaimable() public {
        uint256 assets = 500 * ONE;
        _requestAndFulfillDeposit(alice, assets);

        assertEq(vault.maxDeposit(alice), assets, "maxDeposit");
        assertEq(vault.maxMint(alice), vault.claimableDepositShares(alice), "maxMint");

        vm.prank(alice);
        vault.deposit(assets, alice);

        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        _fulfillRedeems(alice);

        assertEq(vault.maxWithdraw(alice), vault.claimableRedeemAssets(alice), "maxWithdraw");
        assertEq(vault.maxRedeem(alice), vault.claimableRedeemShares(alice), "maxRedeem");
    }

    function testRequestStateGetters() public {
        uint256 assets = 100 * ONE;

        vm.prank(alice);
        vault.requestDeposit(assets, alice, alice);
        assertEq(vault.pendingDepositRequest(0, alice), assets, "pending deposit");
        assertEq(vault.claimableDepositRequest(0, alice), 0, "not yet claimable");
        assertEq(vault.pendingDepositRequest(1, alice), 0, "unknown request id");
        assertEq(vault.claimableDepositRequest(1, alice), 0, "unknown request id");

        _fulfillDeposits(alice);
        assertEq(vault.pendingDepositRequest(0, alice), 0, "pending cleared");
        assertEq(vault.claimableDepositRequest(0, alice), assets, "claimable");

        uint256 shares = vault.claimableDepositShares(alice);
        vm.prank(alice);
        vault.deposit(assets, alice);

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        assertEq(vault.pendingRedeemRequest(0, alice), shares, "pending redeem");
        assertEq(vault.claimableRedeemRequest(0, alice), 0, "not claimable yet");
        assertEq(vault.pendingRedeemRequest(7, alice), 0, "unknown request id");

        _fulfillRedeems(alice);
        assertEq(vault.pendingRedeemRequest(0, alice), 0, "pending redeem cleared");
        assertEq(vault.claimableRedeemRequest(0, alice), shares, "claimable redeem");
        assertEq(vault.claimableRedeemRequest(7, alice), 0, "unknown request id");
    }

    // ---------------------------------------------------------------------
    // Access control / reverts
    // ---------------------------------------------------------------------

    function testPreviewFunctionsRevert() public {
        bytes memory err = abi.encodeWithSelector(AsyncERC7540Vault.AsyncPreviewNotSupported.selector);

        vm.expectRevert(err);
        vault.previewDeposit(1);
        vm.expectRevert(err);
        vault.previewMint(1);
        vm.expectRevert(err);
        vault.previewWithdraw(1);
        vm.expectRevert(err);
        vault.previewRedeem(1);
    }

    function testOnlyManagerCanFulfill() public {
        vm.prank(alice);
        vault.requestDeposit(ONE, alice, alice);

        vm.prank(alice);
        vm.expectRevert(AsyncERC7540Vault.NotManager.selector);
        vault.fulfillDeposits(_single(alice));
    }

    function testUnauthorizedClaimReverts() public {
        _requestAndFulfillDeposit(alice, 100 * ONE);

        vm.prank(bob);
        vm.expectRevert(AsyncERC7540Vault.Unauthorized.selector);
        vault.deposit(100 * ONE, bob, alice);
    }

    function testRequestDepositRequiresOwnerOrOperator() public {
        vm.prank(alice);
        vm.expectRevert(AsyncERC7540Vault.Unauthorized.selector);
        vault.requestDeposit(ONE, alice, bob);
    }

    function testCannotOverClaim() public {
        _requestAndFulfillDeposit(alice, 100 * ONE);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AsyncERC7540Vault.ExceedsClaimable.selector, 101 * ONE, 100 * ONE));
        vault.deposit(101 * ONE, alice);
    }

    function testReportYieldOnlyManager() public {
        vm.prank(alice);
        vm.expectRevert(AsyncERC7540Vault.NotManager.selector);
        vault.reportYield(ONE);
    }

    function testSupportsInterfaceAndShare() public view {
        assertTrue(vault.supportsInterface(0x01ffc9a7), "ERC-165");
        assertTrue(vault.supportsInterface(0x2f865bd9), "ERC-4626");
        assertTrue(vault.supportsInterface(0xe3bc4e65), "ERC-7540 operators");
        assertTrue(vault.supportsInterface(0x2f0a18c5), "ERC-7575");
        assertTrue(vault.supportsInterface(0xce3bbe50), "async deposit");
        assertTrue(vault.supportsInterface(0x620ee8e4), "async redeem");
        assertFalse(vault.supportsInterface(0xffffffff), "unknown");
        assertEq(vault.share(), address(vault), "share token is vault");
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    function testFuzzFullRoundTrip(uint96 rawAmount) public {
        uint256 assets = bound(uint256(rawAmount), 1e6, 1_000_000 * ONE);

        vm.prank(alice);
        vault.requestDeposit(assets, alice, alice);
        uint256 balanceAfterRequest = asset.balanceOf(alice);

        _fulfillDeposits(alice);

        uint256 shares = vault.claimableDepositShares(alice);
        assertGt(shares, 0, "shares minted");

        vm.prank(alice);
        vault.deposit(assets, alice);
        assertEq(vault.balanceOf(alice), shares, "claim shares");

        vm.prank(alice);
        vault.requestRedeem(shares, alice, alice);
        _fulfillRedeems(alice);

        uint256 out = vault.claimableRedeemAssets(alice);
        assertGt(out, 0, "assets claimable");
        assertLe(out, assets, "no free yield");

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        assertEq(asset.balanceOf(alice) - balanceAfterRequest, out, "round trip output");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _fundAndApprove(address account, uint256 amount) internal {
        asset.mint(account, amount);
        vm.prank(account);
        asset.approve(address(vault), type(uint256).max);
    }

    function _requestAndFulfillDeposit(address controller, uint256 assets) internal {
        vm.prank(controller);
        vault.requestDeposit(assets, controller, controller);
        _fulfillDeposits(controller);
    }

    function _seedAliceShares(uint256 assets) internal returns (uint256 shares) {
        _requestAndFulfillDeposit(alice, assets);
        shares = vault.claimableDepositShares(alice);
        vm.prank(alice);
        vault.deposit(assets, alice);
    }

    function _fulfillDeposits(address controller) internal {
        vm.prank(manager);
        vault.fulfillDeposits(_single(controller));
    }

    function _fulfillRedeems(address controller) internal {
        vm.prank(manager);
        vault.fulfillRedeems(_single(controller));
    }

    function _single(address account) internal pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }
}
