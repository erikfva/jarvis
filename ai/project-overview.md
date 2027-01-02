# Hermes Agent — Docker Deployment — Project Overview

> Onboarding document for AI agents and human contributors.
> Last updated: 2027-01 (pin refreshed to upstream `v1.1.3`, single-sourced
> from `.env.example` and verified against the live image — see Known Gaps for
> what is still boot-level untested).

This project deploys **[Hermes Agent](https://hermesagent.com)** by Nous Research
on a VPS using Docker. It is a **deployment wrapper**, not a fork: the runtime is
the official image `nousresearch/hermes-agent`, and everything here exists to
version-pin it, render its configuration from environment variables, bridge the
provider API key into the data directory's `.env`, give it a safe upgrade path,
keep an encrypted off-site backup of its state, and publish the wrapper image to
GHCR so a replacement VPS never has to build anything.

---

## What This Project Is

Five things, and nothing else:

1. **A pinned base image.** `Dockerfile` builds `FROM nousresearch/hermes-agent:${HERMES_VERSION}`.
   Upgrading is changing one variable in `.env` and rebuilding (or repinning
   `HERMES_IMAGE_REF` to a published wrapper image).
2. **A configuration template and a provider-key bridge.** On first boot, a
   small s6 hook renders `config/config.yaml.template` into the data directory,
   substituting environment variables for `@@PLACEHOLDER@@` tokens; a second
   hook later bridges the provider API key from the container environment into
   the data directory's own `.env`, under the name `config.yaml`'s
   `model.key_env` points at. A third hook installs the voice extras.
3. **Operational scripts.** A Makefile, `update.sh`, `versions.sh` and
   `load-image.sh` covering build, deploy, upgrade, rollback and registry-free
   transfer.
4. **An encrypted backup and recovery subsystem** (`scripts/*restic*.sh`,
   `.env.restic`): Hermes-native `hermes backup --routines-paused` archives,
   pushed through Restic to a private S3-compatible bucket every ten minutes,
   with a restore path that refuses to boot an empty agent and restores cron
   job enablement exactly. See `ai/JV1-persistent-memory/spec.md`.
5. **A GitHub Actions image pipeline** (`.github/workflows/`): PR builds validate
   the image without publishing; trusted `main` pushes publish a multi-arch
   wrapper image to GHCR as `latest` and delete superseded tagged versions.
   See `ai/JV2-github-image-pipeline/spec.md`.

**Do not expect application source code.** There is no `src/`, no service
implementation, and no Hermes logic here. If you need to change how Hermes
*behaves*, you are in the wrong repository — that is upstream.

---

## Architecture at a Glance

```text
                    make up
              (HERMES_RUNTIME=compose | prod)
                        │
        ┌───────────────┴──────────────────────────────┐
        │  container: hermes  (restart: unless-stopped)│
        │  image: wrapper (FROM nousresearch/hermes-   │
        │          agent:${HERMES_VERSION})            │
        │  PID 1 = entrypoint-dispatch → s6 /init (root)│
        │     │                                        │
        │     ├── /etc/cont-init.d/00-render-config    │ ← this project
        │     ├── /etc/cont-init.d/01-hermes-setup      │ ← official (stage2)
        │     ├── /etc/cont-init.d/016-inject-…key      │ ← this project
        │     ├── /etc/cont-init.d/017-setup-voice      │ ← this project
        │     ├── /etc/cont-init.d/02-reconcile-…      │ ← official
        │     │                                        │
        │     └── drops to user `hermes` (UID 10000)    │
        │           ├── gateway → :8642 API + /health  │
        │           └── webapp    → :9120 browser UI   │
        └───────┬───────────────────────┬──────────────┘
                │ bind mount            │ hermes backup --routines-paused
                ▼                       ▼
        ./data → /opt/data        zip archive → /root/hermes-restic-staging
        (the ONLY state dir)             │
                                          ▼
                              Restic → private S3-compatible bucket
                              (every 10 min via /etc/cron.d/hermes)

  GitHub Actions (main push) → buildx → ghcr.io/<owner>/<repo>:latest
  replacement VPS: make init prod → docker pull + run, restore latest snapshot
```

### Ports

| Port | Service | Default bind | Auth |
|---|---|---|---|
| 8642 | OpenAI-compatible API server + `/health` (also `/v1/health`) | `127.0.0.1` | `API_SERVER_KEY` (bearer) |
| 9120 | Webapp (browser UI) | `127.0.0.1` | `HERMES_DASHBOARD_BASIC_AUTH_*` |
| 9119 | Legacy dashboard — **not used** (deprecated upstream) | — | — |

Both published ports bind to loopback. Reach them with an SSH tunnel:

```bash
ssh -N -L 9120:127.0.0.1:9120 -L 8642:127.0.0.1:8642 user@your-vps
```

### Two runtimes: `compose` and `prod`

`HERMES_RUNTIME` in `.env` selects how `make up/down/logs/ps/shell/health` talk
to the agent:

- `compose` (default) — Docker Compose, local build or `HERMES_IMAGE_REF` pull.
- `prod` — direct `docker run` of a published image (`HERMES_IMAGE_REF`
  required; `make init prod` sets this). All runtime flags Compose would apply
  (loopback publishes, `--shm-size`, memory/CPU limits, healthcheck with
  120s start period, `--restart unless-stopped`, log rotation) are reproduced
  in `scripts/docker-hermes-runtime.sh`, including one-off and interactive CLI
  containers with the entrypoint overridden to `hermes` and `HERMES_HOME=/opt/data`.

---

## Repository Layout

```
jarvis/                              ← project root
├── Dockerfile                       # FROM official image, +3 hooks, +template, +ffmpeg/curl
├── docker-compose.yml               # service, healthcheck, limits, ports
├── .env.example                     # every deployment setting, documented
├── .env.restic.example              # Restic/S3 credentials for the backup subsystem
├── Makefile                         # targets incl. backup-restic/restore-restic/prune-restic
├── README.md                        # end-user quickstart and reference
├── update.sh                        # compose-mode upgrade flow with rollback safety
├── versions.sh                      # lists upstream release tags from Docker Hub
├── config/
│   └── config.yaml.template         # rendered → /opt/data/config.yaml
├── scripts/
│   ├── 00-render-config             # s6 hook: render config.yaml (before 01)
│   ├── 016-inject-provider-key      # s6 hook: bridge provider key → data/.env (after 01)
│   ├── 017-setup-voice              # s6 hook: install stt-whisper + edge-tts extras, set voice config
│   ├── docker-hermes-runtime.sh    # shared helpers for the prod (direct Docker) runtime
│   ├── load-image.sh                # deploy a `docker save` tarball
│   ├── ensure-restic-deps.sh        # install/upgrade Restic ≥0.14 and cron (make init)
│   ├── restic-common.sh             # credential loading + strict permission checks
│   ├── init-restic.sh               # make init decision: first run vs restore
│   ├── backup-restic.sh             # hermes backup → staged zip → restic snapshot
│   ├── restore-restic.sh            # restic dump → hermes import → cron resume → up
│   ├── prune-restic.sh              # retention: keep-last 30, keep-daily 7
│   └── install-backup-cron.sh       # /etc/cron.d/hermes every 10 minutes
├── .github/workflows/
│   ├── pr-image.yml                 # PR: build linux/amd64, never publish
│   └── publish-image.yml             # main push: multi-arch GHCR latest + GC of old tags
└── ai/
    ├── project-overview.md          # ← this file
    ├── JV1-persistent-memory/spec.md        # backup/recovery spec (v2.0, implemented)
    └── JV2-github-image-pipeline/spec.md    # GHCR pipeline spec (v1.0, implemented)
```

Runtime directories are created by `make init` and are **not** committed:
`data/` (state), `backups/` (tar snapshots), `dist/` (image tarballs). Local
credential files `.env` and `.env.restic` (or `/root/hermes-backup.env` on a
VPS) exist only at runtime, are gitignored, and are excluded from the image by
`.dockerignore`. `/root/hermes-restic-staging/` (mode 0700) holds backup
staging; `/root/hermes-restore-status` records the last restore result
secret-free.

> If a `hermes-docker-deploy.zip` build artifact is present alongside this tree,
> regenerate it after changing a file or ignore it — do not edit it directly.

---

## Requirements

- `make` — the entry point for every command; not bundled with Docker.
- Docker Engine (+ `docker compose` plugin for compose mode).
- For the Restic subsystem only: Restic **≥ 0.14.0** (repository format v2) and
  a cron daemon. `make init` installs/upgrades both when a Restic credentials
  file is configured, including `restic self-update` for old packages.
- `python3`, `flock`, GNU `timeout` — used by the backup/restore scripts.

---

## Quick Start

```bash
make init          # creates .env, ./data, ./backups; generates the secrets
$EDITOR .env       # set OPENAI_BASE_URL, OPENAI_API_KEY, HERMES_MODEL
make check         # validates .env and docker-compose.yml
make up            # builds and starts
make logs          # follow the boot
```

`make init prod` instead selects the standalone Docker runtime: it requires
`HERMES_IMAGE_REF` (e.g. `ghcr.io/erikfva/jarvis:latest`), pulls and runs the
published wrapper image directly, and keeps the same Restic flows. `make init
compose` switches back.

After changing model settings or the provider credential in `.env`, run
`make configure` to rebuild/recreate the container, re-render `data/config.yaml`
and refresh the provider key in `data/.env` (timestamped backups are kept).

`make init` prints the generated Webapp password **once** — save it. Verify:

```bash
curl http://127.0.0.1:8642/health          # {"status":"ok",...}
curl -H "Authorization: Bearer $API_SERVER_KEY" \
     http://127.0.0.1:8642/v1/models        # 200; without the header it is 401
docker compose exec hermes hermes doctor   # flags an unset key_env, WAL issues, etc.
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
                                      → `017-setup-voice` → voice config keys

The render hook runs **before** the official `01-hermes-setup` (UID remap,
ownership fixes, seeding and schema migrations). The key-bridge hook runs
**after** `01-hermes-setup` and **before** `02-reconcile-profiles`; creating
`data/.env` earlier would suppress the official seed and the generated
`API_SERVER_KEY` append — hence the `016-` prefix. The voice hook runs last,
after the data directory is fully prepared and before the gateway starts. All
three orderings are load-bearing; upstream currently ships only `01-` and `02-`
hooks, so re-check `docker compose logs hermes | grep cont-init` after any
upstream version bump.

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
directory's own `.env` — not merely in the gateway process's environment
(upstream documents user-managed secrets in `~/.hermes/.env`). So a second boot
hook bridges the two:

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
- The value is never printed; the rewrite is atomic (`awk` + `ENVIRON`, same
  metacharacter reasoning as the render hook), the file is installed mode
  `0600`, and the hook never aborts the boot.

`hermes doctor` flags a configured `key_env` that names an unset variable — use
it as the post-boot auth sanity check.

### The API key value is never written to `config.yaml`

The template writes the variable's **name**, not its value:

```yaml
model:
  default: "claude-opus"
  provider: custom
  base_url: "http://host.docker.internal:4000/v1"
  key_env: OPENAI_API_KEY      # name only — value is bridged into data/.env by 016
  context_length: 131072
```

This is a hard invariant for `config.yaml`, the template, the image and the
logs: do not inline a key there. The one place the value is written on disk
inside the deployment is `data/.env`, under the `key_env` name, mode `0600` —
the same private file the official setup already uses for `API_SERVER_KEY`.
(The host `.env` that Compose reads is the other copy, as before.)

### Why `base_url` is literal, not `OPENAI_BASE_URL`

Upstream honours `OPENAI_BASE_URL` **only** for the `openai-api` provider. For
every other provider the endpoint must come from `model.base_url`, so the
project writes it explicitly and defaults `HERMES_PROVIDER=custom`. This is
confirmed by the current providers documentation — do not "simplify" it back to
relying on the environment variable. (Upstream also binds a process-env
`OPENAI_API_KEY` to the exact `OPENAI_BASE_URL` origin; the bridge makes the
credential work regardless of which resolution path the release uses.)

### The voice hook (`017-setup-voice`)

After official setup, the hook reuses a healthy venv generation recorded in
`data/installs/*/facts.json`, or installs the `stt-whisper` and `edge-tts`
extras together with `hermes pm install --extra …`; it then applies the Spanish
STT / Bolivian Edge-TTS settings through `hermes config set` (`stt.*`,
`tts.*`, `voice.auto_tts`, `voice.auto_tts_mode: voice_only`), running everything
as the `hermes` user. The hook reads upstream install-manager internals
(`facts.json`, the venv layout), so it must be re-verified against the image
whenever `HERMES_VERSION` changes — see Known Gaps.

### Wrapper-only vs upstream environment variables

`.env` holds three kinds of variables. Know which kind you are touching:

| Kind | Variables | Consumed by |
|---|---|---|
| Upstream env vars | `OPENAI_BASE_URL`, `OPENAI_API_KEY`, `HERMES_MODEL`, `HERMES_PROVIDER`, `HERMES_TIMEZONE`, `API_SERVER_*`, `WEBAPP_*`, `HERMES_DASHBOARD_BASIC_AUTH_*`, `SUDO_PASSWORD`, … | Hermes itself |
| Wrapper template inputs | `HERMES_MODEL_CONTEXT_LENGTH` → `model.context_length`, `HERMES_DB_JOURNAL_MODE` → `database.journal_mode` | only the render hook (they are **not** upstream env vars) |
| Wrapper/deployment controls | `HERMES_VERSION`, `HERMES_IMAGE`, `HERMES_IMAGE_TAG`, `HERMES_IMAGE_REF`, `HERMES_RUNTIME`, `REGISTRY*`, `COMPOSE_PROJECT_NAME`, `HERMES_DATA_DIR`, `HERMES_UID/GID`, `HERMES_BIND_ADDR`, `HERMES_SHM_SIZE`, `HERMES_MEM_*`, `HERMES_CPU_LIMIT`, `HERMES_FORCE_RENDER_CONFIG`, `HERMES_KEY_SOURCE`, `HERMES_PROVIDER_KEY_ENV`, `HERMES_INJECT_PROVIDER_KEY_FORCE`, `RESTIC_ENV_FILE` | Makefile, Compose, hooks, runtime scripts |

Note that upstream documents `HERMES_MODEL` as a *process-level override* used
by the cron scheduler, with `config.yaml` preferred for normal use. The wrapper
writes both from the same `.env` value, so they cannot disagree — keep that
coupling if you ever split them.

---

## Configuration Reference

All settings live in `.env`. `.env.example` is the authoritative, commented
copy; this table is the summary. Restic credentials live separately in
`.env.restic` (or `/root/hermes-backup.env`), never in `.env`.

### Image and version

| Variable | Default | Notes |
|---|---|---|
| `HERMES_VERSION` | `v1.1.3` | **The upgrade knob.** Full release tag, never `latest`. Single-sourced from the `HERMES_VERSION=` line in `.env.example` — the Dockerfile `ARG`, the Makefile/`update.sh` fallbacks and both CI workflows read it from there |
| `HERMES_IMAGE` | `hermes-agent` | Local wrapper image name |
| `HERMES_IMAGE_TAG` | `local` / `manual-<ver>` | Wrapper tag, separate from the upstream pin |
| `HERMES_IMAGE_REF` | (empty) | Full reference/digest; when set, Compose pulls instead of building; required for `HERMES_RUNTIME=prod` |
| `HERMES_RUNTIME` | `compose` | `prod` runs the published image directly with Docker |
| `REGISTRY` / `REGISTRY_NAMESPACE` | (empty) | For `make push`; empty = Docker Hub |
| `PLATFORMS` | `linux/amd64,linux/arm64` | Multi-arch build targets |
| `COMPOSE_PROJECT_NAME` | `hermes` | Container name prefix; also the prod-mode container name |

### State and identity

| Variable | Default | Notes |
|---|---|---|
| `HERMES_DATA_DIR` | `./data` | Host side of the `/opt/data` bind mount |
| `HERMES_UID` / `HERMES_GID` | `10000` | Runtime user; must match the data dir owner (`PUID`/`PGID` are upstream aliases) |

### Endpoint and model

| Variable | Default | Notes |
|---|---|---|
| `OPENAI_BASE_URL` | — | **Required.** Include the `/v1` suffix |
| `OPENAI_API_KEY` | — | **Required.** Name only in `config.yaml` (`key_env`); value bridged into `data/.env` (0600) by `016-inject-provider-key` |
| `HERMES_MODEL` | `claude-opus` | **Required.** Model name the endpoint expects |
| `HERMES_PROVIDER` | `custom` | Use `openai-api` only for the real OpenAI API |
| `HERMES_MODEL_CONTEXT_LENGTH` | `131072` | Wrapper input rendered to `model.context_length`; set explicitly if the endpoint hides its window |
| `HERMES_FORCE_RENDER_CONFIG` | (empty) | `1` re-renders `config.yaml` on next boot |
| `HERMES_KEY_SOURCE` | `OPENAI_API_KEY` | Env var `016-inject-provider-key` reads the provider secret from |
| `HERMES_PROVIDER_KEY_ENV` | (from `key_env`) | Exact name to write into `data/.env`; overrides `model.key_env` |
| `HERMES_INJECT_PROVIDER_KEY_FORCE` | (empty) | `1` overwrites an existing non-empty `data/.env` entry (backup kept) |

### Secrets — generated by `make init`

| Variable | Min | Notes |
|---|---|---|
| `API_SERVER_KEY` | 8 chars | Bearer token. Gates **every** deployment, loopback included |
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | — | Webapp sign-in |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | — | Webapp sign-in (plaintext form; upstream also accepts `…_PASSWORD_HASH`, preferred — see Known Gaps) |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | 32 bytes | Cookie HMAC. **Optional:** when blank, Hermes generates a key once and keeps it in `webapp/basic-auth-key` inside `/opt/data`, so sign-ins survive restarts; set it only to share one key across machines |

The `HERMES_DASHBOARD_*` prefix is upstream's naming, not a mistake — the
Webapp's basic-auth provider reads these.

### Services, runtime, database

| Variable | Default | Notes |
|---|---|---|
| `HERMES_BIND_ADDR` | `127.0.0.1` | The single switch controlling exposure |
| `API_SERVER_PORT` / `WEBAPP_PORT` | `8642` / `9120` | |
| `API_SERVER_HOST` | `0.0.0.0` | In-container bind so the published port reaches it (upstream's own default is loopback); `API_SERVER_KEY` is still required |
| `HERMES_SHM_SIZE` | `1gb` | Chromium needs it; the 64 MB default crashes |
| `HERMES_MEM_LIMIT` / `HERMES_CPU_LIMIT` | `4g` / `2.0` | Upstream recommends 2–4 GB / 2 cores |
| `HERMES_DB_JOURNAL_MODE` | `wal` | Wrapper input → `database.journal_mode`; use `delete` on Docker Desktop bind mounts |
| `HERMES_TIMEZONE` | `UTC` | Affects cron schedules |

### Restic backup credentials (`.env.restic`)

| Variable | Notes |
|---|---|
| `RESTIC_REPOSITORY` | `s3:https://<endpoint>/<bucket>/hermes` |
| `RESTIC_PASSWORD` | Repository encryption password — without it backups are unrecoverable |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_DEFAULT_REGION` | S3-compatible credentials |
| `RESTIC_BACKEND_ARGS` | Bash array applied to every restic invocation (e.g. path-style addressing for Hugging Face buckets) |
| `RESTIC_ENV_FILE` | Points the scripts at another protected credentials file |

The file must be owned by the caller (or root) and grant no group/other
permissions; every script re-checks this before sourcing it.

---

## Operations

`make help` lists every target. The ones that matter day to day:

```bash
make up / down / restart      # lifecycle (compose or prod runtime)
make logs                     # follow the gateway
make ps                       # status including health
make health                  # query /health from inside the container
make shell                    # shell as the `hermes` user
make shell-root               # root shell (debugging only)
make setup                    # interactive wizard (stops the gateway first)
make backup                   # tar snapshot ./data → backups/
make backup-restic            # encrypted Hermes-native snapshot → Restic repo
make restore-restic            # latest snapshot → import → cron resume → up → prune
make prune-restic             # retention: --keep-last 30 --keep-daily 7
```

### Logs

Multiple surfaces, by design:

- `docker compose logs` / `docker logs hermes` — the gateway tees here.
- `data/logs/` — `agent.log`, `errors.log`, `container-boot.log`,
  `gateways/<profile>/current` (rotated), plus `/root/backup.log` for the cron
  backup runs.

### Backups and recovery (the Restic subsystem)

`make init` is the decision point when Restic credentials exist:

- Repository has Hermes snapshots → run the restore path, then start the agent.
- Repository genuinely empty → initialize it, do a normal local first run, wait
  for `/health`, upload the first snapshot, install the cron schedule.
- Repository unreachable, or it holds snapshots but none tagged `hermes` →
  hard error; the scripts never boot an empty agent over existing history.

`backup-restic.sh` (root, `flock`-guarded against overlap): reads the enabled
cron job IDs from `data/cron/jobs.json`, creates the archive with
`hermes backup --routines-paused` into a container temp path (never inside
`/opt/data`), copies it to `/root/hermes-restic-staging` (0600), re-checks that
the enabled-job set did not change during the archive, then snapshots the
archive, the job-ID sidecar and the project `.env` with tag/host `hermes`,
`--retry-lock 20m`. A success timestamp lands in `/root/last-backup`.

`restore-restic.sh`: selects the newest `hermes` snapshot, `restic dump`s the
archive and sidecar, verifies ZIP integrity and job-ID syntax, stops the
gateway and proves it stopped, runs `hermes import --force` in a one-off
container (entrypoint overridden to `hermes`, staging mounted read-only),
handles the documented memory-provider second import pass, verifies with
`hermes cron list --all` that every restored job is paused, resumes exactly the
saved enabled IDs (rolling back to paused on any failure), starts the gateway,
waits for health, prints read-only `cron list --all` / `sessions list`, installs
the cron schedule and applies retention. A secret-free status record is written
to `/root/hermes-restore-status`.

The ten-minute schedule lives in `/etc/cron.d/hermes`; the installer enables
`cron.service`/`crond.service` under systemd or starts the daemon directly
otherwise.

### Upgrading

```bash
make versions              # list upstream release tags, newest first
./update.sh --to v1.0.3    # bump .env and update
make update                # update to the already-pinned version
./update.sh --dry-run      # show the plan, change nothing
```

`update.sh` runs: **pull → stop → backup → rebuild → up → health**, with an exit
trap that brings the previous version back up if anything fails after the stop.
Rollback is the same command with an older tag; `data/` is untouched. Note it
drives the **Compose** path only — under `HERMES_RUNTIME=prod`, update the
wrapper by repinning `HERMES_IMAGE_REF`/`HERMES_VERSION` and rerunning
`make up` (which pulls) after `make backup-restic`.

### Deploying the image

| Method | Command | Use when |
|---|---|---|
| Build on host | `make up` | Simplest; a VPS with a Docker Hub account |
| GHCR (CI-managed) | set `HERMES_IMAGE_REF=ghcr.io/<owner>/<repo>:latest`, `make init prod` | Replacement VPS; no build toolchain needed |
| Registry (manual) | `make push` | Multi-arch, pull everywhere; refuses CI-managed release tags |
| No registry | `make save` + `scp` + `make load` | Registry unreachable |

The publishing workflow keeps only the mutable `latest` tag (digest reported in
the run summary) and deletes superseded tagged package versions, retaining
untagged platform manifests. That is a deliberate spec decision — previous
wrapper revisions are not guaranteed to remain pullable, so record the digest
you deploy.

---

## Development Workflow

There is no test suite. Validation is: **build it, boot it, probe it.**

```bash
# 1. Syntax-check every script after editing
for f in update.sh versions.sh scripts/*.sh scripts/load-image.sh \
         scripts/00-render-config scripts/016-inject-provider-key scripts/017-setup-voice; do
  bash -n "$f" || echo "FAIL: $f"
done

# 2. Validate the compose file (needs a .env to exist)
cp .env.example .env && docker compose config -q && rm .env

# 3. Build and boot for real
make up && sleep 20 && make ps

# 4. Prove the hooks ran, and in the right order
docker compose logs hermes | grep -n 'cont-init'
#   00-render-config < 01-hermes-setup < 016-inject-provider-key
#   < 017-setup-voice < 02-reconcile-*

# 5. Prove /health and auth
curl -s http://127.0.0.1:8642/health
docker compose exec hermes hermes doctor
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

The Restic scripts can be rehearsed the same way against a throwaway repository
(`RESTIC_ENV_FILE` pointing at test credentials): run `backup-restic` twice in
a row to prove the `flock` skip, then `restore-restic` into an empty data
directory and confirm `/root/hermes-restore-status` reports success and the
cron enablement matches the sidecar.

---

## What To Change Carefully

| File | Why it is high-impact |
|---|---|
| `Dockerfile` | `ARG HERMES_VERSION` + `FROM` are the version contract. **Never** add `ENTRYPOINT` or `USER` |
| `scripts/00-render-config` | Runs as root at boot; a failure here affects the whole container |
| `scripts/016-inject-provider-key` | Writes the provider secret into `data/.env`; wrong placement or naming breaks provider auth (or suppresses the official `.env` seed) |
| `scripts/017-setup-voice` | Depends on upstream package-manager internals (`facts.json`, venv layout, `pm install --extra`) and on `stt:`/`tts:` config keys |
| `scripts/docker-hermes-runtime.sh` | Must stay flag-for-flag equivalent to `docker-compose.yml`; drift silently diverges the two runtimes |
| `scripts/*restic*.sh` | Recovery-critical; permission checks, locks and cron-state handling are safety properties |
| `docker-compose.yml` | Ports, healthcheck, limits, `shm_size`, the data mount |
| `config/config.yaml.template` | Defines what every new deployment starts with |
| `.env.example` / `.env.restic.example` | The secret and configuration contract for humans and AI tools |
| `.github/workflows/*.yml` | Pinned third-party action SHAs; both workflows read the upstream pin from `.env.example` and fail the run if the line is missing |

Be careful with:

- **`ENTRYPOINT` / `USER` in the Dockerfile.** The official entrypoint execs
  s6-overlay as PID 1 and drops privileges itself. Overriding either removes
  the supervisor and the zombie reaper.
- **The `00-` prefix.** It is what makes the hook run before `01-hermes-setup`.
- **The `016-` prefix.** It is what makes the key bridge run *after*
  `01-hermes-setup` has seeded `data/.env` and before `02-reconcile-profiles`
  starts the gateway.
- **The `017-` prefix.** It must run after the venv in `/opt/data` is usable;
  renaming it ahead of `01-` makes the voice install fail on first boot.
- **`API_SERVER_KEY`.** It gates the loopback bind too — the API exposes the
  full toolset including terminal commands.
- **Two containers on one `HERMES_DATA_DIR`.** The session and memory stores
  are not concurrency-safe. Use a Hermes profile instead.
- **`make distclean`.** It deletes `data/`, `backups/` and `dist/`.

---

## Guidance For AI Tools

- **Treat this as an infra/config repo.** There is no application code to read.
- **Read first:** `docker-compose.yml`, `Dockerfile`,
  `scripts/00-render-config`, `scripts/016-inject-provider-key`,
  `scripts/docker-hermes-runtime.sh`, `scripts/restore-restic.sh`. Those six
  explain the whole system.
- **Read the specs before changing the backup or pipeline subsystems:**
  `ai/JV1-persistent-memory/spec.md` (backup/recovery invariants) and
  `ai/JV2-github-image-pipeline/spec.md` (image publication rules).
- **Do not invent environment variables.** Check
  https://hermesagent.com/docs/reference/environment-variables first, and keep
  wrapper-only inputs (`HERMES_MODEL_CONTEXT_LENGTH`,
  `HERMES_DB_JOURNAL_MODE`) out of the upstream namespace mentally — they are
  template inputs, not Hermes variables.
- **The docs moved** from `hermes-agent.nousresearch.com` to `hermesagent.com`
  (the old URLs 301). Useful pages beyond the ones in References: the CLI
  reference (`hermes backup` / `import` / `cron` / `pm` / `doctor`), the
  backup-and-transfer guide, and the Webapp authentication page.
- **Verify against the live image, not your memory.** Upstream moves quickly;
  `docker compose logs`, a real `/health` probe and `hermes doctor` settle
  most questions.
- **Never print or commit secrets.** `.env` and `.env.restic` are gitignored and
  excluded from the build by `.dockerignore`. Keep them that way.
- **Keep the API key value out of `config.yaml`, the template, the image and
  the logs.** The only sanctioned on-disk copy inside the deployment is
  `data/.env` (0600), written by `016-inject-provider-key` under the `key_env`
  name. Never print its value.
- **Do not add `security_opt: no-new-privileges:true`** without checking: it
  breaks `sudo` inside the container, which upstream supports via
  `SUDO_PASSWORD`.

---

## Known Gaps and Assumptions

Verify these before relying on them; each was documented with a fallback in
`README.md` §"Assumptions and verification".

1. **The upstream pin was refreshed to `v1.1.3` and verified against the live
   image.** The pin is single-sourced from `.env.example`: the Dockerfile
   `ARG` default, the Makefile and `update.sh` fallbacks, and both GitHub
   Actions workflows derive it from that line (CI fails the run if the line is
   missing), so the previous four-site drift cannot recur. Verified directly
   against `nousresearch/hermes-agent:v1.1.3`
   (digest `sha256:321d1f195d57…cac0545527`): the image ships three upstream
   `cont-init` hooks — `01-hermes-setup`, `015-supervise-perms` and
   `02-reconcile-profiles` — and lexical ordering still runs the wrapper's
   hooks as `00- → 01- → 015- → 016- → 017- → 02-` (`015-` only adjusts s6
   supervise-directory permissions under `/run`; it touches nothing in
   `/opt/data`), so the render-before-setup and bridge/voice-before-gateway
   invariants hold; `/opt/hermes/bin/hermes` and the venv python exist at the
   paths the healthcheck probes; `hermes pm install` accepts repeatable
   `--extra NAME`; `hermes backup` accepts `-o` and `--routines-paused`;
   `hermes import` accepts `--force`; `hermes cron` exposes
   `list --all`/`pause`/`resume`; `hermes config set/unset` and top-level
   `doctor`/`sessions` exist. Still exercised only historically (on
   `v1.0.2`): a full wrapper boot with a live provider endpoint, the voice
   extras install at boot, and a backup→restore rehearsal — re-run those on
   the new pin before trusting them in production.
2. **Provider auth against a live endpoint has not been re-verified on the
   current pin.** Upstream documents `key_env` resolution against
   `~/.hermes/.env` (exactly what `016` bridges) and also binds process-env
   `OPENAI_API_KEY` to the exact `OPENAI_BASE_URL` origin, so both paths
   should work. `hermes doctor` is the fastest check. Fallback if
   authentication fails: use a unique name — set `key_env:
   HERMES_CUSTOM_API_KEY` in the template/config,
   `HERMES_PROVIDER_KEY_ENV=HERMES_CUSTOM_API_KEY` (and `HERMES_KEY_SOURCE`
   if the secret lives under a different env var) — or
   `HERMES_PROVIDER=openai-api`.
3. **Webapp basic auth uses the plaintext password env var.** Upstream prefers
   `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH` (scrypt, no plaintext at rest)
   and discourages the basic provider for public exposure (no MFA). With the
   loopback bind plus an SSH tunnel the current setup is acceptable; prefer the
   hash variable, or Nous Portal/OIDC, before any non-loopback exposure. Also
   note the corrected secret behaviour: a blank
   `HERMES_DASHBOARD_BASIC_AUTH_SECRET` no longer logs users out on restart —
   Hermes persists the generated key under `webapp/basic-auth-key` in `/opt/data`.
4. **`017-setup-voice` leans on upstream internals.** The `pm install --extra
   stt-whisper --extra edge-tts` invocation, the `facts.json` venv discovery,
   and the exact `stt.local.model` / `stt.enabled` config keys are verified
   against the pinned image, not against a documented public contract. Treat
   any `HERMES_VERSION` bump as requiring a voice-hook re-test.
5. **The restore script's second-import-pass detection greps for a fixed
   command string.** Upstream prints the retry command (documented as
   `hermes -p <profile> import --force -- <zipfile>`, with the path/instruction
   changing under a custom `HERMES_HOME`). If the printed form differs, the
   retry is skipped and restore fails safely — broaden the match or parse the
   printed command instead of reconstructing it.
6. **`HERMES_MODEL_CONTEXT_LENGTH=131072` is a default**, not a detected value;
   upstream resolves context from `/v1/models` and per-model overrides first.
   Wrong values cause truncated requests rather than clean errors.
7. **`/health` is unauthenticated today** (as is `/v1/health`; `/health/detailed`
   is the authenticated readiness probe). If upstream closes it, the healthcheck
   reports `unhealthy` while the agent still works — replace `healthcheck.test`.
8. **`update.sh` covers the Compose runtime only.** Prod-mode (direct Docker)
   upgrades are a manual repin + `make up`; no equivalent stop/backup/rollback
   automation exists there yet.
9. **Backup retention vs storage growth.** Ten-minute snapshots with
   `--keep-last 30 --keep-daily 7` retain roughly five hours of 10-minute
   points plus a week of dailies. Measure repository growth against the bucket
   quota (Hugging Face private storage: 100 GB) and consider `--keep-hourly`
   before relying on the free tier.
10. **No automated tests.** CI builds the image on PRs and publishes on `main`;
    nothing boots a container, probes `/health`, or rehearses a restore.
11. **`model.context_length` and `database.journal_mode` now hot-apply** where
    upstream supports it; the wrapper still routes changes through
    `HERMES_FORCE_RENDER_CONFIG=1` + restart, which is correct but heavier than
    upstream's live path.

This project does not provide: VPS provisioning, a reverse proxy or TLS
termination, monitoring/alerting, or an off-site copy of `.env.restic` itself
(keep the Restic password in a password manager — without it the encrypted
snapshots are unrecoverable).

---

## Suggested First Checks

For anyone (or any agent) picking this up cold:

1. `make help` — see the available operations.
2. Read `docker-compose.yml` — ports, limits, healthcheck, data mount.
3. Read `scripts/00-render-config`, `scripts/016-inject-provider-key` and
   `scripts/017-setup-voice` — how config, the provider key and the voice
   extras reach `/opt/data`.
4. `make check` then `make up`, and watch `make logs` for the `cont-init`
   lines in the right order: `00-render-config` → `01-hermes-setup` →
   `016-inject-provider-key` → `017-setup-voice` → `02-reconcile-…`.
5. `curl http://127.0.0.1:8642/health` → expect `{"status":"ok",...}`; then
   `docker compose exec hermes hermes doctor`.
6. Confirm `/v1/models` returns **401** without the bearer key.
7. `grep 'sk-' data/config.yaml` → must find nothing (the value lives only in
   the host `.env` and, mode `0600`, in `data/.env` under the `key_env` name):
   `stat -c '%a' data/.env` → expect `600`.
8. If Restic is configured: `restic snapshots --tag hermes` lists recent
   snapshots, and `/root/last-backup` is fresher than ten minutes.

---

## Non-Goals

- Forking or patching Hermes itself.
- Reimplementing anything the official image already does.
- Running two gateways against one data directory.
- Exposing ports to the internet by default.
- Replacing the official `setup` wizard for provider credentials.
- Automatic VPS provisioning, or resuming tasks that were in flight when the
  old VPS disappeared.

---

## References

- Docker guide — https://hermesagent.com/docs/user-guide/docker
- Configuration — https://hermesagent.com/docs/user-guide/configuration
- Providers / custom endpoints — https://hermesagent.com/docs/integrations/providers
- API server — https://hermesagent.com/docs/user-guide/features/api-server
- Environment variables — https://hermesagent.com/docs/reference/environment-variables
- CLI commands (backup / import / cron / pm / doctor) — https://hermesagent.com/docs/reference/cli-commands
- Backup and transfer — https://hermesagent.com/docs/user-guide/backup-and-transfer
- Webapp authentication — https://hermesagent.com/docs/user-guide/features/webapp-auth
- Security — https://hermesagent.com/docs/user-guide/security
- Image tags — https://hub.docker.com/r/nousresearch/hermes-agent/tags
- Restic retention — https://restic.readthedocs.io/en/stable/060_forget.html
- `README.md` — end-user quickstart, VPS deployment, security notes
- `ai/JV1-persistent-memory/spec.md` — backup/recovery spec
- `ai/JV2-github-image-pipeline/spec.md` — GHCR pipeline spec
