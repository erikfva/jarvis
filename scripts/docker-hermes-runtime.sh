#!/usr/bin/env bash
# Shared direct-Docker runtime helpers for HERMES_RUNTIME=prod.

docker_hermes_runtime_init() {
    DOCKER_HERMES_PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
    DOCKER_HERMES_ENV_FILE="$DOCKER_HERMES_PROJECT_ROOT/.env"
    DOCKER_HERMES_NAME="${COMPOSE_PROJECT_NAME:-hermes}"
    DOCKER_HERMES_IMAGE="${HERMES_IMAGE_REF:-}"
    DOCKER_HERMES_DATA_DIR="${HERMES_DATA_DIR:-./data}"
    case "$DOCKER_HERMES_DATA_DIR" in
        /*) DOCKER_HERMES_HOST_DATA_DIR=$DOCKER_HERMES_DATA_DIR ;;
        *) DOCKER_HERMES_HOST_DATA_DIR="$DOCKER_HERMES_PROJECT_ROOT/$DOCKER_HERMES_DATA_DIR" ;;
    esac

    [[ -f "$DOCKER_HERMES_ENV_FILE" ]] || {
        echo "Missing project .env: $DOCKER_HERMES_ENV_FILE" >&2
        return 1
    }
    [[ -n "$DOCKER_HERMES_IMAGE" ]] || {
        echo "HERMES_IMAGE_REF must name a published image when HERMES_RUNTIME=prod." >&2
        return 1
    }
    mkdir -p "$DOCKER_HERMES_HOST_DATA_DIR"

    DOCKER_HERMES_RUN_ARGS=(
        --env-file "$DOCKER_HERMES_ENV_FILE"
        --volume "$DOCKER_HERMES_HOST_DATA_DIR:/opt/data"
        --add-host host.docker.internal:host-gateway
        --env "HERMES_HOME=/opt/data"
        --env "HERMES_UID=${HERMES_UID:-10000}"
        --env "HERMES_GID=${HERMES_GID:-10000}"
        --env "HERMES_KEY_SOURCE=${HERMES_KEY_SOURCE:-OPENAI_API_KEY}"
        --env "HERMES_PROVIDER_KEY_ENV=${HERMES_PROVIDER_KEY_ENV:-}"
        --env "HERMES_INJECT_PROVIDER_KEY_FORCE=${HERMES_INJECT_PROVIDER_KEY_FORCE:-}"
        --env "HERMES_FORCE_RENDER_CONFIG=${HERMES_FORCE_RENDER_CONFIG:-}"
        --env "HERMES_PROVIDER=${HERMES_PROVIDER:-custom}"
        --env "HERMES_MODEL_CONTEXT_LENGTH=${HERMES_MODEL_CONTEXT_LENGTH:-131072}"
        --env "API_SERVER_ENABLED=${API_SERVER_ENABLED:-true}"
        --env "API_SERVER_HOST=${API_SERVER_HOST:-0.0.0.0}"
        --env "API_SERVER_PORT=${API_SERVER_PORT:-8642}"
        --env "API_SERVER_MODEL_NAME=${API_SERVER_MODEL_NAME:-hermes-agent}"
        --env "WEBAPP_ENABLED=${WEBAPP_ENABLED:-true}"
        --env "WEBAPP_PORT=${WEBAPP_PORT:-9120}"
        --env "WEBAPP_PUBLIC_URL=${WEBAPP_PUBLIC_URL:-http://localhost:9120}"
        --env "HERMES_TIMEZONE=${HERMES_TIMEZONE:-UTC}"
        --env "HERMES_DB_JOURNAL_MODE=${HERMES_DB_JOURNAL_MODE:-wal}"
    )
}

docker_hermes_pull() {
    docker_hermes_runtime_init || return
    docker pull "$DOCKER_HERMES_IMAGE"
}

docker_hermes_stop() {
    docker_hermes_runtime_init || return
    if docker inspect "$DOCKER_HERMES_NAME" >/dev/null 2>&1; then
        local state
        state=$(docker inspect --format '{{.State.Status}}' "$DOCKER_HERMES_NAME") || return
        if [[ $state == running || $state == restarting || $state == paused ]]; then
            docker stop --time 30 "$DOCKER_HERMES_NAME" >/dev/null || return
        fi
        docker rm "$DOCKER_HERMES_NAME" >/dev/null
    fi
}

docker_hermes_start() {
    docker_hermes_runtime_init || return
    docker pull "$DOCKER_HERMES_IMAGE" || return
    docker_hermes_stop || return

    local api_port web_port bind_addr
    api_port=${API_SERVER_PORT:-8642}
    web_port=${WEBAPP_PORT:-9120}
    bind_addr=${HERMES_BIND_ADDR:-127.0.0.1}

    docker run -d \
        --name "$DOCKER_HERMES_NAME" \
        --restart unless-stopped \
        --stop-timeout 30 \
        "${DOCKER_HERMES_RUN_ARGS[@]}" \
        --publish "$bind_addr:$api_port:$api_port" \
        --publish "$bind_addr:$web_port:$web_port" \
        --shm-size "${HERMES_SHM_SIZE:-1gb}" \
        --memory "${HERMES_MEM_LIMIT:-4g}" \
        --cpus "${HERMES_CPU_LIMIT:-2.0}" \
        --ulimit nofile=65536:65536 \
        --log-driver json-file \
        --log-opt max-size=10m \
        --log-opt max-file=3 \
        --health-cmd 'P=/opt/hermes/.venv/bin/python; [ -x "$P" ] || P=python3; "$P" -c "import os,sys,urllib.request; p=os.environ.get(\"API_SERVER_PORT\",\"8642\"); sys.exit(0 if urllib.request.urlopen(\"http://127.0.0.1:\"+p+\"/health\",timeout=5).status==200 else 1)"' \
        --health-interval 30s \
        --health-timeout 10s \
        --health-retries 5 \
        --health-start-period 120s \
        "$DOCKER_HERMES_IMAGE" gateway run || return

    local healthy=0 state
    for _ in $(seq 1 120); do
        state=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$DOCKER_HERMES_NAME" 2>/dev/null || true)
        if [[ $state == healthy ]]; then
            healthy=1
            break
        fi
        if [[ $state == unhealthy || $state == exited || $state == dead ]]; then
            break
        fi
        sleep 2
    done
    if [[ $healthy -ne 1 ]]; then
        echo "Hermes container did not become healthy. Recent logs:" >&2
        docker logs --tail 100 "$DOCKER_HERMES_NAME" >&2 || true
        return 1
    fi
}

docker_hermes_exec() {
    docker_hermes_runtime_init || return
    docker exec "$DOCKER_HERMES_NAME" "$@"
}

docker_hermes_cli_run() {
    docker_hermes_runtime_init || return
    local oneoff_name=$1 extra_mount=$2
    shift 2
    local -a mount_args=()
    [[ -z "$extra_mount" ]] || mount_args+=(--volume "$extra_mount")
    docker run --rm \
        --name "$oneoff_name" \
        --env-file "$DOCKER_HERMES_ENV_FILE" \
        --volume "$DOCKER_HERMES_HOST_DATA_DIR:/opt/data" \
        --add-host host.docker.internal:host-gateway \
        --env HERMES_HOME=/opt/data \
        --env "HERMES_UID=${HERMES_UID:-10000}" \
        --env "HERMES_GID=${HERMES_GID:-10000}" \
        "${mount_args[@]}" \
        --entrypoint hermes \
        "$DOCKER_HERMES_IMAGE" "$@"
}

docker_hermes_cli_interactive() {
    docker_hermes_runtime_init || return
    docker run --rm -it \
        --env-file "$DOCKER_HERMES_ENV_FILE" \
        --volume "$DOCKER_HERMES_HOST_DATA_DIR:/opt/data" \
        --add-host host.docker.internal:host-gateway \
        --env HERMES_HOME=/opt/data \
        --env "HERMES_UID=${HERMES_UID:-10000}" \
        --env "HERMES_GID=${HERMES_GID:-10000}" \
        --entrypoint hermes \
        "$DOCKER_HERMES_IMAGE" "$@"
}
