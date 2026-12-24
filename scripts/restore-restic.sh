#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/restic-common.sh
source "$SCRIPT_DIR/restic-common.sh"
restic_load_config

PROJECT_ROOT=$(project_root)
ENV_FILE="$PROJECT_ROOT/.env"
STAGING_DIR=/root/hermes-restic-restore
STAGED_ARCHIVE="$STAGING_DIR/hermes-backup.zip"
ARCHIVE_PATH=/root/hermes-restic-staging/hermes-backup.zip
STATUS_FILE=/root/hermes-restore-status
CRON_FILE=/etc/cron.d/hermes

[[ $EUID -eq 0 ]] || { echo "Run restore-restic as root." >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "Missing project .env: $ENV_FILE" >&2; exit 1; }
[[ -n "${HERMES_DATA_DIR:-}" ]] || { echo "HERMES_DATA_DIR was not exported by Make." >&2; exit 1; }

if [[ ${HERMES_OLD_VPS_STOPPED:-} != yes ]]; then
    if [[ ! -t 0 ]]; then
        echo "Confirm the old VPS is stopped with HERMES_OLD_VPS_STOPPED=yes." >&2
        exit 1
    fi
    answer=''
    read -r -p "Confirm the old VPS is stopped or deleted by typing STOPPED: " answer
    [[ $answer == STOPPED ]] || { echo "Restore cancelled." >&2; exit 1; }
fi

install -d -m 0700 "$HERMES_DATA_DIR" "$STAGING_DIR"
rm -f "$STAGED_ARCHIVE"
IMPORT_LOG=''
cleanup() {
    rm -f "$STAGED_ARCHIVE"
    [[ -z "$IMPORT_LOG" ]] || rm -f "$IMPORT_LOG"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

echo "Checking Restic repository and selecting the latest Hermes snapshot."
snapshot_json=$(restic_run snapshots --json --tag hermes --host hermes)
snapshot_id=$(python3 -c '
import json, sys
items = json.load(sys.stdin)
if not items:
    raise SystemExit("No Hermes snapshots found")
from datetime import datetime
items.sort(key=lambda item: datetime.fromisoformat(item["time"].replace("Z", "+00:00")).timestamp())
print(items[-1]["id"])
' <<< "$snapshot_json")
[[ -n "$snapshot_id" ]] || { echo "No Hermes snapshot found." >&2; exit 1; }

restic_run dump "$snapshot_id" "$ARCHIVE_PATH" > "$STAGED_ARCHIVE"
chmod 0600 "$STAGED_ARCHIVE"
python3 - "$STAGED_ARCHIVE" <<'PY'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    bad = archive.testzip()
    if bad is not None:
        raise SystemExit(f"Archive integrity check failed at {bad}")
PY

compose=(docker compose -f "$PROJECT_ROOT/docker-compose.yml" --project-directory "$PROJECT_ROOT")
"${compose[@]}" stop hermes >/dev/null 2>&1 || true

run_import() {
    "${compose[@]}" run -T --rm --no-deps \
        -v "$STAGING_DIR:/restic-restore:ro" \
        -e HERMES_HOME=/opt/data \
        --entrypoint hermes hermes import "$@"
}

echo "Importing snapshot $snapshot_id into HERMES_DATA_DIR."
IMPORT_LOG=$(mktemp /run/hermes-import.XXXXXX)
if run_import --force /restic-restore/hermes-backup.zip >"$IMPORT_LOG" 2>&1; then
    cat "$IMPORT_LOG"
else
    cat "$IMPORT_LOG" >&2
    if grep -Fq 'hermes import --force --' "$IMPORT_LOG"; then
        echo "Hermes requested a memory-provider second pass; retrying its documented form."
        if ! run_import --force -- /restic-restore/hermes-backup.zip >"$IMPORT_LOG" 2>&1; then
            cat "$IMPORT_LOG" >&2
            echo "Hermes second-pass import failed." >&2
            exit 1
        fi
        cat "$IMPORT_LOG"
    else
        echo "Hermes import failed. Inspect the output and archive before retrying." >&2
        exit 1
    fi
fi
rm -f "$IMPORT_LOG"
IMPORT_LOG=''

"${compose[@]}" up -d hermes
container_id=$("${compose[@]}" ps -q hermes)
[[ -n "$container_id" ]] || { echo "Hermes container did not start." >&2; exit 1; }

healthy=0
for _ in $(seq 1 120); do
    state=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container_id" 2>/dev/null || true)
    if [[ $state == healthy || $state == running ]]; then
        healthy=1
        break
    fi
    if [[ $state == unhealthy || $state == exited || $state == dead ]]; then
        break
    fi
    sleep 2
done
[[ $healthy -eq 1 ]] || { echo "Hermes did not become healthy; inspect docker compose logs." >&2; exit 1; }

"${compose[@]}" exec -T hermes hermes cron list --all
"${compose[@]}" exec -T hermes hermes sessions list

project_commit=$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
hermes_version=${HERMES_VERSION:-unknown}

cron_tmp=$(mktemp /etc/cron.d/hermes.XXXXXX)
printf -v project_quoted '%q' "$PROJECT_ROOT"
make_path=$(command -v make)
printf -v make_quoted '%q' "$make_path"
cat > "$cron_tmp" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/10 * * * * root cd $project_quoted && $make_quoted backup-restic >> /root/backup.log 2>&1
EOF
chown root:root "$cron_tmp"
chmod 0644 "$cron_tmp"
mv -f "$cron_tmp" "$CRON_FILE"

if command -v systemctl >/dev/null 2>&1; then
    if systemctl cat cron.service >/dev/null 2>&1; then
        systemctl enable --now cron.service
    elif systemctl cat crond.service >/dev/null 2>&1; then
        systemctl enable --now crond.service
    else
        echo "Cron entry installed, but no cron.service or crond.service was found." >&2
        exit 1
    fi
else
    echo "Cron entry installed, but systemctl is unavailable; enable cron manually." >&2
    exit 1
fi

prune_result=success
if ! make -C "$PROJECT_ROOT" prune-restic >> /root/backup.log 2>&1; then
    prune_result=warning
    echo "WARNING: restore succeeded and cron is installed, but Restic pruning failed. Check the repository and /root/backup.log; backups remain scheduled." >&2
fi

cat > "$STATUS_FILE.tmp" <<EOF
snapshot_id=$snapshot_id
restored_at=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
restic_restore=success
hermes_import=success
project_commit=$project_commit
hermes_version=$hermes_version
prune=$prune_result
cron=installed
EOF
chmod 0600 "$STATUS_FILE.tmp"
mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"

echo "Hermes restore completed. Snapshot: $snapshot_id; prune: $prune_result."
