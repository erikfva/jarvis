#!/usr/bin/env bash
# =============================================================================
# update.sh — safe upgrade path for a Hermes Agent deployment
# =============================================================================
# Sequence (in this order on purpose):
#
#   1. pull the newest official base image for the pinned tag
#   2. stop the gateway           (never leave it running while we touch data)
#   3. back up the data directory (sessions, memories, skills, config)
#   4. rebuild  (FROM the freshly pulled base)
#   5. start    (the boot hook re-renders config only if it is missing)
#   6. report health
#
# The data directory is backed up BEFORE the new image starts, because the
# first boot of a new release may run config-schema migrations. Hermes keeps its
# own timestamped backups for those, but a full snapshot is cheap insurance.
#
# Usage:
#   ./update.sh                # update to the HERMES_VERSION pinned in .env
#   ./update.sh --to v1.1.3    # bump HERMES_VERSION in .env, then update
#   ./update.sh --no-backup    # skip step 3
#   ./update.sh --dry-run      # show what would happen
# =============================================================================

set -euo pipefail

cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"

# --- Args -------------------------------------------------------------------
NEW_VERSION=""
DO_BACKUP=1
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --to)
            NEW_VERSION="${2:-}"
            [ -n "$NEW_VERSION" ] || { echo "!! --to needs a version, e.g. --to v1.0.3" >&2; exit 2; }
            shift 2
            ;;
        --no-backup) DO_BACKUP=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h | --help)
            sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "!! unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

log() { printf '\n\033[36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m!!\033[0m %s\n' "$*" >&2; }
die() {
    printf '\033[31m!!\033[0m %s\n' "$*" >&2
    exit 1
}
run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '   [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

# --- Config -----------------------------------------------------------------
[ -f .env ] || die ".env not found. Run 'make init' first."
set -a
# shellcheck disable=SC1091  # .env is user-supplied
. ./.env
set +a

COMPOSE="${COMPOSE:-docker compose}"
HERMES_IMAGE="${HERMES_IMAGE:-hermes-agent}"
# The upstream pin is single-sourced from .env.example (the same line the
# Makefile and CI read); the literal below is only the fallback when both
# .env and .env.example are missing.
HERMES_VERSION="${HERMES_VERSION:-$(sed -n 's/^HERMES_VERSION=//p' .env.example 2>/dev/null | head -n 1)}"
HERMES_VERSION="${HERMES_VERSION:-v1.1.3}"
HERMES_DATA_DIR="${HERMES_DATA_DIR:-./data}"
BACKUP_DIR="${BACKUP_DIR:-./backups}"

# --- Optional version bump --------------------------------------------------
OLD_VERSION="${HERMES_VERSION}"

if [ -n "$NEW_VERSION" ]; then
    [ "$NEW_VERSION" != "$HERMES_VERSION" ] || {
        log "already on ${NEW_VERSION}"
        NEW_VERSION=""
    }
fi

if [ -n "$NEW_VERSION" ]; then
    log "bumping HERMES_VERSION ${HERMES_VERSION} -> ${NEW_VERSION}"
    if [ "$DRY_RUN" -eq 0 ]; then
        cp .env ".env.bak.$(date -u +%Y%m%dT%H%M%SZ)"
        if sed --version >/dev/null 2>&1; then
            sed -i "s|^HERMES_VERSION=.*|HERMES_VERSION=${NEW_VERSION}|" .env
        else
            sed -i '' "s|^HERMES_VERSION=.*|HERMES_VERSION=${NEW_VERSION}|" .env
        fi
        HERMES_VERSION="$NEW_VERSION"
        log "HERMES_VERSION is now ${HERMES_VERSION}"
    else
        HERMES_VERSION="$NEW_VERSION"
    fi
fi

command -v docker >/dev/null 2>&1 || die "docker not found."
docker compose version >/dev/null 2>&1 || die "'docker compose' (v2) not found."

BASE_IMAGE="nousresearch/hermes-agent:${HERMES_VERSION}"

# --- Recovery ---------------------------------------------------------------
# The upgrade stops the gateway in step 2 and does not start it again until step
# 5. If anything in between fails, leaving the agent down is the worst possible
# outcome for a production host, so an EXIT trap brings it back up on any
# failure path. It is cleared right before the normal start.
STACK_STOPPED=0
GATEWAY_RESTARTED=0

restart_after_failure() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$STACK_STOPPED" -eq 1 ] && [ "$GATEWAY_RESTARTED" -eq 0 ]; then
        printf '\n\033[33m!!\033[0m the upgrade failed (exit %s) after stopping the gateway.\n' "$rc" >&2
        printf '\033[33m!!\033[0m attempting to bring the previous deployment back up...\n' >&2
        # --no-build is essential: the service declares a build context, and a
        # plain `up -d` here would retry the very build that just failed (and on
        # a full disk, fail again). The previous image is still present.
        if $COMPOSE up -d --no-build >/dev/null 2>&1; then
            printf '\033[33m!!\033[0m the previous version is running again on %s.\n' "$OLD_VERSION" >&2
            printf '\033[33m!!\033[0m note: .env now pins %s — set it back to %s to retry cleanly.\n' \
                "$HERMES_VERSION" "$OLD_VERSION" >&2
        else
            printf '\033[31m!!\033[0m could not restart it automatically.\n' >&2
            printf '\033[31m!!\033[0m recover with:  %s up -d\n' "$COMPOSE" >&2
        fi
    fi
}
trap restart_after_failure EXIT

# --- 1. Pull the base image -------------------------------------------------
log "1/6 pulling ${BASE_IMAGE}"
run docker pull "${BASE_IMAGE}"

