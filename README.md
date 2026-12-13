# Async ERC-7540 Vault

[![tests](https://github.com/Solodev19/erc7540-async-vault/actions/workflows/test.yml/badge.svg)](https://github.com/Solodev19/erc7540-async-vault/actions/workflows/test.yml)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.26-363636?logo=solidity&logoColor=white)](https://soliditylang.org)
[![Foundry](https://img.shields.io/badge/Built%20with-Foundry-000000)](https://book.getfoundry.sh/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)

A fully asynchronous tokenized vault implementing **ERC-7540** on top of **ERC-4626**, with
**ERC-7575** share-token support and **ERC-165** interface detection.

Deposits and redemptions do not settle instantly. Users submit a request, an authorized
manager fulfills it at a chosen exchange rate, and users then claim the result. This is the
standard pattern for real-world assets, private credit, treasury products and any strategy
whose liquidity or NAV is only known periodically.

Built with Solidity `0.8.26`, Foundry and OpenZeppelin Contracts `v5.1.0`.

---

## Lifecycle

### Deposit

```text
requestDeposit(assets, controller, owner)
        │  assets pulled into the vault, held as pending (excluded from NAV)
        ▼
   Pending  ── manager.fulfillDeposits([controller]) ──▶  Claimable
        │  shares minted at the fulfillment rate, escrowed by the vault
        ▼
deposit(assets, receiver, controller)  /  mint(shares, receiver, controller)
        │  claim exactly-once; shares transferred to receiver
        ▼
      Claimed
```

### Redeem

```text
requestRedeem(shares, controller, owner)
        │  shares moved into the vault (escrowed, not yet burned)
        ▼
   Pending  ── manager.fulfillRedeems([controller]) ──▶  Claimable
        │  exchange rate locked, shares burned, assets reserved for the controller
        ▼
redeem(shares, receiver, controller)  /  withdraw(assets, receiver, controller)
        │  reserved assets transferred to receiver
        ▼
      Claimed
```

A request may move straight to Claimable, but it can never skip the claim step. The ERC-7540
`preview*` functions revert on purpose because the settlement rate is unknown until
fulfillment.

---

## Accounting model

The vault keeps three buckets of assets apart:

| Bucket | Backing | In `totalAssets()`? |
| --- | --- | --- |
| Pending deposits (`totalPendingDepositAssets`) | Assets waiting to be fulfilled | **No** |
| Redeem reserves (`redeemReserves`) | Assets owed to fulfilled redeemers | **No** |
| Free / invested NAV | Everything else | **Yes** |

Keeping pending deposits out of NAV is what prevents a user from depositing, inflating the
share price, and withdrawing at someone else's expense. Once a deposit is fulfilled, its
assets enter NAV and matching shares are minted to the vault itself; the user later claims
those shares.

`totalAssets()` is therefore:

```solidity
uint256 liabilities = totalPendingDepositAssets + redeemReserves;
uint256 balance = underlying.balanceOf(address(this));
return balance > liabilities ? balance - liabilities : 0;
```

The zero floor matters. A loss larger than NAV (a rebasing-down token, a token-level slash)
would make a checked subtraction panic with `0x11`, which also made `fulfillDeposits` and
`fulfillRedeems` revert. NAV now floors at zero and `navShortfall()` reports the uncovered
deficit. While a shortfall exists, shares are worth zero, redemptions convert to zero and
stay cancellable, and `fulfillDeposits` is deferred so no shares are minted at zero NAV. A
`reportYield` recapitalization restores NAV; a loss smaller than NAV is simply reflected in
a lower share price.

A small virtual-share offset (`_decimalsOffset() = 3`) makes donation / inflation attacks
uneconomical.

### Request IDs

The vault is an **aggregated-request** implementation: all requests from a controller share
`requestId == 0`. This keeps the accounting and gas simple while remaining spec-compliant.
The mandated getters return `0` for any non-zero `requestId`:

```solidity
pendingDepositRequest(requestId, controller)
claimableDepositRequest(requestId, controller)
pendingRedeemRequest(requestId, controller)
claimableRedeemRequest(requestId, controller)
```

---

## API

### ERC-7540 requests

```solidity
function requestDeposit(uint256 assets, address controller, address owner) external returns (uint256 requestId);
function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256 requestId);
```

- `owner` must be `msg.sender` or an approved operator.
- For redeems, if the caller is not the owner and not an operator, an ERC-20 allowance is spent.
- Only the amount actually received is credited, so fee-on-transfer assets cannot inflate the
  pending ledger.
- Emits `DepositRequest` / `RedeemRequest`.

### Cancellation

```solidity
function cancelDepositRequest(address controller) external returns (uint256 assets);
function cancelRedeemRequest(address controller) external returns (uint256 shares);
```

Controller- or operator-only. Cancels an unfulfilled request, refunds the pending assets or
shares to the controller, and emits `DepositRequestCancelled` / `RedeemRequestCancelled`. This
is the escape hatch for requests the manager never fulfills (including dust that cannot be
converted to shares/assets).

### Claims (ERC-4626 + ERC-7540 overloads)

```solidity
// claim deposits
function deposit(uint256 assets, address receiver) external returns (uint256 shares);
function deposit(uint256 assets, address receiver, address controller) external returns (uint256 shares);
function mint(uint256 shares, address receiver) external returns (uint256 assets);
function mint(uint256 shares, address receiver, address controller) external returns (uint256 assets);

// claim redemptions
function withdraw(uint256 assets, address receiver, address controller) external returns (uint256 shares);
function redeem(uint256 shares, address receiver, address controller) external returns (uint256 assets);
```

The `controller` argument is ERC-7540's renamed `owner`. It must be `msg.sender` or an
approved operator. Claiming exactly-once is enforced by decrementing the claimable ledgers.

### Operators

```solidity
function setOperator(address operator, bool approved) external returns (bool);
function isOperator(address controller, address operator) external view returns (bool);
```

### Views

```solidity
function totalAssets() public view returns (uint256);
function navShortfall() public view returns (uint256);                  // 0 unless insolvent
function maxDeposit(address receiver) public view returns (uint256);   // claimable deposits
function maxMint(address receiver) public view returns (uint256);      // claimable shares
function maxWithdraw(address controller) public view returns (uint256);// claimable, liquidity-capped
function maxRedeem(address controller) public view returns (uint256);  // claimable, liquidity-capped
function share() external view returns (address);                      // ERC-7575, returns address(this)
function supportsInterface(bytes4 interfaceId) external view returns (bool);
```

`previewDeposit`, `previewMint`, `previewWithdraw` and `previewRedeem` **revert** with
`AsyncPreviewNotSupported()`.

### Manager functions

```solidity
function fulfillDeposits(address[] calldata controllers) external; // mints escrowed shares
function fulfillRedeems(address[] calldata controllers) external;  // burns escrowed shares, reserves assets
function reportYield(uint256 assets) external;                    // pulls assets in, raising NAV
```

Only the `manager` or the `owner` may call these. Batch fulfillment skips a controller whose
request rounds to zero shares/assets instead of reverting the whole batch; skipped dust stays
pending and can be cancelled. While `navShortfall() != 0`, `fulfillDeposits` returns without
minting so pending depositors can cancel; the manager recapitalizes with `reportYield` first.
`reportYield` credits only the amount actually received.

### Events

```solidity
event DepositRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets);
event RedeemRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares);
event OperatorSet(address indexed controller, address indexed operator, bool approved);
event DepositFulfilled(address indexed controller, uint256 assets, uint256 shares);
event RedeemFulfilled(address indexed controller, uint256 shares, uint256 assets);
event YieldReported(address indexed reporter, uint256 assets);
event DepositRequestCancelled(address indexed controller, uint256 assets);
event RedeemRequestCancelled(address indexed controller, uint256 shares);
event ManagerUpdated(address indexed previousManager, address indexed newManager);
```

Standard ERC-4626 `Deposit` and `Withdraw` events are emitted on claims.

### ERC-165 interface IDs

```text
0x01ffc9a7  ERC-165
0x2f865bd9  ERC-4626 (conventional)
0xe3bc4e65  ERC-7540 operator methods
0x2f0a18c5  ERC-7575
0xce3bbe50  ERC-7540 async deposit
0x620ee8e4  ERC-7540 async redeem
```

---

## Access control

| Role | Can do |
| --- | --- |
| `owner` | Transfer management, call manager functions, recover nothing (no arbitrary sweep) |
| `manager` | Fulfill requests, report yield |
| `controller` | Request, claim, set operators |
| `operator` | Request/claim on behalf of a controller |

The owner and manager may be the same address. `setManager` is owner-only. Ownership uses
`Ownable2Step`: a transfer only completes after the new owner calls `acceptOwnership()`.

---

## Build & test

```bash
export PATH="$HOME/.foundry/bin:$PATH"
forge install          # only if lib/ is empty
forge build
forge test
forge test -vvv
```

Result on the reference environment:

```text
Ran 17 tests for test/AsyncERC7540Vault.t.sol
Ran 15 tests for test/VaultHardening.t.sol
Ran 10 tests for test/VaultInsolvency.t.sol
Ran  1 invariant suite (100 runs × 50 calls)
43 passing; 0 failed; 0 skipped
```

Coverage highlights:

- pending deposits are excluded from NAV and enter it only at fulfillment;
- shares are minted to the vault at fulfillment and transferred on claim;
- partial and full claims by assets and by shares;
- operator-based deposit claims and redeem requests;
- redemption rate is locked at fulfillment and unaffected by later yield;
- reserve accounting and NAV after fulfillment;
- `max*` views mirror claimable amounts;
- all `preview*` functions revert;
- manager-only fulfillment and yield reporting;
- over-claim and unauthorized-claim reverts;
- ERC-165 interface IDs and ERC-7575 `share()`;
- a 256-run fuzz test of the full deposit → redeem round trip.

The hardening suite adds:

- cancellation by controller and operator, unauthorized-cancel revert, and cancel-with-nothing
  pending, plus two-step ownership transfer and pending-owner authorization;
- batch fulfillment skipping dust without reverting, with the dust later reclaimed;
- fee-on-transfer accounting for both deposits and reported yield;
- 256-run fuzz tests of partial deposit and redeem claims proving both ledgers always clear;
- a loss suite proving `totalAssets()` never panics for any balance, that NAV floors at zero,
  that `navShortfall()` reports the deficit, that `fulfillDeposits` is deferred during a
  shortfall while `fulfillRedeems` stays callable, that redemption claims cannot consume
  pending-deposit custody, that pending deposits stay cancellable, and that `reportYield`
  recapitalizes the vault;
- a stateful invariant suite (100 runs × 50 calls per run) asserting solvency, global/per-actor
  pending and reserve reconciliation, and that the vault's escrowed share balance is exact.

See [`AUDIT.md`](./AUDIT.md) for the full review.

---

## Tool-verified audit

> **Not a professional audit.** The per-finding review lives in [`AUDIT.md`](./AUDIT.md)
> (12 findings — 4 Medium, 5 Low, 3 Info; 11 fixed, 1 accepted as intended design — H-4);
> this section records the *tool* evidence for the working tree that review ended in
> (post-hardening: `Ownable2Step`, dust-safe batch fulfillment, fee-on-transfer-safe
> accounting, zero-floored NAV with `navShortfall()`, pending-custody protection in
> redemptions). The commands below reproduce the numbers one-for-one.

Toolchain: `forge 1.10.1` (commit `7c15a1d`), `solc 0.8.26`, `evm_version = cancun`.
Verified **2026-12-13**.

| Tool | Command | Result |
| --- | --- | --- |
| Format | `forge fmt --check` | clean |
| Build | `forge build` | clean |
| Tests | `forge test` | **43 passed, 0 failed** (17 + 15 + 10 unit/hardening/insolvency, plus 1 stateful invariant suite: 100 runs × 50 calls) |
| Coverage | `forge coverage` | `src/AsyncERC7540Vault.sol`: **96.94% lines** (222/229) · 88.74% statements (268/302) · 54.55% branches (36/66) · **94.74% funcs** (36/38) |
| Lint | `forge lint` | 2 informational `missing-events-arithmetic` findings (below), exit 0 |

### Interface-ID cross-verification

`supportsInterface()` advertises six ERC-165 IDs. Each was checked two ways: against the
constants mandated by the **Final** spec text of EIP-7540 / EIP-7575 (fetched from
`ethereum/ERCs`), and — for the three ERC-7540 IDs — by independently recomputing the
`keccak256` selector XORs in a one-off Foundry test that also deploys the real vault and
queries it on-chain:

| ID | Advertised as | Final-spec text | Selector-XOR recompute |
| --- | --- | --- | --- |
| `0x01ffc9a7` | ERC-165 | match | — (single-selector interface) |
| `0x2f865bd9` | ERC-4626 | match (conventional) | — |
| `0xe3bc4e65` | ERC-7540 operator methods | match | **match** — `setOperator ^ isOperator` |
| `0x2f0a18c5` | ERC-7575 | match (constant defined in the EIP-7575 text) | ⚠️ not a selector XOR — note below |
| `0xce3bbe50` | ERC-7540 async deposit | match | **match** — XOR of `requestDeposit`, `pendingDepositRequest`, `claimableDepositRequest`, `deposit`, `mint` (the claim overloads) |
| `0x620ee8e4` | ERC-7540 async redeem | match | **match** — XOR of `requestRedeem`, `pendingRedeemRequest`, `claimableRedeemRequest` |

**Note on `0x2f0a18c5`:** the ERC-7575 interface ID is a constant *defined in the spec text
itself*; the naive `keccak("asset()") ^ keccak("share()")` gives `0x9000d36a`, so the spec
text — not selector algebra — is the authority here, and the contract matches the spec text.

Live query results: all six spec-mandated IDs return `true`, an unknown ID (`0xffffffff`)
returns `false`, and `share()` returns the vault's own address (`1 passed / 0 failed`). The
committed suite covers the same six constants in `testSupportsInterfaceAndShare()`; the
one-off run adds the spec-source cross-check on top.

### Coverage gaps (machine-generated with `forge coverage --report gaps`)

The low branch figure (54.55%) is dominated by the *failure directions* of defensive guards
(`ZeroAmount`, `ZeroAddress`, `ExceedsClaimable`, `InsufficientLiquidity`, the deliberate
`preview*` reverts) while happy paths are fully covered. The genuinely uncovered items:

- `setManager()` — owner-only manager rotation, never exercised by a test (the other fully
  uncovered function is the 3-arg `mint(shares, receiver, controller)` overload; the 2-arg
  variant is fuzzed);
- the ERC-20-allowance branch of `requestRedeem` (`_spendAllowance`) — the owner and operator
  paths are covered; a third-party spender with an allowance is not;
- the "received 0" reverts of `requestDeposit` / `reportYield` (an asset whose transfer fee
  eats the whole amount) and the liquidity-cap direction of `maxWithdraw`;
- `fulfillRedeems`' defensive `assets > nav` `continue`, which exists only for the case where
  an accounting invariant is already broken.

### Lint findings (retained, documented)

`forge lint` reports two `missing-events-arithmetic` findings: `totalPendingDepositAssets`
(line 323) and `redeemReserves` (line 366). Both are gas-cached *derived totals* that
`fulfillDeposits` / `fulfillRedeems` write once per call instead of per iteration. Every
user-visible state change in those same calls emits its event (`DepositRequest`,
`RedeemRequest`, `DepositFulfilled`, `RedeemFulfilled`, the cancel events); only the derived
arithmetic aggregates move without one. Informational severity (off-chain indexer
convenience), no trust impact.

**Repository hygiene** (checked 2026-12-13): no private keys or secrets in the tracked tree —
`git ls-files` contains no `.env`, key, or broadcast artifact. Deploy keys and RPC URLs come
from a git-ignored `.env` (`.env.example` is committed with `PRIVATE_KEY=0x...` placeholders
only). Local and Base-Sepolia-testnet `broadcast/` runs, plus `out/` and `cache/`, are
git-ignored. **CI** (`.github/workflows/test.yml`) runs `forge fmt --check`, `forge build`
and `forge test -vvv` on every push to `main` and on every PR.

This section is a tool-based re-verification; the repo remains **not audited by a third
party** — treat it as a reference implementation (residual risks are listed under
[Security notes & limitations](#security-notes--limitations) and in
[`AUDIT.md`](./AUDIT.md)).

---

## Deployment

```bash
export PATH="$HOME/.foundry/bin:$PATH"

ASSET=0x... \
OWNER=0x... \
MANAGER=0x... \
forge script script/Deploy.s.sol:Deploy \
  --rpc-url "$RPC_URL" \
  --broadcast
```

| Variable | Required | Description |
| --- | --- | --- |
| `ASSET` | yes | Underlying ERC-20 |
| `OWNER` | no | Vault owner (defaults to broadcaster) |
| `MANAGER` | no | Request fulfiller (defaults to `OWNER`) |
| `VAULT_NAME` | no | Defaults to `Async ERC-7540 Vault` |
| `VAULT_SYMBOL` | no | Defaults to `a7540` |

---

## Local end-to-end demo

One command spins up a throwaway Anvil chain, deploys a mock ERC-20 and the vault, then runs the
complete lifecycle and verifies the resulting state on-chain:

```bash
export PATH="$HOME/.foundry/bin:$PATH"
./script/demo.sh
```

Sample run:

```text
=== Async ERC-7540 vault ===
asset decimals / share decimals: 18 21
--- Phase 1: async deposit ---
asset balance before deposit: 1000000
requested deposit:           100000 mUSD
pending deposit:             100000 mUSD
claimable before fulfill:    0 mUSD
claimable after fulfill:     100000 mUSD
claimable shares:            100000
claimed shares:              100000
share balance after claim:   100000
vault totalAssets:           100000 mUSD
--- Phase 2: manager reports yield ---
yield reported:              10000 mUSD
vault totalAssets after yield: 110000 mUSD
--- Phase 3: async redeem ---
requested redeem (shares):   50000
claimable redeem (shares):   50000
assets received on redeem:   54999 mUSD
asset balance after redeem:  954999 mUSD
remaining share balance:     50000
remaining vault totalAssets: 55000 mUSD
```

`54999` is integer division of 54,999.999… mUSD: the one-wei shortfall is the ERC-4626
virtual-share offset (`_decimalsOffset = 3`) that makes donation/inflation attacks uneconomical.
The driver starts and stops Anvil itself and uses Anvil's publicly known account #0, so no keys
or funds are needed. Narration lives in `script/LocalDemo.s.sol`; `script/demo.sh` re-queries the
deployed vault with `cast` to confirm the final balances.

---

## Security notes & limitations

- **Manager trust.** The manager chooses *when* to fulfill and *at what exchange rate*
  (via `reportYield` / current NAV). A production vault should constrain this with an oracle,
  a timelock, an epoch mechanism and/or a governance process.
- **Assets are not deployed.** This reference keeps assets idle in the vault. A real vault
  would add a strategy adapter and a liquidity buffer for redemptions.
- **Single aggregate request ID.** Fine for this design; per-request isolation would need
  request structs keyed by `requestId`.
- **No pause / emergency mode.** Add `Pausable` and a guarded recovery path if needed.
- **Rounding.** Deposits round shares down, redemptions round assets down; the virtual share
  offset protects the vault from inflation attacks. Partial claims promote to a full claim when
  rounding would otherwise strand a ledger. Dust can remain in the vault and is cancellable.
- **Fee-on-transfer assets.** Only received amounts are credited; a token that rebases down or
  blacklists accounts can still break solvency assumptions. If the balance falls below pending
  deposits, cancellations are first-come-first-served; redemption claims cannot touch the
  pending custody that remains.
- **Not audited.** Do not use with real funds without a professional review. An internal review
  and hardening pass is documented in [`AUDIT.md`](./AUDIT.md).

---

## File layout

```text
erc7540-async-vault/
├── foundry.toml
├── remappings.txt
├── src/
│   └── AsyncERC7540Vault.sol
├── test/
│   ├── AsyncERC7540Vault.t.sol
│   ├── VaultHardening.t.sol
│   ├── VaultInsolvency.t.sol
│   ├── VaultInvariant.t.sol
│   └── mocks/MockERC20.sol
└── script/
    ├── Deploy.s.sol
    ├── DeployTestnet.s.sol
    ├── LocalDemo.s.sol
    └── demo.sh
```
