#!/usr/bin/env bash
set -euo pipefail

if [[ -z ${RESTIC_ENV_FILE:-} && ! -f .env.restic && ! -f /root/hermes-backup.env ]]; then
    echo "==> Restic credentials not configured; skipping Restic/cron package checks."
    exit 0
fi

packages=()
if ! command -v restic >/dev/null 2>&1; then
    packages+=(restic)
fi
if ! command -v cron >/dev/null 2>&1 && ! command -v crond >/dev/null 2>&1; then
    packages+=(cron)
fi

if ((${#packages[@]})); then
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "Missing ${packages[*]}; install them with your system package manager, then rerun make init." >&2
        exit 1
    fi

    if [[ $EUID -eq 0 ]]; then
        apt-get update
        apt-get install -y "${packages[@]}"
    elif command -v sudo >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y "${packages[@]}"
    else
        echo "Missing ${packages[*]}; rerun make init as root or install them manually." >&2
        exit 1
    fi
fi

command -v restic >/dev/null 2>&1 || {
    echo "Restic is still unavailable after dependency setup." >&2
    exit 1
}
command -v cron >/dev/null 2>&1 || command -v crond >/dev/null 2>&1 || {
    echo "Cron is still unavailable after dependency setup." >&2
    exit 1
}

echo "==> Restic and cron are installed."
