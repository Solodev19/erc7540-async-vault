// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC4626 } from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title AsyncERC7540Vault
/// @notice A fully asynchronous ERC-7540 vault built on top of ERC-4626.
/// @dev This implementation uses requestId == 0, which means requests are discriminated
///      purely by controller. Pending deposit assets are held by the vault but are excluded
///      from totalAssets until the manager fulfills them and mints claimable shares.
///
///      Lifecycle:
///      deposit:  requestDeposit -> (manager) fulfillDeposits -> deposit/mint claim
///      redeem:   requestRedeem  -> (manager) fulfillRedeems  -> redeem/withdraw claim
contract AsyncERC7540Vault is ERC4626, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    /// @notice ERC-7540 implementations that use aggregated requests MUST return 0.
    uint256 public constant REQUEST_ID = 0;

    bytes4 private constant ERC165_ID = 0x01ffc9a7;
    bytes4 private constant ERC4626_ID = 0x2f865bd9;
    bytes4 private constant ERC7540_OPERATOR_ID = 0xe3bc4e65;
    bytes4 private constant ERC7575_ID = 0x2f0a18c5;
    bytes4 private constant ERC7540_ASYNC_DEPOSIT_ID = 0xce3bbe50;
    bytes4 private constant ERC7540_ASYNC_REDEEM_ID = 0x620ee8e4;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice The vault asset. Stored separately from ERC4626's private immutable for convenience.
    IERC20 public immutable underlying;

    /// @notice Account allowed to fulfill requests and report yield.
    address public manager;

    /// @notice Deposits that have been requested but not yet fulfilled, per controller.
    mapping(address controller => uint256 assets) public pendingDepositAssets;

    /// @notice Fulfilled deposit assets that can be claimed, per controller.
    mapping(address controller => uint256 assets) public claimableDepositAssets;

    /// @notice Shares minted at fulfillment and reserved for the controller's deposit claim.
    mapping(address controller => uint256 shares) public claimableDepositShares;

    /// @notice Redemptions that have been requested but not yet fulfilled, per controller.
    mapping(address controller => uint256 shares) public pendingRedeemShares;

    /// @notice Shares that were burned at fulfillment, per controller, used as a claim ticket.
    mapping(address controller => uint256 shares) public claimableRedeemShares;

    /// @notice Assets reserved for fulfilled redemption claims, per controller.
    mapping(address controller => uint256 assets) public claimableRedeemAssets;

    /// @notice Sum of all pending deposit assets. Excluded from totalAssets.
    uint256 public totalPendingDepositAssets;

    /// @notice Sum of all assets reserved for fulfilled redemption claims. Excluded from totalAssets.
    uint256 public redeemReserves;

    /// @notice ERC-7540 operator approvals: controller => operator => approved.
    mapping(address controller => mapping(address operator => bool approved)) public isOperator;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event DepositRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets
    );

    event RedeemRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares
    );

    event OperatorSet(address indexed controller, address indexed operator, bool approved);

    event DepositFulfilled(address indexed controller, uint256 assets, uint256 shares);

    event RedeemFulfilled(address indexed controller, uint256 shares, uint256 assets);

    event YieldReported(address indexed reporter, uint256 assets);

    event ManagerUpdated(address indexed previousManager, address indexed newManager);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAmount();
    error ZeroAddress();
    error Unauthorized();
    error NotManager();
    error ExceedsClaimable(uint256 requested, uint256 available);
    error AsyncPreviewNotSupported();
    error InsufficientLiquidity();
    error ZeroShares();
    error ZeroAssets();

    // ---------------------------------------------------------------------
    // Modifiers
    // ---------------------------------------------------------------------

    modifier onlyManager() {
        if (msg.sender != manager && msg.sender != owner()) revert NotManager();
        _;
    }

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    constructor(IERC20 asset_, string memory name_, string memory symbol_, address initialOwner, address initialManager)
        ERC20(name_, symbol_)
        ERC4626(asset_)
        Ownable(initialOwner)
    {
        if (address(asset_) == address(0) || initialManager == address(0)) revert ZeroAddress();
        underlying = asset_;
        manager = initialManager;
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setManager(address newManager) external onlyOwner {
        if (newManager == address(0)) revert ZeroAddress();
        emit ManagerUpdated(manager, newManager);
        manager = newManager;
    }

    /// @notice Moves assets into the vault and increases the share price.
    /// @dev The manager must approve this vault for `assets`.
    function reportYield(uint256 assets) external onlyManager nonReentrant {
        if (assets == 0) revert ZeroAmount();
        underlying.safeTransferFrom(msg.sender, address(this), assets);
        emit YieldReported(msg.sender, assets);
    }

    // ---------------------------------------------------------------------
    // ERC-7540 requests
    // ---------------------------------------------------------------------

    /// @dev Assets are pulled immediately from `owner` and held by the vault until fulfillment.
    function requestDeposit(uint256 assets, address controller, address owner)
        external
        nonReentrant
        returns (uint256 requestId)
    {
        if (assets == 0) revert ZeroAmount();
        if (controller == address(0) || owner == address(0)) revert ZeroAddress();
        if (owner != msg.sender && !isOperator[owner][msg.sender]) revert Unauthorized();

        underlying.safeTransferFrom(owner, address(this), assets);

        pendingDepositAssets[controller] += assets;
        totalPendingDepositAssets += assets;

        emit DepositRequest(controller, owner, REQUEST_ID, msg.sender, assets);
        return REQUEST_ID;
    }

    /// @dev Shares are moved into the vault immediately and burned when the request is fulfilled.
    function requestRedeem(uint256 shares, address controller, address owner)
        external
        nonReentrant
        returns (uint256 requestId)
    {
        if (shares == 0) revert ZeroAmount();
        if (controller == address(0) || owner == address(0)) revert ZeroAddress();

        if (msg.sender != owner && !isOperator[owner][msg.sender]) {
            _spendAllowance(owner, msg.sender, shares);
        }
        _transfer(owner, address(this), shares);

        pendingRedeemShares[controller] += shares;

        emit RedeemRequest(controller, owner, REQUEST_ID, msg.sender, shares);
        return REQUEST_ID;
    }

    function setOperator(address operator, bool approved) external returns (bool success) {
        if (operator == address(0)) revert ZeroAddress();
        isOperator[msg.sender][operator] = approved;
        emit OperatorSet(msg.sender, operator, approved);
        return true;
    }

    /// @notice ERC-7540: assets in Pending state for `controller` under `requestId`.
    /// @dev Requests are aggregated by controller, so only `requestId == 0` carries state.
    function pendingDepositRequest(uint256 requestId, address controller) external view returns (uint256) {
        if (requestId != REQUEST_ID) return 0;
        return pendingDepositAssets[controller];
    }

    /// @notice ERC-7540: assets in Claimable state for `controller` under `requestId`.
    function claimableDepositRequest(uint256 requestId, address controller) external view returns (uint256) {
        if (requestId != REQUEST_ID) return 0;
        return claimableDepositAssets[controller];
    }

    /// @notice ERC-7540: shares in Pending state for `controller` under `requestId`.
    function pendingRedeemRequest(uint256 requestId, address controller) external view returns (uint256) {
        if (requestId != REQUEST_ID) return 0;
        return pendingRedeemShares[controller];
    }

    /// @notice ERC-7540: shares in Claimable state for `controller` under `requestId`.
    function claimableRedeemRequest(uint256 requestId, address controller) external view returns (uint256) {
        if (requestId != REQUEST_ID) return 0;
        return claimableRedeemShares[controller];
    }

    // ---------------------------------------------------------------------
    // Request fulfillment (manager)
    // ---------------------------------------------------------------------

    /// @notice Converts pending deposit requests into claimable deposits.
    /// @dev Shares are minted to the vault itself and transferred to receivers at claim time.
    function fulfillDeposits(address[] calldata controllers) external onlyManager nonReentrant {
        uint256 length = controllers.length;
        for (uint256 i; i < length; ++i) {
            address controller = controllers[i];
            uint256 assets = pendingDepositAssets[controller];
            if (assets == 0) continue;

            uint256 shares = _convertToShares(assets, Math.Rounding.Floor);
            if (shares == 0) revert ZeroShares();

            pendingDepositAssets[controller] = 0;
            totalPendingDepositAssets -= assets;

            claimableDepositAssets[controller] += assets;
            claimableDepositShares[controller] += shares;

            _mint(address(this), shares);

            emit DepositFulfilled(controller, assets, shares);
        }
    }

    /// @notice Converts pending redemption requests into claimable redemptions.
    /// @dev The current exchange rate is locked, the vault-held shares are burned, and
    ///      the corresponding assets are reserved for the controller.
    function fulfillRedeems(address[] calldata controllers) external onlyManager nonReentrant {
        uint256 length = controllers.length;
        for (uint256 i; i < length; ++i) {
            address controller = controllers[i];
            uint256 shares = pendingRedeemShares[controller];
            if (shares == 0) continue;

            uint256 assets = _convertToAssets(shares, Math.Rounding.Floor);
            if (assets == 0) revert ZeroAssets();

            uint256 available = underlying.balanceOf(address(this)) - totalPendingDepositAssets - redeemReserves;
            if (assets > available) revert InsufficientLiquidity();

            pendingRedeemShares[controller] = 0;
            _burn(address(this), shares);

            claimableRedeemShares[controller] += shares;
            claimableRedeemAssets[controller] += assets;
            redeemReserves += assets;

            emit RedeemFulfilled(controller, shares, assets);
        }
    }

    // ---------------------------------------------------------------------
    // Claim functions (ERC-4626 overrides + ERC-7540 overloads)
    // ---------------------------------------------------------------------

    /// @notice Claims a fulfilled deposit for msg.sender.
    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256 shares) {
        return _claimDeposit(assets, receiver, msg.sender);
    }

    /// @notice ERC-7540 overload: claims a fulfilled deposit controlled by `controller`.
    function deposit(uint256 assets, address receiver, address controller)
        public
        nonReentrant
        returns (uint256 shares)
    {
        return _claimDeposit(assets, receiver, controller);
    }

    /// @notice Claims a fulfilled deposit by specifying shares for msg.sender.
    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256 assets) {
        return _claimMint(shares, receiver, msg.sender);
    }

    /// @notice ERC-7540 overload: claims a fulfilled deposit by specifying shares for `controller`.
    function mint(uint256 shares, address receiver, address controller) public nonReentrant returns (uint256 assets) {
        return _claimMint(shares, receiver, controller);
    }

    /// @notice Claims a fulfilled redemption by specifying assets.
    /// @dev The `owner` parameter is the ERC-7540 controller.
    function withdraw(uint256 assets, address receiver, address controller)
        public
        override
        nonReentrant
        returns (uint256 shares)
    {
        if (assets == 0) revert ZeroAmount();
        _requireController(controller, msg.sender);

        uint256 claimAssets = claimableRedeemAssets[controller];
        if (assets > claimAssets) revert ExceedsClaimable(assets, claimAssets);

        uint256 claimShares = claimableRedeemShares[controller];
        shares = assets == claimAssets ? claimShares : Math.mulDiv(assets, claimShares, claimAssets, Math.Rounding.Ceil);
        if (shares == 0) revert ZeroShares();

        claimableRedeemAssets[controller] = claimAssets - assets;
        claimableRedeemShares[controller] = claimShares - shares;
        redeemReserves -= assets;

        underlying.safeTransfer(receiver, assets);

        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    /// @notice Claims a fulfilled redemption by specifying shares.
    /// @dev The `owner` parameter is the ERC-7540 controller.
    function redeem(uint256 shares, address receiver, address controller)
        public
        override
        nonReentrant
        returns (uint256 assets)
    {
        if (shares == 0) revert ZeroAmount();
        _requireController(controller, msg.sender);

        uint256 claimShares = claimableRedeemShares[controller];
        if (shares > claimShares) revert ExceedsClaimable(shares, claimShares);

        uint256 claimAssets = claimableRedeemAssets[controller];
        assets =
            shares == claimShares ? claimAssets : Math.mulDiv(shares, claimAssets, claimShares, Math.Rounding.Floor);
        if (assets == 0) revert ZeroAssets();

        claimableRedeemShares[controller] = claimShares - shares;
        claimableRedeemAssets[controller] = claimAssets - assets;
        redeemReserves -= assets;

        underlying.safeTransfer(receiver, assets);

        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    // ---------------------------------------------------------------------
    // ERC-4626 views
    // ---------------------------------------------------------------------

    /// @dev Pending deposit assets are not yet part of the vault's NAV.
    ///      Assets reserved for fulfilled redemptions are liabilities, not NAV.
    function totalAssets() public view override returns (uint256) {
        return underlying.balanceOf(address(this)) - totalPendingDepositAssets - redeemReserves;
    }

    function maxDeposit(address receiver) public view override returns (uint256) {
        return claimableDepositAssets[receiver];
    }

    function maxMint(address receiver) public view override returns (uint256) {
        return claimableDepositShares[receiver];
    }

    function maxWithdraw(address controller) public view override returns (uint256) {
        return claimableRedeemAssets[controller];
    }

    function maxRedeem(address controller) public view override returns (uint256) {
        return claimableRedeemShares[controller];
    }

    // ERC-7540 requires these previews to revert because the claim rate is not
    // determinable until the request is fulfilled.

    function previewDeposit(uint256) public pure override returns (uint256) {
        revert AsyncPreviewNotSupported();
    }

    function previewMint(uint256) public pure override returns (uint256) {
        revert AsyncPreviewNotSupported();
    }

    function previewWithdraw(uint256) public pure override returns (uint256) {
        revert AsyncPreviewNotSupported();
    }

    function previewRedeem(uint256) public pure override returns (uint256) {
        revert AsyncPreviewNotSupported();
    }

    // ---------------------------------------------------------------------
    // ERC-165 / ERC-7575
    // ---------------------------------------------------------------------

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == ERC165_ID || interfaceId == ERC4626_ID || interfaceId == ERC7540_OPERATOR_ID
            || interfaceId == ERC7575_ID || interfaceId == ERC7540_ASYNC_DEPOSIT_ID
            || interfaceId == ERC7540_ASYNC_REDEEM_ID;
    }

    /// @notice ERC-7575 share token address. The vault share is the vault itself.
    function share() external view returns (address) {
        return address(this);
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    /// @dev Small virtual share offset to make donation/inflation attacks uneconomical.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 3;
    }

    function _claimDeposit(uint256 assets, address receiver, address controller) internal returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        _requireController(controller, msg.sender);

        uint256 claimAssets = claimableDepositAssets[controller];
        if (assets > claimAssets) revert ExceedsClaimable(assets, claimAssets);

        uint256 claimShares = claimableDepositShares[controller];
        shares =
            assets == claimAssets ? claimShares : Math.mulDiv(assets, claimShares, claimAssets, Math.Rounding.Floor);
        if (shares == 0) revert ZeroShares();

        claimableDepositAssets[controller] = claimAssets - assets;
        claimableDepositShares[controller] = claimShares - shares;

        _transfer(address(this), receiver, shares);

        emit Deposit(controller, receiver, assets, shares);
    }

    function _claimMint(uint256 shares, address receiver, address controller) internal returns (uint256 assets) {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        _requireController(controller, msg.sender);

        uint256 claimShares = claimableDepositShares[controller];
        if (shares > claimShares) revert ExceedsClaimable(shares, claimShares);

        uint256 claimAssets = claimableDepositAssets[controller];
        assets = shares == claimShares ? claimAssets : Math.mulDiv(shares, claimAssets, claimShares, Math.Rounding.Ceil);
        if (assets == 0) revert ZeroAssets();

        claimableDepositShares[controller] = claimShares - shares;
        claimableDepositAssets[controller] = claimAssets - assets;

        _transfer(address(this), receiver, shares);

        emit Deposit(controller, receiver, assets, shares);
    }

    function _requireController(address controller, address caller) internal view {
        if (controller == address(0)) revert ZeroAddress();
        if (caller != controller && !isOperator[controller][caller]) revert Unauthorized();
    }
}
