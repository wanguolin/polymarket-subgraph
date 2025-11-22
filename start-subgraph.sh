#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

GRAPH_NODE_URL="${GRAPH_NODE_URL:-http://localhost:8020/}"
GRAPH_IPFS_URL="${GRAPH_IPFS_URL:-http://localhost:5001/}"
VERSION_PREFIX="${VERSION_PREFIX:-v$(date +%Y%m%d%H%M%S)}"

declare -a SUBGRAPHS=(
  "orderbook"
  "pnl"
)

echo "Using Graph Node: ${GRAPH_NODE_URL}"
echo "Using IPFS: ${GRAPH_IPFS_URL}"
echo "Version prefix: ${VERSION_PREFIX}"

deploy_subgraph() {
  local name="$1"
  local version_label="${VERSION_PREFIX}-${name}"
  local display="${name}-subgraph"

  echo "=============================="
  echo "Deploying ${display}"
  echo "=============================="

  yarn "${name}:codegen"
  yarn "${name}:build"

  if ! yarn "${name}:create-local"; then
    echo "create-local skipped (likely already exists)"
  fi

  yarn graph deploy \
    --node "${GRAPH_NODE_URL}" \
    --ipfs "${GRAPH_IPFS_URL}" \
    --version-label "${version_label}" \
    "${display}" "./${name}-subgraph/subgraph.yaml"
}

for subgraph in "${SUBGRAPHS[@]}"; do
  deploy_subgraph "${subgraph}"
done

echo "All subgraphs deployed."

