# Hermes Agent — Docker Deployment — Project Overview

> Onboarding document for AI agents and human contributors.
> Last updated: 2026-12-16

This project deploys **[Hermes Agent](https://hermesagent.com)** by Nous Research
on a VPS using Docker. It is a **deployment wrapper**, not a fork: the runtime is
the official image `nousresearch/hermes-agent`, and everything here exists to
version-pin it, render its configuration from environment variables, bridge the
provider API key into the data directory's `.env`, and give it a safe upgrade path.

---

## What This Project Is

Three things, and nothing else:

1. **A pinned base image.** `Dockerfile` builds `FROM nousresearch/hermes-agent:${HERMES_VERSION}`.
   Upgrading is changing one variable in `.env` and rebuilding.
2. **A configuration template and a provider-key bridge.** On first boot, a
   small s6 hook renders `config/config.yaml.template` into the data directory,
   substituting environment variables for `@@PLACEHOLDER@@` tokens; a second
   hook later bridges the provider API key from the container environment into
   the data directory's own `.env`, under the name `config.yaml`'s
   `model.key_env` points at.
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
        │     ├── /etc/cont-init.d/016-inject-…     │ ← this project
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
│   ├── 00-render-config             # s6 hook: render config.yaml (before 01)
│   ├── 016-inject-provider-key      # s6 hook: bridge provider key → data/.env (after 01)
│   └── load-image.sh                # deploy a `docker save` tarball
└── ai/
    └── project-overview.md          # ← this file
```

Runtime directories are created by `make init` and are **not** committed:
`data/` (state), `backups/` (snapshots), `dist/` (image tarballs).

> If a `hermes-docker-deploy.zip` build artifact is present alongside this tree,
> regenerate it after changing a file or ignore it — do not edit it directly.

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

After changing model settings or the provider credential in `.env`, run
`make configure` to rebuild/recreate the container, re-render `data/config.yaml`
and refresh the provider key in `data/.env` (the prior config and any replaced
non-empty provider-key entry get timestamped backups).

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
                                      → `016-inject-provider-key` → `data/.env`

The render hook runs **before** the official `01-hermes-setup`. That ordering is
deliberate and load-bearing: the official stage later performs UID remap,
ownership fixes, seeding and schema migrations. The key-bridge hook runs
**after** `01-hermes-setup` and **before** `02-reconcile-profiles` — see
"The provider-key bridge" below. Both orderings are load-bearing.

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

### The provider-key bridge (`016-inject-provider-key`)

Hermes resolves a provider credential through `key_env` in `config.yaml`, which
names a variable that must exist in the profile secret scope — the data
directory's own `.env` — not merely in the gateway process's environment.
Compose passes `OPENAI_API_KEY` as a container environment variable, which the
resolver does not necessarily consult under that name. So a second boot hook
bridges the two:

- **Source:** `HERMES_KEY_SOURCE` (default `OPENAI_API_KEY`) in the container
  environment.
- **Destination name**, in priority order: `HERMES_PROVIDER_KEY_ENV` if set;
  else `model.key_env` parsed from `data/config.yaml`; else `OPENAI_API_KEY`.
  An env-reference destination (`key_env: ${env:...}`) is refused with a warning.
- **Existing values win:** a non-empty entry already in `data/.env` (e.g. set by
  the official `setup` wizard) is left untouched unless
  `HERMES_INJECT_PROVIDER_KEY_FORCE=1` (then a timestamped `.env.bak.<ts>` is
  kept first).
- **Variable names are validated:** source and destination names must be valid
  shell environment variable names before lookup or file rewriting. The source
  is read with Bash indirect expansion, not `eval`.
- **Placement is load-bearing:** it must run *after* `01-hermes-setup`, which
  seeds `data/.env` from `.env.example` only when the file is absent and appends
  the generated `API_SERVER_KEY`. Creating `.env` earlier would suppress that
  seed. Hence the `016-` prefix.
- The value is never printed; the rewrite is atomic (`awk` + `ENVIRON`, same
  metacharacter reasoning as the render hook), the file is installed mode
  `0600`, and the hook never aborts the boot.

### The API key value is never written to `config.yaml`

The template writes the variable's **name**, not its value:

```yaml
model:
  default: "claude-opus"
  provider: custom
  base_url: "http://host.docker.internal:4000/v1"
  key_env: OPENAI_API_KEY      # name only — value is bridged into data/.env by 016
```

This is a hard invariant for `config.yaml`, the template, the image and the
logs: do not inline a key there. The one place the value is written on disk
inside the deployment is `data/.env`, under the `key_env` name, mode `0600` —
the same private file the official setup already uses for `API_SERVER_KEY`.
(The host `.env` that Compose reads is the other copy, as before.)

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
| `OPENAI_API_KEY` | — | **Required.** Name only in `config.yaml` (`key_env`); value bridged into `data/.env` (0600) by `016-inject-provider-key` |
| `HERMES_MODEL` | `claude-opus` | **Required.** Model name the endpoint expects |
| `HERMES_PROVIDER` | `custom` | Use `openai-api` only for the real OpenAI API |
| `HERMES_MODEL_CONTEXT_LENGTH` | `131072` | Set explicitly if the endpoint hides its window |
| `HERMES_FORCE_RENDER_CONFIG` | (empty) | `1` re-renders `config.yaml` on next boot |
| `HERMES_KEY_SOURCE` | `OPENAI_API_KEY` | Env var `016-inject-provider-key` reads the provider secret from |
| `HERMES_PROVIDER_KEY_ENV` | (from `key_env`) | Exact name to write into `data/.env`; overrides `model.key_env` |
| `HERMES_INJECT_PROVIDER_KEY_FORCE` | (empty) | `1` overwrites an existing non-empty `data/.env` entry (backup kept) |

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
for f in update.sh versions.sh scripts/load-image.sh scripts/00-render-config scripts/016-inject-provider-key; do
  bash -n "$f" || echo "FAIL: $f"
done

# 2. Validate the compose file (needs a .env to exist)
cp .env.example .env && docker compose config -q && rm .env

# 3. Build and boot for real
make up && sleep 20 && make ps

# 4. Prove the hooks ran, and in the right order
docker compose logs hermes | grep -n 'cont-init'
#   00-render-config MUST precede 01-hermes-setup, and
#   016-inject-provider-key MUST follow 01-hermes-setup (before 02-reconcile-*),
#   followed by it reporting the key was written to data/.env (value not shown)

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

The key-bridge hook can be exercised the same way, against a throwaway data
dir with a seeded `config.yaml` (containing `key_env:`) and `.env`:

```bash
mkdir -p /tmp/h/data
printf 'model:\n  key_env: OPENAI_API_KEY\n' > /tmp/h/data/config.yaml
printf 'API_SERVER_KEY=seeded\n' > /tmp/h/data/.env
env -i PATH="$PATH" HERMES_HOME=/tmp/h/data OPENAI_API_KEY='sk-&|\test' \
  bash scripts/016-inject-provider-key
stat -c '%a' /tmp/h/data/.env        # expect 600
grep -c '^OPENAI_API_KEY=' /tmp/h/data/.env   # expect 1; value appears only here
```

Re-running must report the entry already set and leave it untouched; with
`HERMES_INJECT_PROVIDER_KEY_FORCE=1` it must instead keep a
`.env.bak.<timestamp>` and write the new value.

---

## What To Change Carefully

| File | Why it is high-impact |
|---|---|
| `Dockerfile` | `ARG HERMES_VERSION` + `FROM` are the version contract. **Never** add `ENTRYPOINT` or `USER` |
| `scripts/00-render-config` | Runs as root at boot; a failure here affects the whole container |
| `scripts/016-inject-provider-key` | Writes the provider secret into `data/.env`; wrong placement or naming breaks provider auth (or suppresses the official `.env` seed) |
| `docker-compose.yml` | Ports, healthcheck, limits, `shm_size`, the data mount |
| `config/config.yaml.template` | Defines what every new deployment starts with |
| `.env.example` | The secret and configuration contract for humans and AI tools |

Be careful with:

- **`ENTRYPOINT` / `USER` in the Dockerfile.** The official entrypoint execs
  s6-overlay as PID 1 and drops privileges itself. Overriding either removes the
  supervisor and the zombie reaper.
- **The `00-` prefix.** It is what makes the hook run before `01-hermes-setup`.
- **The `016-` prefix.** It is what makes the key bridge run *after*
  `01-hermes-setup` has seeded `data/.env` (earlier would suppress the seed and
  the generated `API_SERVER_KEY`) and before `02-reconcile-profiles` starts the
  gateway. Renumbering either hook breaks the boot sequence.
- **`API_SERVER_KEY`.** It gates the loopback bind too — the API exposes the full
  toolset including terminal commands.
- **Two containers on one `HERMES_DATA_DIR`.** The session and memory stores are
  not concurrency-safe. Use a Hermes profile instead.
- **`make distclean`.** It deletes `data/`, `backups/` and `dist/`.

---

## Guidance For AI Tools

- **Treat this as an infra/config repo.** There is no application code to read.
- **Read first:** `docker-compose.yml`, `Dockerfile`, `scripts/00-render-config`,
  `scripts/016-inject-provider-key`. Those four explain the whole system.
- **Do not invent environment variables.** Upstream reads `HERMES_*`,
  `API_SERVER_*` and `HERMES_DASHBOARD_*`. Check
  https://hermesagent.com/docs/reference/environment-variables before adding one.
- **The docs moved** from `hermes-agent.nousresearch.com` to `hermesagent.com`
  (the old URLs 301).
- **Verify against the live image, not your memory.** Upstream moves quickly;
  `docker compose logs` and a real `/health` probe settle most questions.
- **Never print or commit secrets.** `.env` is gitignored and excluded from the
  build by `.dockerignore`. Keep it that way.
- **Keep the API key value out of `config.yaml`, the template, the image and
  the logs.** The only sanctioned on-disk copy inside the deployment is
  `data/.env` (0600), written by `016-inject-provider-key` under the `key_env`
  name. Never print its value.
- **Do not add `security_opt: no-new-privileges:true`** without checking: it
  breaks `sudo` inside the container, which upstream supports via `SUDO_PASSWORD`.

---

## Known Gaps and Assumptions

Verify these before relying on them; each was documented with a fallback in
`README.md` §"Assumptions and verification" (line 373):

1. **Provider auth has not been tested against a live endpoint in this
   deployment.** Current Hermes environment-variable docs list
   `OPENAI_API_KEY` for a custom OpenAI-compatible endpoint paired with
   `OPENAI_BASE_URL`. The deployment-specific live request remains unverified.
   Fallback if authentication fails: use a unique name — set
   `key_env: HERMES_CUSTOM_API_KEY` in the template/config,
   `HERMES_PROVIDER_KEY_ENV=HERMES_CUSTOM_API_KEY` (and `HERMES_KEY_SOURCE` if
   the secret itself lives under a different env var) — or
   `HERMES_PROVIDER=openai-api`.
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
3. Read `scripts/00-render-config` — how `config.yaml` comes to exist — and
   `scripts/016-inject-provider-key` — how the provider key reaches `data/.env`.
4. `make check` then `make up`, and watch `make logs` for the `cont-init`
   lines in the right order: `00-render-config` → `01-hermes-setup` →
   `016-inject-provider-key` → `02-reconcile-…`.
5. `curl http://127.0.0.1:8642/health` → expect `{"status":"ok",...}`.
6. Confirm `/v1/models` returns **401** without the bearer key.
7. `grep 'sk-' data/config.yaml` → must find nothing (the value lives only in
   the host `.env` and, mode `0600`, in `data/.env` under the `key_env` name):
   `stat -c '%a' data/.env` → expect `600`.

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
