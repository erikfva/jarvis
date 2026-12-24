# SPEC: Hermes Agent Backup and Recovery on an Ephemeral VPS

**Version:** 2.0
**Date:** 2026-12-23
**Status:** Ready for implementation; deployment validation remains required

## 1. Goal

The VPS may be deleted every two hours. After manually creating a replacement
VPS and installing Docker and Restic, one command must restore Hermes and start
it with its memories, conversations, skills, configuration, credentials, and
scheduled jobs.

Target data loss is about ten minutes when scheduled backups are succeeding.
A manual backup immediately before deletion can reduce the gap. Neither method
resumes a task that was in progress when the old VPS disappeared.

## 2. Scope

**In scope:** encrypted Hermes backups, restore, retention, and a ten-minute
backup schedule on the VPS, using this repository's existing Docker Compose
service and image wrapper.

**Out of scope:** CI/CD, changing the existing Dockerfile/Compose deployment,
automatic VPS provisioning, and resuming tasks that were in progress.

The recovery command assumes Docker, Docker Compose, Make, Restic, and cron are
installed and the operator has copied the repository and recovery secrets to
the new VPS. VPS provisioning remains manual.

## 3. Design

```text
Compose service `hermes` (host `${HERMES_DATA_DIR}` mounted at `/opt/data`)
  -> `hermes backup` (SQLite-safe archive)
  -> Restic (client-side encryption and snapshot history)
  -> private S3-compatible bucket
```

| Decision | Choice |
|---|---|
| Capture | Hermes `hermes backup`; never copy live SQLite database files |
| Encryption and history | Restic |
| Destination | Private Hugging Face Storage Bucket through its S3-compatible API |
| Compatibility | Any S3-compatible bucket with a verified Restic backend and lifecycle behavior |
| Frequency | Every 10 minutes, plus a manual run before VPS deletion |
| Image | Existing project wrapper built from `Dockerfile`, pinned by `HERMES_VERSION`; never `latest` |

The project Compose service is named `hermes`; its container name defaults to
`COMPOSE_PROJECT_NAME` (`hermes` by default). Scripts must address the Compose
service, not assume a fixed container name. `HERMES_DATA_DIR` comes from the
project-root `.env`, defaults to `./data`, and is mounted at `/opt/data`.
Relative values resolve from the Compose project directory. On a VPS it may be
set to an absolute host path such as `/root/.hermes`.
`HERMES_IMAGE` is the local wrapper image name (default `hermes-agent`), while
`HERMES_VERSION` is the pinned upstream Hermes release (default `v1.0.2` in the
current project). The wrapper must be built with `make build` before Compose
can run its one-off import command. Record the project Git commit along with
`HERMES_VERSION` so the wrapper hooks and template can be rebuilt from the same
project revision during recovery.

For a development environment using this Compose project, `make init` is also
the startup decision point when `.env.restic` (or the path in `RESTIC_ENV_FILE`)
is readable. If `.env.restic` is absent, the scripts support
`/root/hermes-backup.env` for VPS use. It first checks the configured Restic
repository. If a Hermes snapshot exists, it runs the normal restore path into
`HERMES_DATA_DIR`. If the repository is genuinely uninitialized, it initializes
Restic, completes the ordinary local `make init` setup, starts the Compose
service, waits for its health endpoint, and uploads the first snapshot. A
repository access error or a repository containing snapshots but no Hermes
snapshot is an error; neither is treated as an empty first run. A valid but
empty Restic repository is a first run. Without a readable
Restic environment file, `make init` keeps its existing local-only behavior.
This flow restores Hermes state into the configured data directory; the
development environment still needs a valid project `.env` (including its
Compose and provider settings) to run the service.

