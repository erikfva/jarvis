#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/restic-common.sh
source "$SCRIPT_DIR/restic-common.sh"
restic_load_config

PROJECT_ROOT=$(project_root)
make_path=$(command -v make)

restic_version=$(restic version | awk 'NR == 1 { print $2 }')
if [[ $restic_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    restic_major=${BASH_REMATCH[1]}
    restic_minor=${BASH_REMATCH[2]}
    if (( restic_major == 0 && restic_minor < 14 )); then
        echo "Restic $restic_version is too old for repository format v2; version 0.14.0 or newer is required. Upgrade Restic and rerun make init." >&2
        exit 1
    fi
else
    echo "Could not determine the installed Restic version: $restic_version" >&2
    exit 1
fi

echo "Checking the configured Restic repository for Hermes data."
if restic_run cat config >/dev/null 2>&1; then
    repository_exists=1
else
    repository_exists=0
    # Restic init is safe as a probe: it creates a config only when this
    # repository path is genuinely empty, and refuses an existing repository.
    if restic_run init >/dev/null 2>&1; then
        echo "No Restic repository existed; initialized the first Hermes repository."
    elif restic_run cat config >/dev/null 2>&1; then
        # Another startup may have initialized it between the first check and
        # this init attempt. Continue through the existing-repository path.
        repository_exists=1
    else
        echo "Cannot read or initialize the Restic repository. Check credentials, endpoint, and network; refusing to create local first-run data." >&2
        exit 1
    fi
fi

if [[ $repository_exists -eq 1 ]]; then
    snapshot_json=$(restic_run snapshots --json --tag hermes --host hermes) || {
        echo "Could not list Hermes snapshots; refusing to start with empty data." >&2
        exit 1
    }
    snapshot_count=$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' <<<"$snapshot_json")
    if [[ $snapshot_count -eq 0 ]]; then
        all_snapshots=$(restic_run snapshots --json) || {
            echo "Could not list repository snapshots; refusing to start with empty data." >&2
            exit 1
        }
        all_snapshot_count=$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' <<<"$all_snapshots")
        if [[ $all_snapshot_count -gt 0 ]]; then
            echo "The Restic repository has snapshots but none tagged for Hermes. Refusing to start with empty data." >&2
            exit 1
        fi
        echo "The Restic repository is initialized but empty; treating it as a first run."
        repository_exists=0
    else
        echo "Found $snapshot_count Hermes snapshot(s); restoring the latest snapshot."
        "$make_path" -C "$PROJECT_ROOT" restore-restic HERMES_IMAGE_REF=
        exit 0
    fi
fi

echo "No prior Hermes repository data exists; starting a new Hermes instance."
"$make_path" -C "$PROJECT_ROOT" up HERMES_IMAGE_REF=

ready=0
for _ in $(seq 1 60); do
    if "$make_path" -C "$PROJECT_ROOT" health >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 2
done
if [[ $ready -ne 1 ]]; then
    echo "Hermes did not become ready; no initial snapshot was uploaded. Inspect 'make logs'." >&2
    exit 1
fi

echo "Uploading the initial Hermes snapshot."
"$make_path" -C "$PROJECT_ROOT" backup-restic
"$SCRIPT_DIR/install-backup-cron.sh"
echo "First-run initialization and initial S3-compatible backup completed."
