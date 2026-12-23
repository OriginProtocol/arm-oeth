#!/bin/bash
# Find the execution timestamp of an executed timelock operation.
# Args: $1=operationId (bytes32), $2=rpc_url (archive node), $3=timelock_address, $4=tsDeployment
# Returns: ABI-encoded uint256 timestamp
#
# Binary search for the first block where the timelock reports the operation as done, which is final.
# Searching for the CallExecuted event instead would take thousands of queries: Base produces several
# blocks a second, and RPC providers limit the block range of a log query.
set -euo pipefail

OPERATION_ID=$1
RPC_URL=$2
TIMELOCK=$3
TS_DEPLOYMENT=$4

is_done() {
  cast call "$TIMELOCK" "isOperationDone(bytes32)(bool)" "$OPERATION_ID" --block "$1" --rpc-url "$RPC_URL"
}

# The operation is not done at LOW, and done at HIGH.
LOW=$(cast find-block "$TS_DEPLOYMENT" --rpc-url "$RPC_URL")
HIGH=$(cast block-number --rpc-url "$RPC_URL")

if [ "$(is_done "$LOW")" != "false" ] || [ "$(is_done "$HIGH")" != "true" ]; then
  echo "Operation $OPERATION_ID was not executed between blocks $LOW and $HIGH" >&2
  exit 1
fi

while [ $((HIGH - LOW)) -gt 1 ]; do
  MIDDLE=$(((LOW + HIGH) / 2))
  DONE=$(is_done "$MIDDLE")
  case "$DONE" in
    true) HIGH=$MIDDLE ;;
    false) LOW=$MIDDLE ;;
    *) echo "Unexpected isOperationDone result: $DONE" >&2; exit 1 ;;
  esac
done

TIMESTAMP=$(cast block "$HIGH" --field timestamp --rpc-url "$RPC_URL")
cast abi-encode "f(uint256)" "$TIMESTAMP"