# --- 2. Stop the gateway ----------------------------------------------------
log "2/6 stopping the gateway"
if [ "$DRY_RUN" -eq 0 ]; then
    STACK_STOPPED=1
fi
run $COMPOSE stop || warn "nothing was running"

# --- 3. Back up the data directory -----------------------------------------
if [ "$DO_BACKUP" -eq 1 ]; then
    if [ -d "$HERMES_DATA_DIR" ]; then
        log "3/6 backing up ${HERMES_DATA_DIR}"
        mkdir -p "$BACKUP_DIR"
        STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
        BACKUP_FILE="${BACKUP_DIR}/hermes-data-${STAMP}.tar.gz"
        BACKUP_NAME="$(basename "$BACKUP_FILE")"
        if [ "$DRY_RUN" -eq 0 ]; then
            # A plain tar first: the data directory may be root-readable only,
            # so fall back to a container that reads it as root.
            backup_ok=0
            if tar -czf "$BACKUP_FILE" -C "$HERMES_DATA_DIR" . 2>/dev/null &&
                [ -s "$BACKUP_FILE" ]; then
                backup_ok=1
            elif docker run --rm \
                -v "$(cd "$HERMES_DATA_DIR" && pwd)":/src:ro \
                -v "$(cd "$BACKUP_DIR" && pwd)":/dst \
                alpine:3 \
                tar -czf "/dst/${BACKUP_NAME}" -C /src . 2>/dev/null &&
                [ -s "$BACKUP_FILE" ]; then
                backup_ok=1
            fi

            if [ "$backup_ok" -eq 1 ]; then
                # Never let a cosmetic size lookup abort the upgrade.
                SIZE="$(du -h "$BACKUP_FILE" 2>/dev/null | cut -f1 || true)"
                log "backup written: ${BACKUP_FILE} (${SIZE:-size unknown})"
            else
                rm -f "$BACKUP_FILE" 2>/dev/null || true
                warn "backup FAILED — no snapshot was taken."
                warn "re-run with --no-backup to proceed without one."
                die "aborting before the rebuild; the gateway is stopped, restart it with: $COMPOSE start"
            fi

            # Keep the 5 most recent snapshots.
            ls -1t "${BACKUP_DIR}"/hermes-data-*.tar.gz 2>/dev/null |
                tail -n +6 | while read -r old; do
                rm -f "$old"
                log "pruned old backup: $(basename "$old")"
            done
        fi
    else
        warn "3/6 ${HERMES_DATA_DIR} does not exist yet; nothing to back up"
    fi
else
    log "3/6 backup skipped (--no-backup)"
fi

# --- 4. Rebuild -------------------------------------------------------------
log "4/6 rebuilding from ${BASE_IMAGE}"
run docker build \
    --pull \
    --build-arg "HERMES_VERSION=${HERMES_VERSION}" \
    -t "${HERMES_IMAGE}:${HERMES_VERSION}" \
    -t "${HERMES_IMAGE}:local" \
    .

# --- 5. Start ---------------------------------------------------------------
log "5/6 starting"
run $COMPOSE up -d
GATEWAY_RESTARTED=1

# --- 6. Health --------------------------------------------------------------
log "6/6 waiting for the health endpoint"
if [ "$DRY_RUN" -eq 1 ]; then
    echo "   [dry-run] health check skipped"
    exit 0
fi

PORT="${API_SERVER_PORT:-8642}"
CONTAINER="${COMPOSE_PROJECT_NAME:-hermes}"

# Probe via `docker exec` so the check works whatever interface the port is
# bound to on the host. curl is not installed in the image, python3 is.
health_probe() {
    $COMPOSE exec -T hermes sh -c "
P=/opt/hermes/.venv/bin/python; [ -x \"\$P\" ] || P=python3
exec \"\$P\" - \"\$API_SERVER_PORT\" <<'PY'
import sys, urllib.request
port = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else '8642'
try:
    with urllib.request.urlopen('http://127.0.0.1:' + port + '/health', timeout=3) as r:
        sys.exit(0 if r.status == 200 else 1)
except Exception:
    sys.exit(1)
PY
" >/dev/null 2>&1
}

# The gateway can take a while on a cold start: config-schema migrations, the
# bundled-skill sync and first-use SDK installs all happen before the API server
# binds. Wait at least as long as the compose healthcheck's start_period, or the
# upgrade reports a false failure on exactly the boot it should expect to be slow.
WAIT_SECONDS="${UPDATE_HEALTH_TIMEOUT:-150}"
DEADLINE=$((SECONDS + WAIT_SECONDS))
attempt=0
ok=0
while [ "$SECONDS" -lt "$DEADLINE" ]; do
    attempt=$((attempt + 1))
    if health_probe; then
        ok=1
        break
    fi
    # Surface progress every 15s instead of hanging silently.
    if [ $((attempt % 5)) -eq 0 ]; then
        printf '   still starting (%ss elapsed)...\n' "$((WAIT_SECONDS - (DEADLINE - SECONDS)))"
    fi
    sleep 3
done

if [ "$ok" -eq 1 ]; then
    log "healthy — ${CONTAINER} is up on ${HERMES_VERSION}"
else
    warn "the gateway did not answer /health within ${WAIT_SECONDS}s."
    warn "check:      $COMPOSE logs --tail=80 hermes"
    warn "roll back:  ./update.sh --to ${OLD_VERSION}"
    warn "wait longer: UPDATE_HEALTH_TIMEOUT=300 ./update.sh"
    exit 1
fi

log "done. Data directory: ${HERMES_DATA_DIR}"
echo "   Logs:   $COMPOSE logs -f"
echo "   Health: curl http://127.0.0.1:${PORT}/health"
