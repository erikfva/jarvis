# Hermes Agent — Docker deployment

A ready-to-deploy Docker/Compose project for **[Hermes Agent](https://hermesagent.com)** by
[Nous Research](https://nousresearch.com), built on the **official image**
`nousresearch/hermes-agent`. Nothing about Hermes is reimplemented here: the
project adds a version-controlled base image, a configuration template that is
rendered on first boot, and the operational scripts to run it on a VPS and
upgrade it safely.

```
jarvis/hermes-docker/
├── Dockerfile                     FROM nousresearch/hermes-agent:${HERMES_VERSION}
├── docker-compose.yml             service, healthcheck, limits, loopback ports
├── .env.example                   every setting, documented
├── Makefile                       init / build / up / logs / shell / update / push
├── config/config.yaml.template    rendered to /opt/data/config.yaml on first boot
├── scripts/
│   ├── 00-render-config           s6 boot hook (runs before 01-hermes-setup)
│   └── load-image.sh              deploy a `docker save` tarball, no registry
├── update.sh                      pull → stop → backup → rebuild → up → health
└── versions.sh                    list release tags from Docker Hub
```

---

## Requirements

The deployment requires Docker Engine and `make`. Compose mode also requires
the `docker compose` plugin. Install Make with your package manager
(`apt-get install make`, `dnf install make`, `brew install make`).

Restic-backed remote backups require Restic **0.14.0 or newer** and a cron
daemon. Repository format v2, used by this setup, cannot be opened by older
Restic versions. When a Restic credentials file is configured, `make init`
checks that Restic and cron are installed. If either is missing on Debian or
Ubuntu, it runs `apt-get update` and installs the missing package(s) (`restic`
and/or `cron`), using `sudo` when needed. On Fedora or RHEL, install missing
packages manually with `sudo dnf install restic cronie`. `make init` also
updates Restic versions older than 0.14.0 to the current official release
using Restic's `self-update` command. Then verify the Restic version:

```bash
restic version
```

If the installed package does not include `self-update`, update to the current
official binary manually:

```bash
sudo restic self-update --output /usr/local/bin/restic
hash -r
restic version
```

The official `self-update` command verifies the release signature. If your
package build does not include `self-update`, install a current binary from the
[official Restic releases](https://github.com/restic/restic/releases). Ensure
`/usr/local/bin/restic` is the version used by both your shell and cron.

When `make init` bootstraps a new Restic repository or `make restore-restic`
completes a restore, the flow installs a ten-minute schedule in
`/etc/cron.d/hermes`. It enables `cron.service` or `crond.service` when systemd
manages the host; otherwise it starts the installed cron daemon directly.

---

## Quick start

```bash
make init          # creates .env, ./data, ./backups and generates the secrets
$EDITOR .env       # set OPENAI_BASE_URL, OPENAI_API_KEY, HERMES_MODEL
make check         # validates .env and docker-compose.yml
make up            # builds and starts
make logs          # follow the startup
make down          # stop
```

To run the published GitHub Container Registry image directly with Docker,
set `HERMES_IMAGE_REF` in `.env` and use the `prod` mode:

```bash
docker login ghcr.io
# In .env, set for example:
# HERMES_IMAGE_REF=ghcr.io/erikfva/jarvis:latest
make init prod
```

`make init prod` saves `HERMES_RUNTIME=prod` in `.env`, pulls and runs the
image without Compose, and preserves the configured Restic restore and backup
flow. The mode also applies to `make up`, `down`, `logs`, `shell`, and Restic
operations. Use `make init compose` to switch back to Compose mode.

Then:

| What | Where |
|---|---|
| OpenAI-compatible API + health | http://127.0.0.1:8642 |
| Webapp (browser UI) | http://127.0.0.1:9120 |

Both ports bind to `127.0.0.1` on the host, so from your laptop open a tunnel:

```bash
ssh -N -L 9120:127.0.0.1:9120 -L 8642:127.0.0.1:8642 user@your-vps
# then open http://localhost:9120
```

`make init` prints the generated Webapp password once — save it. Check the API:

```bash
curl http://127.0.0.1:8642/health                      # {"status": "ok", ...}
curl -H "Authorization: Bearer $API_SERVER_KEY" \
     http://127.0.0.1:8642/v1/models
```

### The minimum you must edit

```ini
OPENAI_BASE_URL=http://host.docker.internal:4000/v1   # your endpoint, with /v1
OPENAI_API_KEY=sk-...                                 # key for that endpoint
HERMES_MODEL=claude-opus                              # model name it expects
```

---

## How the configuration is applied

Everything lives in **one** host directory (`./data`, bind-mounted to
`/opt/data` — the single state directory):

```
data/
├── config.yaml     all Hermes configuration
├── .env            API keys and secrets (written by the official setup)
├── SOUL.md         agent identity
├── sessions/       conversation history (state.db, SQLite)
├── memories/  skills/  cron/  hooks/  logs/  profiles/
```

The image runs on s6-overlay. `/etc/cont-init.d/` scripts execute in
alphabetical order:

```
00-render-config         ← renders config.yaml from the template
01-hermes-setup          ← official: UID remap, ownership, seeding, migrations
016-inject-provider-key  ← writes the configured provider key into data/.env
017-setup-voice          ← installs/configures voice extras in persistent data
02-reconcile-profiles    ← official: gateway s6 slots
```

`00-render-config` substitutes `@@VARIABLE@@` placeholders with values from the
container environment (from your `.env` via Compose). Its rules:

| Situation | Behaviour |
|---|---|
| `config.yaml` missing | rendered from `config/config.yaml.template` |
| `config.yaml` present | **left completely untouched** — your edits are safe |
| `HERMES_FORCE_RENDER_CONFIG=1` | re-rendered, with a timestamped backup first |

Placeholders that resolve to an empty value have their whole line dropped, so
optional keys such as `public_url` disappear cleanly instead of becoming `""`.
The script never aborts the boot: it warns and lets the official setup continue.

### The API key value never lands in `config.yaml`

The template writes the *name* of the variable, not its value:

```yaml
model:
  default: "claude-opus"
  provider: custom
  base_url: "http://host.docker.internal:4000/v1"
  key_env: OPENAI_API_KEY      # name only — value bridged into data/.env by 016
```

`OPENAI_API_KEY` reaches the container as an environment variable via Compose.
It is not in `config.yaml`, not in the image (`.dockerignore` excludes `.env`),
and never appears in the logs. One deliberate exception: Hermes resolves
`key_env` against the data directory's own `.env` (the profile secret scope),
not the gateway process environment, so a second boot hook —
`016-inject-provider-key`, running after the official `01-hermes-setup` has
seeded `data/.env` — bridges the value into `/opt/data/.env` under the
`key_env` name, mode `0600`. An existing non-empty entry there (e.g. set by
the `setup` wizard) is left untouched unless
`HERMES_INJECT_PROVIDER_KEY_FORCE=1`. Overrides: `HERMES_KEY_SOURCE` (env var
holding the secret, default `OPENAI_API_KEY`) and `HERMES_PROVIDER_KEY_ENV`
(name to write, default: `model.key_env` from `config.yaml`).

### Voice support

The image includes `ffmpeg` and `curl`. On first boot, `017-setup-voice`
installs Hermes' `stt-whisper` and `edge-tts` extras together through Hermes'
package manager into the mounted `/opt/data` state directory. It checks the
active managed generation on later boots and reinstalls if that environment
was removed or is incomplete. The hook also applies these settings to existing
configs:

```yaml
stt: {enabled: true, provider: local, local: {model: small}, language: es}
tts: {provider: edge, edge: {voice: es-BO-MarceloNeural, speed: 1.0}}
voice: {auto_tts: true, auto_tts_mode: voice_only}
```

The first local Whisper use downloads the `small` model to Hermes' persistent
Hugging Face cache. Telegram voice messages are transcribed locally in Spanish;
with `voice_only`, Hermes sends an audio reply only to incoming voice messages.
The helper in `data/eju_tools/stt.py` is available for manual audio inspection.

### Why `base_url` is written literally

`OPENAI_BASE_URL` is honoured **only** by the `openai-api` provider; for any
other provider the endpoint must come from `model.base_url`. Since this project
targets arbitrary OpenAI-compatible servers (LiteLLM, vLLM, Ollama, …), the URL
is written explicitly into `config.yaml` and `HERMES_PROVIDER` defaults to
`custom`. See [Assumptions](#assumptions-and-verification) below.

### Apply changes from `.env`

After editing model settings or provider credentials in the host `.env`, run:

```bash
make configure
```

This rebuilds the wrapper image, recreates the container, re-renders
`data/config.yaml` from the template, and overwrites the matching provider key
in `data/.env`. The existing config gets a timestamped backup; an existing
provider-key entry gets a backup before replacement. Use this
when changing `OPENAI_BASE_URL`, `HERMES_MODEL`, `HERMES_PROVIDER`,
`HERMES_MODEL_CONTEXT_LENGTH`, or `OPENAI_API_KEY`. The command applies all
current `.env` values, so the stored provider key follows the host value.

For a config-only re-render that preserves the provider key already in
`data/.env`, use `make render`.

### To re-render on purpose

```bash
sed -i 's/^HERMES_FORCE_RENDER_CONFIG=.*/HERMES_FORCE_RENDER_CONFIG=1/' .env
make up                      # or: make render
sed -i 's/^HERMES_FORCE_RENDER_CONFIG=.*/HERMES_FORCE_RENDER_CONFIG=/' .env
```

Afterwards a `config.yaml.bak.<UTC timestamp>` sits next to the file (Hermes
itself moves it into `data/backups/config/` on the next boot).

---

## Upgrading

The base image is pinned by `HERMES_VERSION` in `.env` — a full release tag, not
`latest`:

```bash
make versions              # list available releases, newest first
make update                # update to the pinned version
./update.sh --to v1.1.4    # bump .env and update in one go
```

`update.sh` runs a fixed sequence, in this order for a reason:

1. `docker pull` the official base image for the pinned tag
2. stop the gateway — never touch data while it runs
3. back up `./data` to `backups/` (keeps the 5 newest); aborts if it fails
4. rebuild `FROM` the freshly pulled base
5. start
6. poll `/health` and report

If anything fails after step 2, an exit trap brings the **previous** version back
up automatically, so an upgrade never leaves the agent down.

Rolling back is the same command with an older tag — the data directory is
untouched (a new release may migrate `config.yaml`; Hermes keeps its own
timestamped backups under `data/backups/config/`).

To pin exactly, use a digest:

```dockerfile
FROM nousresearch/hermes-agent@sha256:<digest>
```

---

## Deploying the image

### Option A — build on the VPS (simplest)

```bash
git clone <your-repo> && cd hermes-docker
make init && $EDITOR .env
make up
```

### Option B — push a multi-arch image to a registry

GitHub Actions is the supported path for publishing the wrapper to GHCR.
Pull-request builds validate `linux/amd64` without registry login or publication.
Each trusted push to `main` publishes one multi-platform image under the
mutable `latest` tag for `linux/amd64` and `linux/arm64`. The workflow removes
superseded tagged package versions after publishing. It leaves untagged
platform manifests alone because the retained multi-platform `latest` image
may reference them. Pull-request builds never publish.

Configure the upstream base through the GitHub repository variable
`HERMES_VERSION`, read from the `HERMES_VERSION=` line of `.env.example`
(the single source of truth for the pin; the workflow fails loudly if the line
is missing). The workflow adds source, commit
revision, and upstream base metadata to the image. It publishes no per-commit
or release tags; `latest` moves with each trusted push to `main`.

The package is derived as `ghcr.io/<owner>/<repository>` in lowercase. The
current package is public, so Docker can pull it without a registry login. If
visibility changes to private, authenticate the VPS separately:

```bash
echo "$GHCR_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin
docker pull ghcr.io/<owner>/<repository>:latest
```

Do not put the registry token in `.env`, the project image, or repository
secrets used by pull requests. Package visibility and pull credentials are
operator deployment concerns. The workflow summary records the current image
digest, but old tagged versions are removed after publication, so `latest` is
the only retained pull tag.

Manual publishing remains available under a separate image reference and tag:

```bash
# .env
REGISTRY_NAMESPACE=youruser        # Docker Hub
# REGISTRY=ghcr.io/youruser        # or GHCR
HERMES_IMAGE_TAG=manual-v1.1.3

docker login
make push                          # linux/amd64,linux/arm64 → manual-v1.1.3
```

`make push` refuses tags matching `vX.Y.Z`; use an explicit manual tag for
manual publication.

To pull a published wrapper by tag on the VPS, set:

```bash
HERMES_IMAGE_REF=ghcr.io/erikfva/jarvis:latest
```

Then run `make up`; it pulls the selected image reference and skips the local
build. Plain `make init` uses Compose and the local image; `make init prod`
uses this reference directly for first start and existing-snapshot restore.
The workflow summary reports a digest for the current publication. Since old
tagged versions are pruned, that digest is useful for identifying the current
image, but does not guarantee that older images remain pullable for rollback.

For standalone prod mode, set `HERMES_IMAGE_REF` to the GHCR `latest` tag and
run `make init prod`. The image must be accessible to Docker (log in
to GHCR first if the package is private).

The upstream `HERMES_VERSION` remains independent of all wrapper tag settings
and is used only for rebuilding the wrapper locally.

Standalone Docker deployment does not require Compose:

```bash
docker run -d --name hermes \
  --restart unless-stopped \
  --env-file .env \
  -p 127.0.0.1:8642:8642 \
  -p 127.0.0.1:9120:9120 \
  -v /opt/data:/opt/data \
  ghcr.io/yourname/jarvis:v1.1.3
```

After pulling, record the wrapper source commit, wrapper tag or digest, and
upstream `HERMES_VERSION` together for recovery.

### Option C — `docker save` / `docker load` with scp (no registry)

For a VPS that cannot pull from a registry:

```bash
make save                                        # dist/hermes-agent-v1.1.3.tar.gz
scp dist/hermes-agent-v1.1.3.tar.gz user@vps:/tmp/
ssh user@vps 'cd hermes-docker && make load FILE=/tmp/hermes-agent-v1.1.3.tar.gz'
ssh user@vps 'cd hermes-docker && docker compose up -d'
```

`make save` compresses with `gzip -1`: the layer is already compressed, so a
higher level costs a lot of CPU for little gain.

In all three options the `.env` file is excluded from the image by
`.dockerignore` — it is never baked in.

---

## VPS deployment

```bash
# 1. Install Docker (Debian/Ubuntu)
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker "$USER" && newgrp docker

# 2. Get the project onto the machine
git clone <your-repo> /opt/hermes-docker && cd /opt/hermes-docker
make init

# 3. Point the data directory at persistent storage
#    HERMES_DATA_DIR=/srv/hermes-data

# 4. Configure and start
$EDITOR .env
make check && make up
```

**Size**: 1 GB RAM / 1 core is the minimum, 2–4 GB / 2 cores recommended;
browser tools want at least 2 GB and `shm_size: 1gb` (already set). Disk: 500 MB
minimum, 2 GB+ comfortable.

The default `HERMES_DATA_DIR=./data` keeps state with the project. On a
dedicated data volume, set an absolute path and make sure it is owned by
`HERMES_UID`/`HERMES_GID`:

```bash
sudo mkdir -p /srv/hermes-data
sudo chown -R 10000:10000 /srv/hermes-data
stat -c '%u:%g' /srv/hermes-data     # must match HERMES_UID:HERMES_GID
```

### Reaching the Webapp safely

Keep the loopback binding and use SSH port-forwarding (see
[Quick start](#quick-start)). If you need a public hostname, put a reverse proxy
or tunnel in front and set `WEBAPP_PUBLIC_URL` to that HTTPS URL — it is what the
sign-in redirect is validated against:

```ini
WEBAPP_PUBLIC_URL=https://hermes.example.com
```

A Cloudflare Tunnel Compose sketch lives in the
[official docs](https://hermesagent.com/docs/user-guide/docker).

### Backups

`make backup` snapshots `./data` to `backups/`. That one directory is the entire
state — sessions, memories, skills, configuration — so a plain restore is enough:

```bash
tar -xzf backups/hermes-data-20261211T120000Z.tar.gz -C ./data
```

For encrypted remote backups, install Restic and cron as described in
[Requirements](#requirements), then create `.env.restic` from
[`.env.restic.example`](.env.restic.example). Set the S3-compatible repository,
Restic password, access keys, region, and backend options for your provider.
Keep the file owned by the user running the scripts and mode `0600`:

```bash
cp .env.restic.example .env.restic
sudo chown root:root .env.restic
sudo chmod 0600 .env.restic
sudoedit .env.restic
```

When `.env.restic` is present, `make init` checks the repository. On an empty
repository it starts Hermes, makes the first encrypted snapshot, and installs
the ten-minute backup schedule. If Hermes snapshots already exist, it restores
the latest one. Use `make backup-restic` for a manual snapshot,
`make restore-restic` to restore the latest snapshot, and `make prune-restic`
to apply retention. The restore command also installs the cron schedule and
applies retention after the gateway is healthy. `/root/hermes-backup.env` is
the default fallback when `.env.restic` is absent; set `RESTIC_ENV_FILE` to use
another protected config path. Run these `make` commands as the deployment
user; they use `sudo` for the Restic and cron steps that need root access.

---

## Security notes

The defaults are chosen to be safe on an internet-facing host. Read these before
changing them.

- **Ports are bound to `127.0.0.1`.** `HERMES_BIND_ADDR` is the one switch that
  changes this. The API server gives full access to the agent's toolset,
  **including terminal commands**, so exposing it is equivalent to handing over
  a shell on the host.
- **Auth is mandatory when published.** A non-loopback bind fails closed without
  an auth provider. `API_SERVER_KEY` (≥ 8 chars, 32 bytes recommended) gates
  every deployment, loopback included. The Webapp uses
  `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` / `_PASSWORD` / `_SECRET`; without them
  it refuses to serve. `make init` generates all of them.
- **Never run two gateway containers against the same `HERMES_DATA_DIR`.** The
  session and memory stores are not concurrency-safe. For a second agent, create
  a profile inside the one container instead, or use a separate data directory.
- **No Docker socket, no `privileged`.** Mounting `/var/run/docker.sock` grants
  host root through the daemon. If you add it, understand that first.
- **Secrets**: `.env` is gitignored and excluded from the image. Keep it mode
  `600` and the data directory `700` (`make init` does this).
- **Terminal escapes gracefully**: the entrypoint runs as root for s6, then
  drops to the `hermes` user (UID 10000, remapped from `HERMES_UID`/`PUID`) for
  every supervised service. The Dockerfile never overrides `ENTRYPOINT` or
  `USER` — doing so disables the supervisor and the zombie reaper.
- **Keep the installed version current.** Older releases had dashboard exposure
  issues; the deprecated dashboard (`HERMES_DASHBOARD=1`, port 9119) is not
  configured here at all — use the Webapp.

---

## Operations reference

```bash
make help          # all targets
make check         # validate .env + compose
make up / down     # start / stop
make logs          # follow logs
make ps            # status, including health
make health        # query /health from inside the container
make shell         # shell as the hermes user
make shell-root    # shell as root (debugging)
make setup         # interactive wizard (stops the gateway first)
make backup        # snapshot ./data
make backup-restic # encrypted remote snapshot (requires Restic config)
make restore-restic # restore the latest encrypted snapshot
make prune-restic  # apply remote snapshot retention
make versions      # available release tags
make update        # pull + rebuild + restart
make render        # re-render config.yaml (keeps a backup)
make clean         # remove containers + images (data kept)
make distclean     # DESTRUCTIVE: also removes data and backups
```

### Stopping the server

```bash
make down
```

This stops and removes the container. Your state in `./data` (sessions,
memories, config) and the built image are preserved. Start it again with
`make up`.

| Command | Effect |
|---|---|
| `make down` | Stop and remove the container. Data and image preserved. **Use this for a normal stop.** |
| `make clean` | `make down`, plus remove the locally built images. Data preserved. |
| `make distclean` | Also remove the images and **delete `./data`, `backups/` and `dist/`**. Destructive and asks for confirmation — do not use it just to stop the server. |

Logs live in two places: `docker logs` (the gateway tees there) and
`data/logs/` (`agent.log`, `errors.log`, `container-boot.log`,
`gateways/<profile>/current`).

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Container exits immediately | Check `make logs`. Almost always a missing/empty `HERMES_MODEL` or `OPENAI_BASE_URL`, or a port already in use. |
| `unhealthy` but the container is up | The API server did not start — usually `API_SERVER_ENABLED=false` or a missing `API_SERVER_KEY`. |
| `Permission denied` on `./data` | `HERMES_UID`/`HERMES_GID` do not match the directory owner: `stat -c '%u:%g' ./data`. |
| Webapp serves a sign-in page for every route | Expected: that **is** the auth gate working. Set the password in `.env`. |
| Zombie processes | An overridden `entrypoint` removed the reaper. Don't override it. |
| Browser tools crash | `shm_size` too small; keep `1gb`, and give the container ≥ 2 GB. |
| Config changes ignored | `config.yaml` already exists — that is by design. Use `make render`. |
| Stuck gateway | `docker compose restart`. |

### Docker Desktop (macOS/Windows)

A bind mount crosses **virtiofs/9p**, where SQLite's WAL mode can silently
corrupt `state.db`. The project ships the workaround:

1. Set `HERMES_DB_JOURNAL_MODE=delete` in `.env` (keeps the bind mount), **or**
2. Switch to a named volume, which lives inside the Linux VM:
   set `hermes-data:/opt/data` as the service's only volume in
   `docker-compose.yml` (the volume is already declared at the bottom).

An existing WAL database is never converted live. To convert offline:

```bash
docker compose exec hermes python3 -c \
  "import sqlite3; print(sqlite3.connect('/opt/data/state.db').execute('PRAGMA journal_mode=DELETE').fetchone()[0])"
```

Then set `HERMES_DB_JOURNAL_MODE=delete` and recreate the container.

---

## Assumptions and verification

What was verified against the official documentation and the live image, and
what was not.

**Verified on the live `v1.1.3` image** (digest
`sha256:321d1f195d57…cac0545527`, pulled during the pin refresh):

- `/etc/cont-init.d` contains exactly `01-hermes-setup`,
  `015-supervise-perms` and `02-reconcile-profiles` upstream. `015-` only
  adjusts s6 supervise-directory permissions under `/run` (nothing in
  `/opt/data`), and lexical ordering runs the wrapper's hooks as
  `00-render-config → 01-hermes-setup → 015-supervise-perms →
  016-inject-provider-key → 017-setup-voice → 02-reconcile-profiles`, so every
  ordering invariant this project depends on still holds on the new pin.
- `/opt/hermes/bin/hermes` and `/opt/hermes/.venv/bin/python` exist at the
  paths the healthcheck and the voice hook probe.
- CLI surface used by this repo's scripts, confirmed via `--help` on the
  image: `hermes pm install --extra NAME` (repeatable), `hermes backup -o
  <path> --routines-paused`, `hermes import --force`, `hermes cron
  list --all` / `pause` / `resume`, `hermes config set` / `unset`, and
  top-level `hermes doctor` and `hermes sessions`.

**Verified in this environment** (docker 29.9.2; boot-level items verified
historically on image `v1.0.2` — re-run them after any pin bump):

- The image builds from `nousresearch/hermes-agent:${HERMES_VERSION}`.
- `00-render-config` runs **before** `01-hermes-setup`, confirmed from the boot
  log (`cont-init: info: running /etc/cont-init.d/00-render-config` precedes
  `01-hermes-setup`).
- Rendering is idempotent; a hand-written `config.yaml` is left untouched and
  survives the official setup, which appends its own keys below ours.
- `HERMES_FORCE_RENDER_CONFIG=1` re-renders and keeps a timestamped backup.
- `GET /health` returns `{"status": "ok", "platform": "hermes-agent", ...}`
  without auth; the healthcheck exits 0; `/v1/models` returns **401** without
  the bearer key and 200 with it.
- The gateway runs as the `hermes` user; the Webapp reports
  `auth_required: true` and serves the sign-in page (data routes return 401).
- The API key value never appears in `config.yaml`, the image or the logs; by
  design it is bridged into `/opt/data/.env` (mode `0600`) by
  `016-inject-provider-key` under the `key_env` name.
- Values containing `&`, `\`, `|` and `"` render byte-exact (the template is
  parsed with `awk` + `ENVIRON`, not `sed`/`envsubst`, so replacement text is
  never interpreted).
- `docker compose config` accepts the file; both ports resolve to
  `127.0.0.1`, `shm_size` to 1 GB and the limits to 4 GB / 2 CPUs.
- `versions.sh` lists real tags (16+ releases found, newest `v1.1.3` at the
  time of the last audit), each
  publishing `amd64` **and** `arm64`.

**Assumptions, with a fallback for each:**

1. **Provider auth against a real deployment has not been exercised here.**
   Current Hermes docs list `OPENAI_API_KEY` as valid for a custom
   OpenAI-compatible endpoint when paired with `OPENAI_BASE_URL`, scoped to that
   endpoint's exact origin. The remaining gap is live verification with this
   wrapper and a real endpoint, not whether Hermes documents this credential
   name. If authentication fails, use a name unique to your endpoint —
   ```
   .env:   HERMES_CUSTOM_API_KEY=sk-...
           HERMES_PROVIDER_KEY_ENV=HERMES_CUSTOM_API_KEY
           HERMES_KEY_SOURCE=HERMES_CUSTOM_API_KEY   # if that is where the secret lives
   template:   key_env: HERMES_CUSTOM_API_KEY
   ```
   (`016-inject-provider-key` then bridges the value into `data/.env` under
   the unique name; re-render `config.yaml` with `HERMES_FORCE_RENDER_CONFIG=1`
   after changing the template.)
   or set `HERMES_PROVIDER=openai-api`, the one provider that officially honours
   `OPENAI_BASE_URL` directly. Check with `make logs` (a 401 on the first
   request makes this obvious).

2. **`context_length: 131072` as the default.** Hermes resolves the context
   window from the endpoint's `/v1/models`, then falls back to family patterns.
   If your endpoint does not advertise one (Ollama with a custom `num_ctx`, a
   capped proxy), set `HERMES_MODEL_CONTEXT_LENGTH` to the real value — an
   over-large value can cause truncated requests rather than an error.

3. **Webapp auth variables kept their `HERMES_DASHBOARD_*` prefix.** The
   environment-variable reference documents basic auth under
   `HERMES_DASHBOARD_BASIC_AUTH_*` and notes the Webapp reads
   `webapp.public_url` rather than `HERMES_DASHBOARD_PUBLIC_URL`. The prefix
   looks vestigial but is current; the Webapp accepted it and reported
   `auth_providers: ["basic"]`. If it ever stops working, use
   `docker exec hermes hermes webapp password --username admin --password-stdin`.

4. **`GET /health` needs no auth.** It is documented as a cheap liveness probe
   separate from the authenticated `/health/detailed`, and was confirmed
   unauthenticated on the image verified above. If a future release closes it, the healthcheck
   will report `unhealthy` while the agent still works — replace the
   `healthcheck.test` in `docker-compose.yml` with a port check, or add the
   bearer header.

5. **Backup via `tar` on a live-stopped container.** The gateway is stopped
   before the snapshot, so `state.db` is not being written. Backing up while it
   runs can capture a torn WAL — `make backup` warns about this in its output.

**Not applicable here:** the Docker Desktop WAL warning describes macOS/Windows;
this project was exercised on Linux, where the default `wal` is correct.

---

## References

- Docker guide — https://hermesagent.com/docs/user-guide/docker
- Configuration — https://hermesagent.com/docs/user-guide/configuration
- Providers & custom endpoints — https://hermesagent.com/docs/integrations/providers
- API server — https://hermesagent.com/docs/user-guide/features/api-server
- Environment variables — https://hermesagent.com/docs/reference/environment-variables
- Security — https://hermesagent.com/docs/user-guide/security
- Webapp auth — https://hermesagent.com/docs/user-guide/features/webapp-auth
- Image tags — https://hub.docker.com/r/nousresearch/hermes-agent/tags

> Note: the docs moved from `hermes-agent.nousresearch.com` to
> `hermesagent.com`; the old URLs redirect.
