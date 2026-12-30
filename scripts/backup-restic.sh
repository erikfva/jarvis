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
HOST_CRON_STATE="$STAGING_DIR/active-cron-job-ids.txt"
CONTAINER_ARCHIVE="/tmp/hermes-restic-backup-$$.zip"
LOCK_FILE=/run/lock/hermes-restic-backup.lock

[[ $EUID -eq 0 ]] || { echo "Run backup-restic as root." >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "Missing project .env: $ENV_FILE" >&2; exit 1; }
[[ -n "${HERMES_DATA_DIR:-}" ]] || { echo "HERMES_DATA_DIR was not exported by Make." >&2; exit 1; }
if [[ $HERMES_DATA_DIR = /* ]]; then
    HOST_DATA_DIR=$HERMES_DATA_DIR
else
    HOST_DATA_DIR="$PROJECT_ROOT/$HERMES_DATA_DIR"
fi

install -d -m 0700 "$STAGING_DIR" /run/lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "A Hermes Restic backup is already running; skipping this invocation."
    exit 0
fi

cleanup() {
    if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
        docker_hermes_exec rm -f "$CONTAINER_ARCHIVE" >/dev/null 2>&1 || true
    else
        docker compose -f "$PROJECT_ROOT/docker-compose.yml" exec -T hermes \
            rm -f "$CONTAINER_ARCHIVE" >/dev/null 2>&1 || true
    fi
    rm -f "$HOST_ARCHIVE" "$HOST_CRON_STATE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

compose=(docker compose -f "$PROJECT_ROOT/docker-compose.yml" --project-directory "$PROJECT_ROOT")
if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
    # shellcheck source=scripts/docker-hermes-runtime.sh
    source "$SCRIPT_DIR/docker-hermes-runtime.sh"
    docker_hermes_runtime_init
fi
capture_enabled_cron_ids() {
    python3 - "$HOST_DATA_DIR/cron/jobs.json" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
if not path.exists():
    raise SystemExit(0)
data = json.loads(path.read_text())
jobs = data.get("jobs", []) if isinstance(data, dict) else data
if not isinstance(jobs, list):
    raise SystemExit("Hermes cron store has an unexpected format")
ids = []
for job in jobs:
    if not isinstance(job, dict):
        continue
    state = str(job.get("state", "")).lower()
    if job.get("enabled", True) and state not in {"paused", "completed"}:
        job_id = job.get("id")
        if job_id:
            ids.append(str(job_id))
for job_id in sorted(set(ids)):
    print(job_id)
PY
}

enabled_before=$(capture_enabled_cron_ids)
if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
    docker_hermes_exec hermes backup --routines-paused -o "$CONTAINER_ARCHIVE"
    docker cp "$DOCKER_HERMES_NAME:$CONTAINER_ARCHIVE" "$HOST_ARCHIVE"
else
    "${compose[@]}" exec -T hermes hermes backup --routines-paused -o "$CONTAINER_ARCHIVE"
    "${compose[@]}" cp "hermes:$CONTAINER_ARCHIVE" "$HOST_ARCHIVE"
fi
chmod 0600 "$HOST_ARCHIVE"
enabled_after=$(capture_enabled_cron_ids)
if [[ $enabled_before != "$enabled_after" ]]; then
    echo "Scheduled-job enabled state changed during archive creation; refusing an inconsistent backup." >&2
    exit 1
fi
printf '%s\n' "$enabled_before" > "$HOST_CRON_STATE"
chmod 0600 "$HOST_CRON_STATE"

echo "Creating encrypted Hermes snapshot."
restic_run --retry-lock 20m backup \
    --tag hermes --host hermes \
    "$HOST_ARCHIVE" "$HOST_CRON_STATE" "$ENV_FILE"

date -u +'%Y-%m-%dT%H:%M:%SZ' > "$STAGING_DIR/last-backup.tmp"
chmod 0600 "$STAGING_DIR/last-backup.tmp"
mv -f "$STAGING_DIR/last-backup.tmp" /root/last-backup
echo "Hermes Restic backup completed successfully."
