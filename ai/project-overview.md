# Hermes Agent — Docker Deployment — Project Overview

> Onboarding document for AI agents and human contributors.
> Last updated: 2026-12-11

This project deploys **[Hermes Agent](https://hermesagent.com)** by Nous Research
on a VPS using Docker. It is a **deployment wrapper**, not a fork: the runtime is
the official image `nousresearch/hermes-agent`, and everything here exists to
version-pin it, render its configuration from environment variables, and give it
a safe upgrade path.

---

## What This Project Is

Three things, and nothing else:

1. **A pinned base image.** `Dockerfile` builds `FROM nousresearch/hermes-agent:${HERMES_VERSION}`.
   Upgrading is changing one variable in `.env` and rebuilding.
2. **A configuration template.** On first boot, a small s6 hook renders
   `config/config.yaml.template` into the data directory, substituting
   environment variables for `@@PLACEHOLDER@@` tokens.
3. **Operational scripts.** A Makefile, `update.sh`, `versions.sh` and
   `load-image.sh` covering build, deploy, upgrade, rollback and registry-free
   transfer.

**Do not expect application source code.** There is no `src/`, no service
implementation, and no Hermes logic here. If you need to change how Hermes
*behaves*, you are in the wrong repository — that is upstream.

---

## Architecture at a Glance

```
                    docker compose up -d
                            │
                            ▼
        ┌───────────────────────────────────────────┐
        │  container: hermes  (restart: unless-stopped)
        │  image: nousresearch/hermes-agent:${VER}  │
        │                                           │
        │  PID 1 = s6-overlay /init  (runs as root) │
        │     │                                     │
        │     ├── /etc/cont-init.d/00-render-config │ ← this project
        │     ├── /etc/cont-init.d/01-hermes-setup  │ ← official
        │     ├── /etc/cont-init.d/02-reconcile-…   │ ← official
        │     │                                     │
        │     └── drops to user `hermes` (UID 10000)│
        │           ├── gateway      → :8642  API + /health
        │           └── webapp       → :9120  browser UI
        └───────────────┬───────────────────────────┘
                        │ bind mount
                        ▼
              ./data  ──→  /opt/data     ◄── the ONLY state directory
              config.yaml · .env · sessions/ · memories/
              skills/ · cron/ · logs/ · profiles/ · SOUL.md
```

### Ports

| Port | Service | Default bind | Auth |
|---|---|---|---|
| 8642 | OpenAI-compatible API server + `/health` | `127.0.0.1` | `API_SERVER_KEY` (bearer) |
| 9120 | Webapp (browser UI) | `127.0.0.1` | `HERMES_DASHBOARD_BASIC_AUTH_*` |
| 9119 | Legacy dashboard — **not used** (deprecated upstream) | — | — |

Both published ports bind to loopback. Reach them with an SSH tunnel:

```bash
ssh -N -L 9120:127.0.0.1:9120 -L 8642:127.0.0.1:8642 user@your-vps
```

---

## Repository Layout

```
jarvis/                              ← project root
├── Dockerfile                       # FROM official image, +hook, +template
├── docker-compose.yml               # service, healthcheck, limits, ports
├── .env.example                     # every setting, documented — copy to .env
├── Makefile                         # 22 targets; `make help` lists them
├── README.md                        # end-user quickstart and reference
├── update.sh                        # upgrade flow with rollback safety
├── versions.sh                      # lists release tags from Docker Hub
├── config/
│   └── config.yaml.template         # rendered → /opt/data/config.yaml
├── scripts/
│   ├── 00-render-config             # the s6 boot hook
│   └── load-image.sh                # deploy a `docker save` tarball
└── ai/
    └── project-overview.md          # ← this file
```

Runtime directories are created by `make init` and are **not** committed:
`data/` (state), `backups/` (snapshots), `dist/` (image tarballs).

> `hermes-docker-deploy.zip` is a build artifact of the same tree. If you change
> a file, regenerate it or ignore it — do not edit it directly.

---

## Requirements

`make` must be installed — it is the entry point for every command in this
project, and it is **not** included with Docker. Install it with your package
manager (`apt-get install make`, `dnf install make`, `brew install make`).

---

## Quick Start

```bash
make init          # creates .env, ./data, ./backups; generates the secrets
$EDITOR .env       # set OPENAI_BASE_URL, OPENAI_API_KEY, HERMES_MODEL
make check         # validates .env and docker-compose.yml
make up            # builds and starts
make logs          # follow the boot
```

`make init` prints the generated Webapp password **once** — save it. Verify:

```bash
curl http://127.0.0.1:8642/health          # {"status":"ok",...}
curl -H "Authorization: Bearer $API_SERVER_KEY" \
     http://127.0.0.1:8642/v1/models
```

### The three variables you must edit

```ini
OPENAI_BASE_URL=http://host.docker.internal:4000/v1   # any OpenAI-compatible endpoint
OPENAI_API_KEY=sk-...                                 # key for that endpoint
HERMES_MODEL=claude-opus                              # model name as the endpoint expects it
```

---

## How Configuration Is Applied

This is the part most likely to confuse a newcomer, so read it carefully.

`.env` (host) → container environment → `00-render-config` → `data/config.yaml`

The hook runs **before** the official `01-hermes-setup`. That ordering is
deliberate and load-bearing: the official stage later performs UID remap,
ownership fixes, seeding and schema migrations.

### The render rules

| Situation | Behaviour |
|---|---|
| `config.yaml` does not exist | Rendered from the template |
| `config.yaml` exists | **Left completely untouched** — your edits persist |
| `HERMES_FORCE_RENDER_CONFIG=1` | Re-rendered, timestamped backup taken first |

A placeholder whose variable is empty has its **whole line dropped**, so optional
keys such as `public_url` vanish cleanly instead of becoming `""`.

**Consequence to internalise:** editing `.env` after the first boot does *not*
change `config.yaml`. That is intentional — a user-supplied `config.yaml` is
respected as the source of truth. To regenerate:

```bash
# .env
HERMES_FORCE_RENDER_CONFIG=1
```
```bash
make render        # then set it back to empty
```

### The API key is never written to disk

The template writes the variable's **name**, not its value:

```yaml
model:
  default: "claude-opus"
  provider: custom
  base_url: "http://host.docker.internal:4000/v1"
  key_env: OPENAI_API_KEY      # secret stays in the environment
```

This is a hard invariant. If you change the template, do not inline a key.

### Why `base_url` is literal, not `OPENAI_BASE_URL`

Upstream honours `OPENAI_BASE_URL` **only** for the `openai-api` provider. For
every other provider the endpoint must come from `model.base_url`, so the
project writes it explicitly and defaults `HERMES_PROVIDER=custom`. Verifying
this against the upstream docs is what shaped the template — do not "simplify"
it back to relying on the environment variable.

---

## Configuration Reference

All settings live in `.env`. `.env.example` is the authoritative, commented
copy; this table is the summary.

### Image and version

| Variable | Default | Notes |
|---|---|---|
| `HERMES_VERSION` | `v1.0.2` | **The upgrade knob.** Full release tag, never `latest` |
| `HERMES_IMAGE` | `hermes-agent` | Local image name |
| `REGISTRY` / `REGISTRY_NAMESPACE` | (empty) | For `make push`; empty = Docker Hub |
| `PLATFORMS` | `linux/amd64,linux/arm64` | Multi-arch build targets |
| `COMPOSE_PROJECT_NAME` | `hermes` | Container and volume name prefix |

### State and identity

| Variable | Default | Notes |
|---|---|---|
| `HERMES_DATA_DIR` | `./data` | Host side of the `/opt/data` bind mount |
| `HERMES_UID` / `HERMES_GID` | `10000` | Runtime user; must match the data dir owner |

### Endpoint and model

| Variable | Default | Notes |
|---|---|---|
| `OPENAI_BASE_URL` | — | **Required.** Include the `/v1` suffix |
| `OPENAI_API_KEY` | — | **Required.** Env-only, never written to disk |
| `HERMES_MODEL` | `claude-opus` | **Required.** Model name the endpoint expects |
| `HERMES_PROVIDER` | `custom` | Use `openai-api` only for the real OpenAI API |
| `HERMES_MODEL_CONTEXT_LENGTH` | `131072` | Set explicitly if the endpoint hides its window |
| `HERMES_FORCE_RENDER_CONFIG` | (empty) | `1` re-renders `config.yaml` on next boot |

### Secrets — generated by `make init`

| Variable | Min | Notes |
|---|---|---|
| `API_SERVER_KEY` | 8 chars | Bearer token. Gates **every** deployment, loopback included |
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | — | Webapp sign-in |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | — | Webapp sign-in |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | 32 bytes | Cookie HMAC; blank = logout on restart |

The `HERMES_DASHBOARD_*` prefix on Webapp variables is upstream's naming, not a
mistake — the Webapp reads these.

### Services, runtime, database

| Variable | Default | Notes |
|---|---|---|
| `HERMES_BIND_ADDR` | `127.0.0.1` | The single switch controlling exposure |
| `API_SERVER_PORT` / `WEBAPP_PORT` | `8642` / `9120` | |
| `HERMES_SHM_SIZE` | `1gb` | Chromium needs it; the 64 MB default crashes |
| `HERMES_MEM_LIMIT` / `HERMES_CPU_LIMIT` | `4g` / `2.0` | Upstream recommends 2–4 GB / 2 cores |
| `HERMES_DB_JOURNAL_MODE` | `wal` | Use `delete` on Docker Desktop bind mounts |
| `HERMES_TIMEZONE` | `UTC` | Affects cron schedules |

---

## Operations

`make help` lists every target. The ones that matter day to day:

```bash
make up / down / restart      # lifecycle
make logs                     # follow the gateway
make ps                       # status including health
make health                   # query /health from inside the container
make shell                    # shell as the `hermes` user
make shell-root               # root shell (debugging only)
make backup                   # snapshot ./data → backups/
make setup                    # interactive wizard (stops the gateway first)
```

### Logs

Two locations, by design:

- `docker compose logs` — the gateway tees here.
- `data/logs/` — `agent.log`, `errors.log`, `container-boot.log`,
  `gateways/<profile>/current`.

### Upgrading

```bash
make versions              # list release tags, newest first
./update.sh --to v1.0.3    # bump .env and update
make update                # update to the already-pinned version
./update.sh --dry-run      # show the plan, change nothing
```

`update.sh` runs: **pull → stop → backup → rebuild → up → health**. If anything
fails after the stop, an exit trap brings the **previous** version back up, so an
upgrade never leaves the agent down. Rollback is the same command with an older
tag; `data/` is untouched.

### Deploying the image

| Method | Command | Use when |
|---|---|---|
| Build on host | `make up` | Simplest; a VPS with a Docker Hub account |
| Registry | `make push` | Multi-arch, pull everywhere |
| No registry | `make save` + `scp` + `make load` | Registry unreachable |

---

## Development Workflow

There is no test suite. Validation is: **build it, boot it, probe it.**

```bash
# 1. Syntax-check every script after editing
for f in update.sh versions.sh scripts/load-image.sh scripts/00-render-config; do
  bash -n "$f" || echo "FAIL: $f"
done

# 2. Validate the compose file (needs a .env to exist)
cp .env.example .env && docker compose config -q && rm .env

# 3. Build and boot for real
make up && sleep 20 && make ps

# 4. Prove the hook ran, and in the right order
docker compose logs hermes | grep -n 'cont-init'
#   00-render-config MUST appear before 01-hermes-setup

# 5. Prove /health and auth
curl -s http://127.0.0.1:8642/health
docker compose exec hermes sh -c \
  'P=/opt/hermes/.venv/bin/python; "$P" -c "import urllib.request,urllib.error
try: print(urllib.request.urlopen(\"http://127.0.0.1:8642/v1/models\").status)
except urllib.error.HTTPError as e: print(\"401 expected:\", e.code)"'
```

### Testing the render hook in isolation

Faster than a full rebuild, and the way to exercise edge cases:

```bash
mkdir -p /tmp/h/data
env -i PATH="$PATH" \
  HERMES_CONFIG_TEMPLATE="$PWD/config/config.yaml.template" \
  HERMES_CONFIG_TARGET=/tmp/h/data/config.yaml \
  HERMES_MODEL="claude-opus" \
  OPENAI_BASE_URL="http://example:4000/v1" \
  HERMES_UID=10000 \
  bash scripts/00-render-config
cat /tmp/h/data/config.yaml
```

Run it twice — the second run must report `already exists — leaving it
untouched`. Then with `HERMES_FORCE_RENDER_CONFIG=1` and confirm a
`config.yaml.bak.<timestamp>` appears.

Always test values containing `&`, `\`, `"` and `|`: the substitution is
implemented with `awk` + `ENVIRON` precisely so replacement text is never
interpreted. A `sed` or `envsubst` rewrite would silently corrupt such values.

---

## What To Change Carefully

| File | Why it is high-impact |
|---|---|
| `Dockerfile` | `ARG HERMES_VERSION` + `FROM` are the version contract. **Never** add `ENTRYPOINT` or `USER` |
| `scripts/00-render-config` | Runs as root at boot; a failure here affects the whole container |
| `docker-compose.yml` | Ports, healthcheck, limits, `shm_size`, the data mount |
| `config/config.yaml.template` | Defines what every new deployment starts with |
| `.env.example` | The secret and configuration contract for humans and AI tools |

Be careful with:

- **`ENTRYPOINT` / `USER` in the Dockerfile.** The official entrypoint execs
  s6-overlay as PID 1 and drops privileges itself. Overriding either removes the
  supervisor and the zombie reaper.
- **The `00-` prefix.** It is what makes the hook run before `01-hermes-setup`.
- **`API_SERVER_KEY`.** It gates the loopback bind too — the API exposes the full
  toolset including terminal commands.
- **Two containers on one `HERMES_DATA_DIR`.** The session and memory stores are
  not concurrency-safe. Use a Hermes profile instead.
- **`make distclean`.** It deletes `data/`, `backups/` and `dist/`.

---

## Guidance For AI Tools

- **Treat this as an infra/config repo.** There is no application code to read.
- **Read first:** `docker-compose.yml`, `Dockerfile`, `scripts/00-render-config`.
  Those three explain the whole system.
- **Do not invent environment variables.** Upstream reads `HERMES_*`,
  `API_SERVER_*` and `HERMES_DASHBOARD_*`. Check
  https://hermesagent.com/docs/reference/environment-variables before adding one.
- **The docs moved** from `hermes-agent.nousresearch.com` to `hermesagent.com`
  (the old URLs 301).
- **Verify against the live image, not your memory.** Upstream moves quickly;
  `docker compose logs` and a real `/health` probe settle most questions.
- **Never print or commit secrets.** `.env` is gitignored and excluded from the
  build by `.dockerignore`. Keep it that way.
- **Keep the API key off disk** in any template change.
- **Do not add `security_opt: no-new-privileges:true`** without checking: it
  breaks `sudo` inside the container, which upstream supports via `SUDO_PASSWORD`.

---

## Known Gaps and Assumptions

Verify these before relying on them; each was documented with a fallback in
`README.md` §"Assumptions and verification" (line 373):

1. **`key_env: OPENAI_API_KEY` for a custom endpoint is inferred, not confirmed**
   against a real endpoint. Fallback: use a unique name (`HERMES_CUSTOM_API_KEY`)
   or `HERMES_PROVIDER=openai-api`.
2. **`HERMES_MODEL_CONTEXT_LENGTH=131072` is a default**, not a detected value.
   Wrong values cause truncated requests rather than clean errors.
3. **`/health` is unauthenticated today.** If upstream closes it, the healthcheck
   reports `unhealthy` while the agent still works — replace `healthcheck.test`.
4. **No automated tests.** Everything above is verified by hand.
5. **No CI.** No linting, no image scanning, no automated version bumps.

This project does not provide: VPS provisioning, a reverse proxy or TLS
termination, monitoring/alerting, or a backup scheduler. Add those separately.

---

## Suggested First Checks

For anyone (or any agent) picking this up cold:

1. `make help` — see the available operations.
2. Read `docker-compose.yml` — ports, limits, healthcheck, data mount.
3. Read `scripts/00-render-config` — how `config.yaml` comes to exist.
4. `make check` then `make up`, and watch `make logs` for the two `cont-init`
   lines in the right order.
5. `curl http://127.0.0.1:8642/health` → expect `{"status":"ok",...}`.
6. Confirm `/v1/models` returns **401** without the bearer key.
7. `grep -r 'sk-' data/` → must find nothing.

---

## Non-Goals

- Forking or patching Hermes itself.
- Reimplementing anything the official image already does.
- Running two gateways against one data directory.
- Exposing ports to the internet by default.
- Replacing the official `setup` wizard for provider credentials.

---

## References

- Docker guide — https://hermesagent.com/docs/user-guide/docker
- Configuration — https://hermesagent.com/docs/user-guide/configuration
- Providers / custom endpoints — https://hermesagent.com/docs/integrations/providers
- API server — https://hermesagent.com/docs/user-guide/features/api-server
- Environment variables — https://hermesagent.com/docs/reference/environment-variables
- Security — https://hermesagent.com/docs/user-guide/security
- Image tags — https://hub.docker.com/r/nousresearch/hermes-agent/tags
- `README.md` — end-user quickstart, VPS deployment, security notes