Hugging Face currently lists 100 GB private storage for free users and
organizations. Its S3 endpoint requires namespace-specific addressing and
client options. Test initialize, backup, list, restore, delete, and prune with
the exact Restic version and endpoint before relying on the bucket. Other
S3-compatible services are allowed when the same operations and provider
retention behavior have been tested. Track account limits and possible charges
for whichever service is selected. [Hugging Face storage limits](https://huggingface.co/docs/hub/main/storage-limits), [Hugging Face S3 compatibility](https://huggingface.co/docs/hub/storage-buckets-s3)

Review the pinned Hermes release's `hermes backup` exclusions before relying
on it. The archive excludes regenerable data and browser profile stores;
verify that the remaining archive has the memories, conversation history,
scheduled jobs, and credentials required for this recovery. Use
`hermes backup --routines-paused` so every runnable job in the archive is
paused before it reaches a replacement VPS. Alongside the archive, save the
IDs of jobs that were enabled before backup. Restore inspects all jobs before
the gateway starts, then restores only those saved enabled states; jobs that
were already paused remain paused. The deployment assumes the previous
ephemeral VPS is gone; Hermes cannot verify that through the bucket. In-flight
interactive tasks are not automatically resumed.
Hermes documents the archive as SQLite WAL-safe while the gateway is running.
The official Nous Research repository documents
that the archive contains scheduled jobs, `.env`, and `auth.json`, and that
`--routines-paused` pauses every runnable job in the restored archive. The
restore workflow re-enables only jobs recorded as enabled before backup, after
all import passes have finished and before starting the normal gateway.
[Official Hermes backup and import reference](https://github.com/NousResearch/hermes-agent/blob/main/website/docs/reference/cli-commands.md), [Hermes backup guide](https://github.com/NousResearch/hermes-agent/blob/main/website/docs/user-guide/backup-and-transfer.md)

Because the archive is a ZIP, measure Restic storage growth under the ten-minute
schedule with real unchanged and changing Hermes state before accepting the
free-tier capacity. Do not assume every backup ZIP will deduplicate efficiently.

## 4. Secrets

Keep the Compose and Restic settings in separate protected environment files,
with independent copies in a password manager:

- The project-root `.env` is the existing Compose configuration. It contains
  `HERMES_DATA_DIR`, `HERMES_VERSION`, `HERMES_IMAGE`,
  `COMPOSE_PROJECT_NAME`, provider settings, and deployment secrets. Keep it
  mode `0600`; `make init` enforces that mode. The Compose service passes this
  file to Hermes, so do not put Restic credentials in it.
- `.env.restic` contains only Restic repository and storage credentials for a
  development Compose workspace. Copy `.env.restic.example`, fill it in, set
  mode `0600` (also enforced by `make init`), and keep it out of version
  control. On a VPS, the equivalent file is `/root/hermes-backup.env`,
  root-owned with mode `0600`.

Every backup, restore, prune, and startup script must verify that its Restic
environment file is owned by the script's user and grants no group or other
permissions before sourcing it. Reject insecure files even when invoked
directly, outside `make init`.

Example `.env.restic` or `/root/hermes-backup.env`:

```bash
export RESTIC_REPOSITORY="s3:https://S3_ENDPOINT/BUCKET/hermes"
export RESTIC_PASSWORD="..."
export AWS_ACCESS_KEY_ID="..."
export AWS_SECRET_ACCESS_KEY="..."
# Hugging Face; define the backend options once for all Restic commands.
RESTIC_BACKEND_ARGS=(-o s3.region=us-east-1 -o s3.bucket-lookup=path)
```

Without the Restic password, the encrypted backups cannot be recovered. Do not
print secrets, enable shell tracing, or put secrets in the backup log. The
project `.env` must also be included as a separate Restic source so its values
are protected by the encrypted repository; retain the password-manager copy
for bootstrapping Compose on a replacement VPS.

## 5. Scripts

Requirements: root, Docker Compose, Make, Restic, `flock`, GNU `timeout`,
Python 3, and a running cron service. Scripts run from the repository root so Make loads and exports
`HERMES_DATA_DIR` from the project's `.env`. They must use the value for the
data path and must not hardcode it. The backup staging path must be outside
`HERMES_DATA_DIR`.

### 5.1 `scripts/backup-restic.sh`

The script must:

1. Use `set -euo pipefail` and `umask 077`; source `.env.restic` (or the
   configured `RESTIC_ENV_FILE`, defaulting to `/root/hermes-backup.env` when
   `.env.restic` is absent) without tracing. This file also defines the
   provider-specific Bash array `RESTIC_BACKEND_ARGS` once; the backup, restore,
   and prune scripts pass `"${RESTIC_BACKEND_ARGS[@]}"` to every Restic
   invocation. Run through a Make target so project `.env` values, including
   `HERMES_DATA_DIR`, are exported.
2. Acquire a nonblocking `flock` so scheduled and manual runs cannot overlap.
3. Create the Hermes archive with `docker compose exec -T hermes hermes backup --routines-paused`
   in a protected container temporary path, then copy it to a fixed host
   staging path outside `HERMES_DATA_DIR`, mode `0600`. The host staging
   directory must be mode `0700`. Address the `hermes` service; do not
   hardcode the container name.
4. Install cleanup traps **before** creating the archive. Remove both container
   and host temporary copies on success, script failure, or catchable
   interruption. A trap cannot run after abrupt VPS deletion or power loss.
5. Read the enabled job IDs from `${HERMES_DATA_DIR}/cron/jobs.json` before
   creating the archive and again after. Abort if the enabled ID set changed
   during archive creation. Save the stable IDs in
   `/root/hermes-restic-staging/active-cron-job-ids.txt` with mode `0600`.
   Run Restic on the archive, this state file, and the project-root `.env`,
   using tag and host `hermes`. Do not prune in this ten-minute backup job. Use the selected
   common `RESTIC_BACKEND_ARGS` on every command. For Hugging Face, define it
   as `(-o s3.region=us-east-1 -o s3.bucket-lookup=path)`. Set
   `--retry-lock 20m` on backups so a run waits for restore-time pruning to
   finish.
6. Record the UTC last-success time only after the backup command succeeds.
   Return nonzero on failure and log useful status without secret values.

Do not create the archive inside `/opt/data`; a failed cleanup must not leave
the plaintext archive in Hermes' live data directory. Keep the host staging
path fixed so Restic can address that same path with `restic dump` during
recovery. Retention starts with `--keep-last 30 --keep-daily 7`; review a
`forget --dry-run` before enabling deletion. If the selected provider retains
old object versions after Restic pruning, configure and test lifecycle cleanup
without expiring current repository objects. [Restic retention](https://restic.readthedocs.io/en/stable/060_forget.html)

### 5.2 `scripts/restore-restic.sh`

The script must stop on any failed repository, snapshot, archive, or import
check and must not start an empty Hermes instance. It runs from the project
root with a valid project `.env`, so `HERMES_DATA_DIR` resolves as it does for
the current Compose deployment. It must:

1. Load `/root/hermes-backup.env` and use `umask 077`. The old VPS state is an
   operator assumption; the script does not attempt to verify it.
2. Require the project-root `.env` copied from its independent password-manager
   backup so Compose can resolve `HERMES_DATA_DIR`, `HERMES_VERSION`, and other
   required values. Create `HERMES_DATA_DIR` and a separate mode `0700` restore
   staging directory. The Restic-encrypted copy of `.env` is a backup copy, not
   a bootstrap substitute for this prerequisite.
3. Select the latest snapshot with tag and host `hermes`, then extract the
   archived ZIP and `active-cron-job-ids.txt` with `restic dump` to the staging
   directory. Pass `"${RESTIC_BACKEND_ARGS[@]}"` to the snapshot selection and
   both dump commands. Keep both files mode `0600`.
4. Check ZIP integrity before import. Stop the Compose service and verify its
   container has stopped; if inspection or stop fails, exit before importing
   so a gateway cannot modify `HERMES_DATA_DIR` during recovery. Then run
   `hermes import --force` in a one-off container from the project wrapper
   image. Override the image entrypoint for this one-off command so s6 does
   not start the gateway; keep the normal Compose entrypoint unchanged. Ensure
   Hermes home is `/opt/data` and the mounted host path is `HERMES_DATA_DIR`.
   Check the import exit status and warnings. Do not use `--keep-host`, which
   can retain the replacement host's Hermes auth/configuration instead of
   restoring the backup's. Verify this invocation against the pinned image.
5. Handle the documented memory-provider retry case explicitly. On a new
   machine, Hermes may install a provider plugin on the first import and print
   a second-pass command even when the first import exits successfully. Capture
   output and run the exact second-pass form whenever the pinned Hermes release
   prints it (currently `hermes import --force -- <zipfile>` for the default
   profile). If the import fails without that instruction, stop. The second pass
   may start the gateway while loading the newly installed provider; all
   archived runnable jobs must already be paused by `--routines-paused`.
   Capture each one-off container, wait for it to exit, stop it gracefully if
   it remains running, and verify it has exited before cron preflight or normal
   gateway startup.
6. Before starting the gateway, run the read-only
   `hermes cron list --all` in a one-off container and verify the archived
   jobs are paused. Refuse to continue if the command fails or any job is
   active. Resume only the IDs in the saved enabled-job sidecar, then verify
   that the active job IDs match the saved list. If a resume command or state
   verification fails, pause every currently active restored job and verify
   that all jobs are paused before exiting. If rollback fails, report that
   cron state needs manual inspection before another restore attempt. This
   keeps jobs paused if the memory-provider second import starts a temporary
   gateway.
7. Start the wrapper image using the existing Compose service and restored
   `HERMES_DATA_DIR` mount, then remove the staged plaintext ZIP.
8. After the gateway is healthy, perform read-only checks with
   `docker compose exec -T hermes hermes cron list --all` and
   `docker compose exec -T hermes hermes sessions list`. `--all` includes
   disabled/paused scheduled jobs. The saved enabled/paused states are restored
   after this pre-start inspection. Install and enable the ten-minute cron
   entry, then run `prune-restic`; a prune failure is a warning and must not
   fail restore or disable cron. Write a secret-free recovery status record
   with the selected snapshot ID, timestamp, Restic restore result, import
   result, project Git commit, `HERMES_VERSION`, cron status, and prune result.
   Do not invoke an agent task for recovery verification: prompt instructions
   cannot enforce read-only behavior.

The `scripts/init-restic.sh` helper implements the `make init` repository check
and first-run versus restore decision. It must not print credentials or treat
an inaccessible repository as empty. The `scripts/install-backup-cron.sh`
helper installs the ten-minute schedule after both a successful first backup
and a successful restore. The scripts live in the repository's `scripts/`
directory. Add Makefile targets
`backup-restic`, `restore-restic`, and `prune-restic` so they run from the
project root with `.env` loaded. The restore target builds the wrapper image at
the configured `HERMES_VERSION` before the one-off import, starts the service
only after restore checks pass, installs the cron file after gateway checks,
then runs `prune-restic`. A prune failure is a warning and must not fail restore.

The script must never use `chmod 644` on the archive. If the Restic password is
wrong or repository access fails, it must exit before container startup. Use
the current wrapper image built from `Dockerfile` and the `HERMES_VERSION` in
the project `.env`; do not start the upstream image directly.

### 5.3 Schedule

Install the ten-minute backup schedule during first-time setup and on every
new VPS. Do not schedule pruning in cron: the VPS may not be running at a fixed
daily time. The successful restore target runs pruning after restore instead.
Use a root cron file such as `/etc/cron.d/hermes` (replace `/root/jarvis` with
the project checkout). Set an explicit PATH because cron's default PATH may
not include Restic or Make:

```cron
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/10 * * * * root cd /root/jarvis && make backup-restic >> /root/backup.log 2>&1
```

`prune-restic` must source `/root/hermes-backup.env`, pass the shared
`RESTIC_BACKEND_ARGS`, and run `restic --retry-lock 20m forget --tag hermes
--host hermes --keep-last 30 --keep-daily 7 --prune`. It must fail on any
error and log no secret values. The restore target invokes it after successful
import, service startup, gateway checks, and cron installation. A prune failure
must be reported as a warning while restore returns success and leaves cron
enabled. Restic pruning takes an exclusive
repository lock, so backup commands use `--retry-lock 20m`.

Verify that cron is enabled after reboot. Check `/root/backup.log`,
`/root/last-backup`, and `restic snapshots` to confirm operation. Run
`make backup-restic` manually before deleting the VPS. Do not use the existing
`make backup` target for this live schedule: it is a plain tar and does not
stop Hermes. `update.sh` stops Hermes before its own local tar backup, but that
upgrade snapshot is separate from the Restic schedule.

## 6. Procedures

### First setup on the current VPS

1. Set `HERMES_DATA_DIR` in the project-root `.env` to the host data path. The
   Compose service name is `hermes`; `COMPOSE_PROJECT_NAME` controls its
   container name. Keep the project `.env` mode `0600`. Record the project Git
   commit and configured `HERMES_VERSION` in the independent password-manager
   recovery note before the VPS can be lost.
2. Install Restic and cron, create the private bucket, and configure provider
   lifecycle rules if required. Store Restic credentials separately in
   `/root/hermes-backup.env`, mode `0600`.
3. Run `make build` for the pinned `HERMES_VERSION`. Source
   `/root/hermes-backup.env`, define `RESTIC_BACKEND_ARGS` for the selected
   provider, initialize Restic with those same arguments, then run
   `make backup-restic` and confirm a snapshot appears.
4. Install the ten-minute cron entry with the explicit PATH above and confirm
   a later snapshot appears. Pruning runs after a successful restore.
5. Validate restore on a separate VPS under the same assumption that only
   one instance is active. Do not test against a temporary data directory while
   the live Compose service is running: restore stops and starts that service
   with real credentials.

### Every new VPS

1. Provision a VPS and install Docker, Docker Compose, Make, Restic, and cron.
2. Restore the project checkout at the recorded Git commit, its project-root
   `.env`, and `/root/hermes-backup.env` from independent recovery copies; set
   restrictive file permissions. Keep Restic credentials out of the project
   `.env`. Do not run `make init` with a fresh generated `.env` for recovery.
3. Set `HERMES_DATA_DIR` in the project `.env` to the desired host directory.
   Run `make restore-restic`. It builds the pinned wrapper, verifies and
   restores the backup, then starts the Compose service.
4. Confirm restore installed and enabled the ten-minute `/etc/cron.d/hermes`
   backup entry with the explicit PATH above. Check the restore log for any
   prune warning.
5. Run `hermes cron list --all` and `hermes sessions list` through Compose.
   Confirm memories, conversations, and scheduled-job states are present. Jobs
   return to their saved enabled/paused states. An interrupted interactive run
   remains in session history and must be resumed manually if appropriate;
   Hermes does not safely continue it automatically. [Official Hermes CLI reference](https://github.com/NousResearch/hermes-agent/blob/main/website/docs/reference/cli-commands.md)
6. Confirm the backup status file is updated after the next successful backup.

## 7. Acceptance criteria

- [ ] The pinned image's backup and import behavior, archive exclusions, and
  any required second import pass are verified.
- [ ] Restic can initialize, back up, list, dump, restore, forget, and prune
  against the chosen bucket using its documented endpoint, region, and
  addressing options. The local Restic test used the configured Hugging Face
  Storage Bucket endpoint.
- [ ] A clean VPS restores a test memory, conversation history, skills,
  configuration, credentials, and scheduled jobs.
- [ ] The restored data directory is accessible to the configured
  `HERMES_UID`/`HERMES_GID`, and the recorded project commit and
  `HERMES_VERSION` rebuild the expected wrapper image.
- [ ] A real runnable scheduled job returns enabled and an already-paused job
  remains paused. Restore inspects all jobs before gateway startup and restores
  only the saved enabled IDs after all imports finish. The deployment assumes
  only one instance is active, and a failed restore or wrong Restic password
  never starts Hermes.
- [ ] The pinned Hermes CLI supports read-only `hermes cron list --all` and
  `hermes sessions list` recovery checks; no one-shot agent task is used.
- [ ] The import one-off uses the configured `HERMES_DATA_DIR` and does not
  start the gateway through the image supervisor.
- [ ] Script-detected archive/import failures and catchable interruptions
  remove temporary plaintext ZIP files; abrupt VPS loss cannot run cleanup
  traps.
- [ ] The ten-minute cron schedule creates snapshots and status records; a
  manual backup succeeds.
- [ ] A successful restore installs and enables the ten-minute cron entry
  before pruning; prune failure is reported as a warning and does not prevent
  scheduled backups or make the restore fail.
- [ ] The selected provider's lifecycle rules do not delete current Restic
  objects and eventually remove obsolete versions when the provider retains
  deleted objects.
- [ ] Restore time is measured on a clean replacement VPS.

## 8. Risks

| Risk | Mitigation |
|---|---|
| VPS fails before the next backup | Back up every 10 minutes and run a final manual backup when possible |
| Backups or requests exceed free allowances | Monitor size and provider usage; reduce retention only after review |
| Provider retains old object versions after Restic pruning | Configure and test lifecycle expiration for hidden versions |
| Hermes archive omits needed files | Review exclusions for the pinned version and test restoration |
| Backup fails without being noticed | Check cron logs, `/root/last-backup`, and Restic snapshots |
| Restic lock remains after VPS deletion | Inspect repository locks after confirming the old VPS is deleted and no writer is active. Run `restic unlock`; if a fresh lock remains, use `restic unlock --remove-all` only after confirming no other host can access the repository. Verify the exact flag with the installed Restic version. |
| Restic password is lost | Keep an independent copy in a password manager |

## 9. Validation record

**Run date:** 2026-12-23

| Check | Result | Limits |
|---|---|---|
| Hugging Face Storage Bucket Restic test using local test values from `.env` | Passed with Restic 0.19.1: initialized an isolated repository prefix, backed up synthetic data, listed and checked the snapshot, restored matching data, then forgot and pruned it. The isolated S3 objects were subsequently deleted and absence verified. | `.env` values were used for this local test only. Production scripts use `/root/hermes-backup.env` because Compose passes the project `.env` into Hermes. The configured base repository path was not initialized and was left untouched. This test does not validate lifecycle expiration or restore Hermes data from that base path. The tested endpoint was Hugging Face; the explicit region/path options still need testing in the scripted workflow. |
| Pinned Hermes wrapper build | Passed: `hermes-agent:v1.0.2` built from this repository's Dockerfile. | Build completed locally; no production service was started. |
| Hermes backup/import CLI | Passed with synthetic data in isolated Docker volumes: `hermes backup --routines-paused`, ZIP integrity check, and `hermes import --force` using an entrypoint override. | No real scheduled job was included, so pause-state behavior was not validated. No live sessions, external memory-provider files, OAuth login, or production data were tested. |
| Recovery workflow end to end | Not yet tested. | A clean VPS test must verify data ownership, a real scheduled job's saved state, OAuth `auth.json` restoration, memory-provider retry behavior if applicable, service startup, prune-at-restore behavior, and read-only cron/session listing checks. |
