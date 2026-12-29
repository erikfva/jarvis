#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/restic-common.sh
source "$SCRIPT_DIR/restic-common.sh"
restic_load_config

[[ $EUID -eq 0 ]] || { echo "Run prune-restic as root." >&2; exit 1; }

echo "Pruning Hermes snapshots (tag=hermes, host=hermes)."
restic_run --retry-lock 20m forget \
    --tag hermes --host hermes \
    --keep-last 30 --keep-daily 7 --prune
