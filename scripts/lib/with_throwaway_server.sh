#!/usr/bin/env bash
# Run a command with a throwaway server: `gq` on PATH queries it.
set -euo pipefail
# shellcheck source=throwaway_server.sh
source "$(dirname "${BASH_SOURCE[0]}")/throwaway_server.sh"
start_throwaway_server
"$@"
