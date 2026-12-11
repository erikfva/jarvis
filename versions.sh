#!/usr/bin/env bash
# =============================================================================
# versions.sh — list available Hermes Agent release tags on Docker Hub
# =============================================================================
# Shows full semver release tags only (the ones you should pin HERMES_VERSION
# to), newest first, and marks the version currently pinned in .env.
#
#   ./versions.sh            # releases only
#   ./versions.sh --all      # include moving tags and dev/prerelease builds
#   ./versions.sh --json     # machine-readable
#
# Excludes PR previews, canary/rc builds and the per-arch (-amd64/-arm64) and
# desktop (-desktop) variants, none of which are deployment targets.
# =============================================================================

set -euo pipefail

cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"

REPO="nousresearch/hermes-agent"
SHOW_ALL=0
AS_JSON=0

while [ $# -gt 0 ]; do
    case "$1" in
        --all) SHOW_ALL=1; shift ;;
        --json) AS_JSON=1; shift ;;
        -h | --help)
            sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "!! unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

# Version currently pinned by the deployment, for the "current" marker.
CURRENT=""
if [ -f .env ]; then
    CURRENT="$(grep -E '^HERMES_VERSION=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"'"'"' ' || true)"
fi

PAGE_SIZE=100
MAX_PAGES="${VERSIONS_MAX_PAGES:-6}" # 600 tags is far more than any release history

fetch_tags() {
    local page=1
    while [ "$page" -le "$MAX_PAGES" ]; do
        local url="https://hub.docker.com/v2/repositories/${REPO}/tags/?page_size=${PAGE_SIZE}&page=${page}&ordering=last_updated"
        local body
        body="$(curl -fsSL --max-time 25 "$url" 2>/dev/null)" || return 1
        printf '%s' "$body"
        # Stop when the API reports no next page.
        case "$body" in
            *'"next":null'*) return 0 ;;
        esac
        page=$((page + 1))
    done
}

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

echo "Querying Docker Hub for ${REPO} ..." >&2
if ! fetch_tags >"$TMP"; then
    echo "!! could not reach Docker Hub." >&2
    echo "   Check connectivity, or browse manually:" >&2
    echo "   https://hub.docker.com/r/${REPO}/tags" >&2
    echo "   The GitHub releases page is equally authoritative:" >&2
    echo "   https://github.com/NousResearch/hermes-agent/releases" >&2
    exit 1
fi

# The API returns one JSON document per page; the concatenation of several is
# not valid JSON, so parse page by page.
python3 -I - "$TMP" "$SHOW_ALL" "$AS_JSON" "$CURRENT" <<'PY'
import json, re, sys

path, show_all, as_json, current = sys.argv[1], sys.argv[2] == "1", sys.argv[3] == "1", sys.argv[4]

raw = open(path, "r", encoding="utf-8", errors="replace").read()

# Split concatenated pages: each page starts a new {"count": ... object.
chunks = re.split(r'(?=\{"count":)', raw)
tags = {}
for chunk in chunks:
    chunk = chunk.strip()
    if not chunk:
        continue
    try:
        data = json.loads(chunk)
    except json.JSONDecodeError:
        continue
    for t in data.get("results") or []:
        name = t.get("name")
        if not name:
            continue
        images = t.get("images") or []
        archs = sorted({(i.get("architecture") or "") for i in images if i.get("architecture")})
        tags[name] = {
            "name": name,
            "updated": (t.get("last_updated") or "")[:10],
            "architectures": archs,
        }

SEMVER = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")

def sort_key(v):
    m = SEMVER.match(v)
    return tuple(int(x) for x in m.groups()) if m else (0, 0, 0)

releases = {n: t for n, t in tags.items() if SEMVER.match(n)}
other = {n: t for n, t in tags.items() if n not in releases}

ordered = sorted(releases.items(), key=lambda kv: sort_key(kv[0]), reverse=True)

if as_json:
    print(json.dumps({
        "repo": "nousresearch/hermes-agent",
        "current": current,
        "releases": [t for _, t in ordered],
        "other_tags": sorted(other.values(), key=lambda t: t["name"]),
    }, indent=2))
    sys.exit(0)

if not ordered:
    print("No release tags found. Use --all to see every tag.")
    sys.exit(1)

print()
print(f"Release tags for nousresearch/hermes-agent  ({len(ordered)} found)")
print("-" * 68)
print(f"{'TAG':<14} {'UPDATED':<12} {'PLATFORMS':<18} NOTES")
print("-" * 68)

for name, t in ordered:
    archs = ", ".join(a for a in t["architectures"] if a in ("amd64", "arm64")) or "?"
    note = ""
    if current and name == current:
        note = "<-- pinned in .env"
    elif not current and name in ("v1.0.2", "v1.0.1"):
        note = "current stable line"
    print(f"{name:<14} {t['updated']:<12} {archs:<18} {note}")

if show_all and other:
    print()
    print(f"Other tags ({len(other)}) — moving, dev or prerelease build tags")
    print("-" * 68)
    for name in sorted(other, reverse=True):
        t = other[name]
        print(f"{name:<46} {t['updated']:<12}")

print()
if current:
    print(f"Pinned in .env: {current}")
else:
    print("HERMES_VERSION is not set in .env")
print("Upgrade:  ./update.sh --to <tag>      (or edit HERMES_VERSION in .env, then ./update.sh)")
PY
