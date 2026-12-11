#!/usr/bin/env bash
# =============================================================================
# load-image.sh — deploy a `docker save` tarball on a host without a registry
# =============================================================================
# The registry-free path, for a VPS that cannot or should not pull from a
# private registry:
#
#   on your machine:   make save                        # -> dist/hermes-agent-<ver>.tar.gz
#                      scp dist/hermes-agent-*.tar.gz user@vps:/tmp/
#   on the VPS:        ./scripts/load-image.sh /tmp/hermes-agent-v1.0.2.tar.gz
#
# Accepts a plain .tar or a .tar.gz/.tgz and retags the image to the local tag
# docker-compose.yml expects, so `docker compose up -d` works straight after.
# =============================================================================

set -euo pipefail

cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")/.."

log() { printf '\n\033[36m==>\033[0m %s\n' "$*"; }
die() {
    printf '\033[31m!!\033[0m %s\n' "$*" >&2
    exit 1
}

ARCHIVE="${1:-}"
[ -n "$ARCHIVE" ] || {
    echo "usage: $0 <image.tar|image.tar.gz>" >&2
    echo "       create one with: make save" >&2
    exit 2
}
[ -f "$ARCHIVE" ] || die "file not found: ${ARCHIVE}"

command -v docker >/dev/null 2>&1 || die "docker not found."

# Target tag from .env, so the loaded image matches what Compose runs.
HERMES_IMAGE="hermes-agent"
HERMES_VERSION=""
if [ -f .env ]; then
    # shellcheck disable=SC1091
    HERMES_IMAGE="$(grep -E '^HERMES_IMAGE=' .env | head -1 | cut -d= -f2- | tr -d '"'"'"' ' || true)"
    HERMES_VERSION="$(grep -E '^HERMES_VERSION=' .env | head -1 | cut -d= -f2- | tr -d '"'"'"' ' || true)"
    HERMES_IMAGE="${HERMES_IMAGE:-hermes-agent}"
fi

# Fall back to the version in the filename: hermes-agent-v1.0.2.tar.gz
if [ -z "$HERMES_VERSION" ]; then
    HERMES_VERSION="$(basename "$ARCHIVE" | sed -nE 's/.*-(v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
fi
[ -n "$HERMES_VERSION" ] || die "cannot determine the version; set HERMES_VERSION in .env."

log "loading ${ARCHIVE}"

# Capture the load output: it names the exact image reference that was restored
# ("Loaded image: repo:tag"). Anything else — such as picking the first
# hermes-agent tag already on the host — risks retagging the wrong image and
# clobbering the one just loaded.
LOAD_OUT=""
if ! LOAD_OUT="$(
    case "$ARCHIVE" in
        *.gz | *.tgz) gunzip -c "$ARCHIVE" | docker load 2>&1 ;;
        *) docker load -i "$ARCHIVE" 2>&1 ;;
    esac
)"; then
    printf '%s\n' "$LOAD_OUT" >&2
    die "docker load failed."
fi
printf '%s\n' "$LOAD_OUT"

# "Loaded image: hermes-agent:v1.0.2" or "Loaded image ID: sha256:..."
SRC_IMAGE="$(printf '%s\n' "$LOAD_OUT" |
    sed -nE 's/^Loaded image: (.+)$/\1/p' | tail -1)"

if [ -z "$SRC_IMAGE" ]; then
    # Older daemons print "Loaded image ID:"; resolve the ID to a tag.
    SRC_ID="$(printf '%s\n' "$LOAD_OUT" |
        sed -nE 's/^Loaded image ID: (.+)$/\1/p' | tail -1)"
    if [ -n "$SRC_ID" ]; then
        SRC_IMAGE="$(docker images --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}' |
            awk -v id="$SRC_ID" '$2 == id && $1 != "<none>:<none>" { print $1; exit }')"
    fi
fi

if [ -z "$SRC_IMAGE" ]; then
    warn_msg="could not determine which image was loaded."
    echo "!! ${warn_msg}" >&2
    echo "   Check what is present, then tag it by hand:" >&2
    echo "     docker images | grep hermes" >&2
    echo "     docker tag <repo:tag> ${HERMES_IMAGE}:${HERMES_VERSION}" >&2
    exit 1
fi

log "loaded image: ${SRC_IMAGE}"

# Apply the exact tags Compose expects, so `docker compose up -d` works as-is.
if [ "$SRC_IMAGE" != "${HERMES_IMAGE}:${HERMES_VERSION}" ]; then
    log "tagging ${SRC_IMAGE} -> ${HERMES_IMAGE}:${HERMES_VERSION}"
    docker tag "$SRC_IMAGE" "${HERMES_IMAGE}:${HERMES_VERSION}"
fi
if [ "$SRC_IMAGE" != "${HERMES_IMAGE}:local" ]; then
    docker tag "$SRC_IMAGE" "${HERMES_IMAGE}:local"
fi

log "loaded ${HERMES_IMAGE}:${HERMES_VERSION} (and :local)"
echo
echo "Start the stack with:  docker compose up -d"
docker images --format 'table {{.Repository}}\t{{.Tag}}\t{{.Size}}' |
    grep -E 'REPOSITORY|hermes' || true
