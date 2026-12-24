#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/restic-common.sh
source "$SCRIPT_DIR/restic-common.sh"
restic_load_config

PROJECT_ROOT=$(project_root)
ENV_FILE="$PROJECT_ROOT/.env"
STAGING_DIR=/root/hermes-restic-staging
HOST_ARCHIVE="$STAGING_DIR/hermes-backup.zip"
CONTAINER_ARCHIVE="/tmp/hermes-restic-backup-$$.zip"
LOCK_FILE=/run/lock/hermes-restic-backup.lock

[[ $EUID -eq 0 ]] || { echo "Run backup-restic as root." >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "Missing project .env: $ENV_FILE" >&2; exit 1; }
[[ -n "${HERMES_DATA_DIR:-}" ]] || { echo "HERMES_DATA_DIR was not exported by Make." >&2; exit 1; }

install -d -m 0700 "$STAGING_DIR" /run/lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "A Hermes Restic backup is already running; skipping this invocation."
    exit 0
fi

cleanup() {
    docker compose -f "$PROJECT_ROOT/docker-compose.yml" exec -T hermes \
        rm -f "$CONTAINER_ARCHIVE" >/dev/null 2>&1 || true
    rm -f "$HOST_ARCHIVE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

compose=(docker compose -f "$PROJECT_ROOT/docker-compose.yml" --project-directory "$PROJECT_ROOT")
"${compose[@]}" exec -T hermes hermes backup -o "$CONTAINER_ARCHIVE"
"${compose[@]}" cp "hermes:$CONTAINER_ARCHIVE" "$HOST_ARCHIVE"
chmod 0600 "$HOST_ARCHIVE"

echo "Creating encrypted Hermes snapshot."
restic_run --retry-lock 20m backup \
    --tag hermes --host hermes \
    "$HOST_ARCHIVE" "$ENV_FILE"

date -u +'%Y-%m-%dT%H:%M:%SZ' > "$STAGING_DIR/last-backup.tmp"
chmod 0600 "$STAGING_DIR/last-backup.tmp"
mv -f "$STAGING_DIR/last-backup.tmp" /root/last-backup
echo "Hermes Restic backup completed successfully."
