#!/usr/bin/env bash
# Runs the narrated end-to-end demo against a throwaway local Anvil chain.
#
#   ./script/demo.sh
#
# Deploys a mock ERC-20 and the async ERC-7540 vault, then runs the full lifecycle:
# requestDeposit -> fulfillDeposits -> deposit claim -> reportYield ->
# requestRedeem -> fulfillRedeems -> redeem claim. Verifies the result on-chain.
set -euo pipefail

export PATH="$HOME/.foundry/bin:$PATH"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

PORT="${ANVIL_PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
# Anvil account #0. Publicly known test key - never use it for real funds.
ANVIL_KEY="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
ANVIL_ADDR="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

ANVIL_PID=""
LOG="$(mktemp -t erc7540-demo.XXXXXX)"
cleanup() {
  rm -f "$LOG"
  if [[ -n "$ANVIL_PID" ]]; then
    kill "$ANVIL_PID" 2>/dev/null || true
    wait "$ANVIL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "Starting Anvil on ${RPC} ..."
anvil --port "$PORT" --chain-id 31337 --silent &
ANVIL_PID=$!

for _ in $(seq 1 100); do
  if cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
cast chain-id --rpc-url "$RPC" >/dev/null

OWNER="$ANVIL_ADDR" forge script script/LocalDemo.s.sol:LocalDemo \
  --rpc-url "$RPC" --private-key "$ANVIL_KEY" --broadcast -vv | tee "$LOG"

ASSET_ADDR="$(grep -oE 'demo\.asset=0x[0-9a-fA-F]{40}' "$LOG" | head -1 | cut -d= -f2 || true)"
VAULT_ADDR="$(grep -oE 'demo\.vault=0x[0-9a-fA-F]{40}' "$LOG" | head -1 | cut -d= -f2 || true)"

if [[ -n "$ASSET_ADDR" && -n "$VAULT_ADDR" ]]; then
  echo
  echo "--- verified against the live Anvil chain (not the simulation) ---"
  echo "vault address:       $VAULT_ADDR"
  echo "asset balance:       $(cast call "$ASSET_ADDR" 'balanceOf(address)(uint256)' "$ANVIL_ADDR" --rpc-url "$RPC")"
  echo "vault share balance: $(cast call "$VAULT_ADDR" 'balanceOf(address)(uint256)' "$ANVIL_ADDR" --rpc-url "$RPC")"
  echo "vault totalAssets:   $(cast call "$VAULT_ADDR" 'totalAssets()(uint256)' --rpc-url "$RPC")"
fi

echo
echo "Demo complete. Anvil is shutting down."
