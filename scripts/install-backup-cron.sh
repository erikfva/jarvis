#!/usr/bin/env bash
set -euo pipefail
umask 077

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
CRON_FILE=/etc/cron.d/hermes

[[ $EUID -eq 0 ]] || { echo "Run backup cron installation as root." >&2; exit 1; }
make_path=$(command -v make) || { echo "Make is required to schedule backups." >&2; exit 1; }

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

echo "Ten-minute Hermes Restic backup schedule installed."
