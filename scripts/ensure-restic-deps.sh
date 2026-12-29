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

restic_version=$(restic version | awk 'NR == 1 { print $2 }')
if [[ $restic_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    restic_major=${BASH_REMATCH[1]}
    restic_minor=${BASH_REMATCH[2]}
else
    echo "Could not determine the installed Restic version: $restic_version" >&2
    exit 1
fi

if (( restic_major == 0 && restic_minor < 14 )); then
    echo "==> Restic $restic_version is too old; updating to the current official release."
    if [[ $EUID -eq 0 ]]; then
        restic self-update --output /usr/local/bin/restic
    elif command -v sudo >/dev/null 2>&1; then
        sudo restic self-update --output /usr/local/bin/restic
    else
        echo "Restic $restic_version is too old; rerun make init as root or update Restic manually." >&2
        exit 1
    fi

    updated_version=$(/usr/local/bin/restic version | awk 'NR == 1 { print $2 }')
    if [[ $updated_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        updated_major=${BASH_REMATCH[1]}
        updated_minor=${BASH_REMATCH[2]}
    else
        echo "Could not determine the updated Restic version: $updated_version" >&2
        exit 1
    fi
    if (( updated_major == 0 && updated_minor < 14 )); then
        echo "Restic update produced version $updated_version; version 0.14.0 or newer is required." >&2
        exit 1
    fi
    restic_version=$updated_version
fi

echo "==> Restic $restic_version and cron are installed."
