#!/usr/bin/env bash
set -euo pipefail
umask 077

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
CRON_FILE=/etc/cron.d/hermes

[[ $EUID -eq 0 ]] || { echo "Run backup cron installation as root." >&2; exit 1; }
make_path=$(command -v make) || { echo "Make is required to schedule backups." >&2; exit 1; }

cron_is_running() {
    pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1
}

cron_tmp=$(mktemp /etc/cron.d/hermes.XXXXXX)
printf -v project_quoted '%q' "$PROJECT_ROOT"
printf -v make_quoted '%q' "$make_path"
cat > "$cron_tmp" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/10 * * * * root cd $project_quoted && $make_quoted backup-restic >> /root/backup.log 2>&1
EOF
chown root:root "$cron_tmp"
chmod 0644 "$cron_tmp"
mv -f "$cron_tmp" "$CRON_FILE"

cron_enabled=0
if command -v systemctl >/dev/null 2>&1; then
    if systemctl cat cron.service >/dev/null 2>&1; then
        systemctl enable --now cron.service && cron_enabled=1
    elif systemctl cat crond.service >/dev/null 2>&1; then
        systemctl enable --now crond.service && cron_enabled=1
    fi
fi

if [[ $cron_enabled -eq 0 ]]; then
    if cron_is_running; then
        echo "Cron entry installed; cron daemon is already running outside systemd."
    else
        cron_start_status=0
        if command -v cron >/dev/null 2>&1; then
            cron || cron_start_status=$?
        elif command -v crond >/dev/null 2>&1; then
            crond || cron_start_status=$?
        else
            echo "Cron entry installed, but no cron daemon executable was found." >&2
            exit 1
        fi

        for _ in {1..10}; do
            if cron_is_running; then
                cron_enabled=1
                break
            fi
            sleep 0.1
        done
        if [[ $cron_enabled -eq 0 ]]; then
            echo "Cron entry installed, but the cron daemon failed to start (exit status $cron_start_status)." >&2
            exit 1
        fi
        echo "Cron entry installed; started the daemon directly because no manageable system service was available."
    fi
fi

echo "Ten-minute Hermes Restic backup schedule installed."
