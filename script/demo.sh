#!/usr/bin/env bash
# Runs the demo loop on the deployed contracts and prints the measured latency.
#   export PRIVATE_KEY=0x...
#   ./script/demo.sh
set -euo pipefail
cd "$(dirname "$0")/.."

: "${PRIVATE_KEY:?export PRIVATE_KEY first}"
ORIGIN_RPC="${ORIGIN_RPC:-https://sepolia.base.org}"
LASNA_RPC="${LASNA_RPC:-https://lasna-rpc.rnk.dev/}"
export PRIVATE_KEY ORIGIN_RPC LASNA_RPC

echo "== 1. arm a stop-loss and a take-profit"
forge script script/Demo.s.sol:Demo --rpc-url "$ORIGIN_RPC" --broadcast --sig "place()"
sleep 5   # let Lasna mirror the two OrderPlaced events

echo "== 2. crash the price (crosses the stop-loss)"
forge script script/Demo.s.sol:Demo --rpc-url "$ORIGIN_RPC" --broadcast --sig "crash()"
sleep 10

echo "== 3. pump the price (crosses the take-profit)"
forge script script/Demo.s.sol:Demo --rpc-url "$ORIGIN_RPC" --broadcast --sig "pump()"
sleep 10

echo "== 4. full-loop latency"
node script/measure-latency.mjs
