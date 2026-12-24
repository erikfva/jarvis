#!/usr/bin/env bash

restic_load_config() {
    local env_file=${RESTIC_ENV_FILE:-}
    if [[ -z "$env_file" ]]; then
        local root
        root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
        if [[ -r "$root/.env.restic" ]]; then
            env_file="$root/.env.restic"
        else
            env_file=/root/hermes-backup.env
        fi
    fi
    if [[ ! -r "$env_file" ]]; then
        echo "Missing readable Restic environment file: $env_file" >&2
        return 1
    fi

    # shellcheck disable=SC1090
    source "$env_file"
    : "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY is required}"
    : "${RESTIC_PASSWORD:?RESTIC_PASSWORD is required}"
    : "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
    : "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"

    if ! declare -p RESTIC_BACKEND_ARGS 2>/dev/null | grep -q '^declare -a'; then
        echo "RESTIC_BACKEND_ARGS must be a Bash array in $env_file" >&2
        return 1
    fi
}

restic_run() {
    restic "${RESTIC_BACKEND_ARGS[@]}" "$@"
}

project_root() {
    cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P
}
