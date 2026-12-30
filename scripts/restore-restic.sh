#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/restic-common.sh
source "$SCRIPT_DIR/restic-common.sh"
restic_load_config

PROJECT_ROOT=$(project_root)
ENV_FILE="$PROJECT_ROOT/.env"
if [[ ${HERMES_DATA_DIR:-} = /* ]]; then
    HOST_DATA_DIR=$HERMES_DATA_DIR
else
    HOST_DATA_DIR="$PROJECT_ROOT/${HERMES_DATA_DIR:-./data}"
fi
CRON_JOBS_FILE="$HOST_DATA_DIR/cron/jobs.json"
STAGING_DIR=${RESTIC_RESTORE_STAGING_DIR:-$HOST_DATA_DIR/.restic-restore}
STAGED_ARCHIVE="$STAGING_DIR/hermes-backup.zip"
RESTORED_CRON_STATE="$STAGING_DIR/active-cron-job-ids.txt"
ARCHIVE_PATH=/root/hermes-restic-staging/hermes-backup.zip
CRON_STATE_PATH=/root/hermes-restic-staging/active-cron-job-ids.txt
STATUS_FILE=/root/hermes-restore-status

[[ $EUID -eq 0 ]] || { echo "Run restore-restic as root." >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "Missing project .env: $ENV_FILE" >&2; exit 1; }
[[ -n "${HERMES_DATA_DIR:-}" ]] || { echo "HERMES_DATA_DIR was not exported by Make." >&2; exit 1; }

install -d -m 0700 "$HERMES_DATA_DIR" "$STAGING_DIR"
stage_uid=${HERMES_UID:-10000}
stage_gid=${HERMES_GID:-10000}
[[ $stage_uid =~ ^[0-9]+$ && $stage_gid =~ ^[0-9]+$ ]] || {
    echo "HERMES_UID and HERMES_GID must be numeric for restore staging permissions." >&2
    exit 1
}
chown "$stage_uid:$stage_gid" "$STAGING_DIR"
chmod 0700 "$STAGING_DIR"
# The one-off Hermes CLI below overrides the image entrypoint, so the normal
# s6 boot hook that fixes /opt/data ownership does not run. Prepare the mounted
# state tree for the hermes user before invoking import or cron commands.
chown -R "$stage_uid:$stage_gid" "$HOST_DATA_DIR"
chmod 0700 "$HOST_DATA_DIR"
rm -f "$STAGED_ARCHIVE"
IMPORT_LOG=''
CRON_PREFLIGHT_LOG=''
CRON_ACTION_LOG=''
ONE_OFF_CONTAINER_NAME=''
cleanup() {
    rm -f "$STAGED_ARCHIVE"
    rm -f "$RESTORED_CRON_STATE"
    [[ -z "$IMPORT_LOG" ]] || rm -f "$IMPORT_LOG"
    [[ -z "$CRON_PREFLIGHT_LOG" ]] || rm -f "$CRON_PREFLIGHT_LOG"
    [[ -z "$CRON_ACTION_LOG" ]] || rm -f "$CRON_ACTION_LOG"
    if [[ -n "$ONE_OFF_CONTAINER_NAME" ]]; then
        docker stop --time 30 "$ONE_OFF_CONTAINER_NAME" >/dev/null 2>&1 || true
        docker rm -f "$ONE_OFF_CONTAINER_NAME" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

echo "Checking Restic repository and selecting the latest Hermes snapshot."
snapshot_json=$(restic_run snapshots --json --tag hermes --host hermes)
snapshot_id=$(python3 -c '
import json, re, sys
items = json.load(sys.stdin)
if not items:
    raise SystemExit("No Hermes snapshots found")
from datetime import datetime
def snapshot_time(item):
    value = item["time"].replace("Z", "+00:00")
    # Restic may emit nanoseconds; datetime.fromisoformat accepts at most six
    # fractional digits. Truncate excess precision for chronological ordering.
    value = re.sub(r"(\.\d{6})\d+(?=[+-]\d{2}:\d{2}$)", r"\1", value)
    return datetime.fromisoformat(value).timestamp()
items.sort(key=snapshot_time)
print(items[-1]["id"])
' <<< "$snapshot_json")
[[ -n "$snapshot_id" ]] || { echo "No Hermes snapshot found." >&2; exit 1; }

restic_run dump "$snapshot_id" "$ARCHIVE_PATH" > "$STAGED_ARCHIVE"
chown "$stage_uid:$stage_gid" "$STAGED_ARCHIVE"
chmod 0600 "$STAGED_ARCHIVE"
restic_run dump "$snapshot_id" "$CRON_STATE_PATH" > "$RESTORED_CRON_STATE"
chmod 0600 "$RESTORED_CRON_STATE"
python3 - "$RESTORED_CRON_STATE" <<'PY'
import re
import sys
for line in open(sys.argv[1], encoding="utf-8"):
    job_id = line.strip()
    if job_id and not re.fullmatch(r"[A-Za-z0-9_-]+", job_id):
        raise SystemExit("Backup contains an invalid cron job id")
PY
python3 - "$STAGED_ARCHIVE" <<'PY'
import sys
import zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    bad = archive.testzip()
    if bad is not None:
        raise SystemExit(f"Archive integrity check failed at {bad}")
PY

compose=(docker compose -f "$PROJECT_ROOT/docker-compose.yml" --project-directory "$PROJECT_ROOT")
if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
    # shellcheck source=scripts/docker-hermes-runtime.sh
    source "$SCRIPT_DIR/docker-hermes-runtime.sh"
    docker_hermes_runtime_init
    docker_hermes_stop
else
    container_ids=$("${compose[@]}" ps -q hermes) || {
        echo "Could not inspect the Hermes Compose service; refusing to import while it may be running." >&2
        exit 1
    }
    while IFS= read -r container_id; do
        [[ -n "$container_id" ]] || continue
        state=$(docker inspect --format '{{.State.Status}}' "$container_id") || {
            echo "Could not inspect Hermes container $container_id; refusing to import." >&2
            exit 1
        }
        if [[ $state == running || $state == restarting || $state == paused ]]; then
            if ! "${compose[@]}" stop hermes; then
                echo "Could not stop the Hermes gateway; refusing to import into its data directory." >&2
                exit 1
            fi
            state=$(docker inspect --format '{{.State.Status}}' "$container_id") || {
                echo "Could not verify Hermes stopped; refusing to import." >&2
                exit 1
            }
        fi
        if [[ $state != exited && $state != dead && $state != created ]]; then
            echo "Hermes container is still active (state: $state); refusing to import." >&2
            exit 1
        fi
    done <<< "$container_ids"
fi

stop_oneoff() {
    local name=$1 state
    if ! docker inspect "$name" >/dev/null 2>&1; then
        return 0
    fi
    state=$(docker inspect --format '{{.State.Status}}' "$name")
    if [[ $state == running || $state == restarting || $state == paused ]]; then
        echo "Stopping temporary Hermes container $name before continuing."
        docker stop --time 30 "$name" >/dev/null 2>&1 || true
    fi
    state=$(docker inspect --format '{{.State.Status}}' "$name")
    if [[ $state != exited && $state != dead && $state != created ]]; then
        echo "Temporary Hermes container $name did not exit (state: $state)." >&2
        return 1
    fi
    docker rm "$name" >/dev/null
}

run_hermes() {
    local container_name status=0
    container_name="hermes-restore-$$_${RANDOM}"
    ONE_OFF_CONTAINER_NAME=$container_name
    if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
        timeout --foreground 30m bash -c '
            source "$1"
            shift
            docker_hermes_cli_run "$@"
        ' _ "$SCRIPT_DIR/docker-hermes-runtime.sh" "$container_name" "$STAGING_DIR:/restic-restore:ro" "$@" || status=$?
    else
        timeout --foreground 30m "${compose[@]}" run -T --name "$container_name" --no-deps \
            -v "$STAGING_DIR:/restic-restore:ro" \
            -e HERMES_HOME=/opt/data \
            --entrypoint hermes hermes "$@" || status=$?
    fi
    if ! stop_oneoff "$container_name"; then
        return 125
    fi
    ONE_OFF_CONTAINER_NAME=''
    return "$status"
}
run_import() { run_hermes import "$@"; }

verify_saved_cron_state() {
    local expected_file=$1
    python3 - "$CRON_JOBS_FILE" "$expected_file" <<'PY'
import json
import pathlib
import sys

jobs_path = pathlib.Path(sys.argv[1])
expected_path = pathlib.Path(sys.argv[2])
expected = {line.strip() for line in expected_path.read_text().splitlines() if line.strip()}
if jobs_path.exists():
    data = json.loads(jobs_path.read_text(encoding="utf-8-sig"))
    jobs = data.get("jobs", []) if isinstance(data, dict) else data
else:
    jobs = []
if not isinstance(jobs, list):
    raise SystemExit("Hermes cron store has an unexpected format")
active = {
    str(job["id"])
    for job in jobs
    if isinstance(job, dict)
    and job.get("id")
    and job.get("enabled", True)
    and str(job.get("state", "")).lower() not in {"paused", "completed"}
}
if active != expected:
    print("Restored active cron job ids do not match the backup state.", file=sys.stderr)
    print(f"Expected: {sorted(expected)}", file=sys.stderr)
    print(f"Found: {sorted(active)}", file=sys.stderr)
    raise SystemExit(1)
PY
}

rollback_cron_resumes() {
    local active_ids job_id rollback_failed=0
    active_ids=$(python3 - "$CRON_JOBS_FILE" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
if not path.exists():
    raise SystemExit(0)
data = json.loads(path.read_text(encoding="utf-8-sig"))
jobs = data.get("jobs", []) if isinstance(data, dict) else data
if not isinstance(jobs, list):
    raise SystemExit("Hermes cron store has an unexpected format")
for job in jobs:
    if not isinstance(job, dict):
        continue
    state = str(job.get("state", "")).lower()
    if job.get("id") and job.get("enabled", True) and state not in {"paused", "completed"}:
        print(job["id"])
PY
) || return 1

    while IFS= read -r job_id; do
        [[ -n "$job_id" ]] || continue
        if ! run_hermes cron pause "$job_id" >"$CRON_ACTION_LOG" 2>&1; then
            cat "$CRON_ACTION_LOG" >&2
            rollback_failed=1
        fi
    done <<< "$active_ids"

    if ! verify_saved_cron_state /dev/null; then
        rollback_failed=1
    fi
    return "$rollback_failed"
}

echo "Importing snapshot $snapshot_id into HERMES_DATA_DIR."
echo "Using restore staging directory: $STAGING_DIR"
[[ -s "$STAGED_ARCHIVE" ]] || { echo "Restored Hermes archive is missing or empty: $STAGED_ARCHIVE" >&2; exit 1; }
IMPORT_LOG=$(mktemp /run/hermes-import.XXXXXX)
if run_import --force /restic-restore/hermes-backup.zip >"$IMPORT_LOG" 2>&1; then
    import_status=0
else
    import_status=$?
fi
cat "$IMPORT_LOG"
if [[ $import_status -eq 124 ]]; then
    echo "Hermes import exceeded the 30-minute limit; temporary container was stopped." >&2
    exit 1
fi

# Hermes can request the second memory-provider pass while exiting with status
# zero. The printed retry instruction, not the first process status, decides.
if grep -Fq 'hermes import --force --' "$IMPORT_LOG"; then
    echo "Hermes requested a memory-provider second pass; retrying its documented form."
    if run_import --force -- /restic-restore/hermes-backup.zip >"$IMPORT_LOG" 2>&1; then
        import_status=0
    else
        import_status=$?
    fi
    cat "$IMPORT_LOG"
    if [[ $import_status -eq 124 ]]; then
        echo "Hermes second-pass import exceeded the 30-minute limit; temporary container was stopped." >&2
        exit 1
    fi
    if grep -Fq 'hermes import --force --' "$IMPORT_LOG"; then
        echo "Hermes still requests another import pass; refusing to start the gateway." >&2
        exit 1
    fi
fi
if [[ $import_status -ne 0 ]]; then
    echo "Hermes import failed. Inspect the output and archive before retrying." >&2
    exit 1
fi
rm -f "$IMPORT_LOG"
IMPORT_LOG=''

echo "Inspecting all restored cron jobs before starting the gateway."
CRON_PREFLIGHT_LOG=$(mktemp /run/hermes-cron-preflight.XXXXXX)
if ! run_hermes cron list --all >"$CRON_PREFLIGHT_LOG" 2>&1; then
    cat "$CRON_PREFLIGHT_LOG" >&2
    echo "Could not inspect restored cron state; refusing gateway startup." >&2
    exit 1
fi
cat "$CRON_PREFLIGHT_LOG"
if grep -Eqi '\[active\]' "$CRON_PREFLIGHT_LOG"; then
    echo "Archive unexpectedly contains active cron jobs; refusing gateway startup." >&2
    exit 1
fi
rm -f "$CRON_PREFLIGHT_LOG"
CRON_PREFLIGHT_LOG=''

CRON_ACTION_LOG=$(mktemp /run/hermes-cron-actions.XXXXXX)
while IFS= read -r job_id; do
    [[ -n "$job_id" ]] || continue
    if ! run_hermes cron resume "$job_id" >"$CRON_ACTION_LOG" 2>&1; then
        cat "$CRON_ACTION_LOG" >&2
        echo "Could not restore the saved enabled state for cron job $job_id; pausing any jobs already resumed." >&2
        if ! rollback_cron_resumes; then
            echo "Could not return all restored jobs to paused state. Inspect Hermes cron state before retrying restore." >&2
        fi
        exit 1
    fi
    cat "$CRON_ACTION_LOG"
done < "$RESTORED_CRON_STATE"
if ! verify_saved_cron_state "$RESTORED_CRON_STATE"; then
    echo "Restored cron state does not match the saved job states; pausing active jobs before refusing gateway startup." >&2
    if ! rollback_cron_resumes; then
        echo "Could not return all restored jobs to paused state. Inspect Hermes cron state before retrying restore." >&2
    fi
    exit 1
fi
rm -f "$CRON_ACTION_LOG"
CRON_ACTION_LOG=''

if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
    docker_hermes_start
    container_id=$DOCKER_HERMES_NAME
else
    "${compose[@]}" up -d hermes
    container_id=$("${compose[@]}" ps -q hermes)
fi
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
[[ $healthy -eq 1 ]] || { echo "Hermes did not become healthy; inspect the container logs." >&2; exit 1; }

if [[ ${HERMES_RUNTIME:-compose} == prod ]]; then
    docker exec "$container_id" hermes cron list --all
    docker exec "$container_id" hermes sessions list
else
    "${compose[@]}" exec -T hermes hermes cron list --all
    "${compose[@]}" exec -T hermes hermes sessions list
fi

project_commit=$(git -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
hermes_version=${HERMES_VERSION:-unknown}

"$SCRIPT_DIR/install-backup-cron.sh"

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
