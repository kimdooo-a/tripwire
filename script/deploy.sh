#!/usr/bin/env bash
# Deploys the whole loop: origin contracts (Base Sepolia by default) + reactive contract (Lasna).
# The key is read from the PRIVATE_KEY environment variable and never written to disk.
#
#   export PRIVATE_KEY=0x...            # deployer, funded on the origin chain and on Lasna
#   ./script/deploy.sh                  # Base Sepolia
#   ORIGIN_RPC=https://sepolia.unichain.org ./script/deploy.sh   # Unichain Sepolia
set -euo pipefail
cd "$(dirname "$0")/.."

: "${PRIVATE_KEY:?export PRIVATE_KEY first}"
ORIGIN_RPC="${ORIGIN_RPC:-https://sepolia.base.org}"
LASNA_RPC="${LASNA_RPC:-https://lasna-rpc.rnk.dev/}"
export PRIVATE_KEY

ORIGIN_CHAIN_ID="$(cast chain-id --rpc-url "$ORIGIN_RPC")"
echo "origin chain id: $ORIGIN_CHAIN_ID"

# 0. Predict the reactive contract address from the deployer's Lasna nonce.
PREDICT_OUT="$(forge script script/PredictReactive.s.sol:PredictReactive --rpc-url "$LASNA_RPC" 2>&1)"
REACTIVE_ADDRESS="$(printf '%s\n' "$PREDICT_OUT" | sed -n 's/.*REACTIVE_ADDRESS=\(0x[0-9a-fA-F]\{40\}\).*/\1/p' | head -1)"
[ -n "$REACTIVE_ADDRESS" ] || { printf '%s\n' "$PREDICT_OUT"; echo "could not predict reactive address"; exit 1; }
echo "reactive contract will be: $REACTIVE_ADDRESS"
echo "do not send other Lasna transactions from this key until step 2 is done."

# 1. Origin: tokens, pair, vault (the vault trusts REACTIVE_ADDRESS).
REACTIVE_ADDRESS="$REACTIVE_ADDRESS" \
  forge script script/DeployOrigin.s.sol:DeployOrigin --rpc-url "$ORIGIN_RPC" --broadcast --slow

ORIGIN_JSON="deployments/${ORIGIN_CHAIN_ID}.json"
PAIR="$(node -p "require('./${ORIGIN_JSON}').pair")"
VAULT="$(node -p "require('./${ORIGIN_JSON}').vault")"

# 2. Lasna: the reactive contract, subscribed to the pair and the vault.
ORIGIN_CHAIN_ID="$ORIGIN_CHAIN_ID" PAIR="$PAIR" VAULT="$VAULT" REACTIVE_ADDRESS="$REACTIVE_ADDRESS" \
  forge script script/DeployReactive.s.sol:DeployReactive --rpc-url "$LASNA_RPC" --broadcast --slow

echo
echo "done. addresses: ${ORIGIN_JSON} and deployments/lasna.json"
echo "next: ./script/demo.sh"
