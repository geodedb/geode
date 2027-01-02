#!/bin/bash
set -euo pipefail
# Queries go to a server of this script's own.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../lib/throwaway_server.sh"
start_throwaway_server

echo "Testing TDE error exit code..."
echo "CALL tde.configure_provider('InvalidProvider') YIELD status RETURN status" | gq --format json - >/dev/null 2>&1
tde_exit=$?
echo "TDE error exit code: $tde_exit"

echo ""
echo "Testing CDC error exit code..."
echo "CALL cdc.set_guardrail('invalid', -1) YIELD status RETURN status" | gq --format json - >/dev/null 2>&1
cdc_exit=$?
echo "CDC error exit code: $cdc_exit"

echo ""
echo "Testing successful query exit code..."
echo "RETURN 1" | gq --format json - >/dev/null 2>&1
success_exit=$?
echo "Success exit code: $success_exit"
