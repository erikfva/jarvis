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
`hermes backup --routines-paused` so restored jobs arrive paused while jobs on
the current VPS continue running. Hermes documents the archive as SQLite
WAL-safe while the gateway is running. [Hermes backup and import](https://hermesagent.com/docs/reference/cli-commands)

Because the archive is a ZIP, measure Restic storage growth under the ten-minute
schedule with real unchanged and changing Hermes state before accepting the
free-tier capacity. Do not assume every backup ZIP will deduplicate efficiently.

## 4. Secrets

Keep two protected environment files with an independent copy in a password
manager:

- The project-root `.env` is the existing Compose configuration. It contains
  `HERMES_DATA_DIR`, `HERMES_VERSION`, `HERMES_IMAGE`,
  `COMPOSE_PROJECT_NAME`, provider settings, and deployment secrets. Keep it
  mode `0600`. The Compose service passes this file to Hermes, so do not put
  Restic credentials in it.
- `/root/hermes-backup.env` contains only Restic repository and storage
  credentials. Keep it root-owned, mode `0600`, and source it only in the host
  backup/restore scripts.

Example `/root/hermes-backup.env`:

```bash
export RESTIC_REPOSITORY="s3:https://S3_ENDPOINT/BUCKET/hermes"
export RESTIC_PASSWORD="..."
export AWS_ACCESS_KEY_ID="..."
export AWS_SECRET_ACCESS_KEY="..."
```

Without the Restic password, the encrypted backups cannot be recovered. Do not
print secrets, enable shell tracing, or put secrets in the backup log. The
project `.env` must also be included as a separate Restic source so its values
are protected by the encrypted repository; retain the password-manager copy
for bootstrapping Compose on a replacement VPS.

## 5. Scripts

Requirements: root, Docker Compose, Make, Restic, `flock`, and a running cron
service. Scripts run from the repository root so Make loads and exports
`HERMES_DATA_DIR` from the project's `.env`. They must use the value for the
data path and must not hardcode it. The backup staging path must be outside
`HERMES_DATA_DIR`.

### 5.1 `scripts/backup-restic.sh`

The script must:

1. Use `set -euo pipefail` and `umask 077`; source
   `/root/hermes-backup.env` without tracing. Run through a Make target so the
   project `.env` values, including `HERMES_DATA_DIR`, are exported.
2. Acquire a nonblocking `flock` so scheduled and manual runs cannot overlap.
3. Create the Hermes archive with `docker compose exec -T hermes hermes backup --routines-paused`
   in a protected container temporary path, then copy it to a fixed host
   staging path outside `HERMES_DATA_DIR`, mode `0600`. The host staging
   directory must be mode `0700`. Address the `hermes` service; do not
   hardcode the container name.
4. Install cleanup traps **before** creating the archive. Remove both container
   and host temporary copies on success, failure, or interruption.
5. Run Restic on both the archive and the project-root `.env`, using tag and
   host `hermes`. Only after a successful backup, apply the reviewed retention
   policy and prune.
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

1. Load `/root/hermes-backup.env`, use `umask 077`, and confirm the old VPS is
   no longer running Hermes.
2. Require the project-root `.env` copied from its independent password-manager
   backup so Compose can resolve `HERMES_DATA_DIR`, `HERMES_VERSION`, and other
   required values. Create `HERMES_DATA_DIR` and a separate mode `0700` restore
   staging directory. The Restic-encrypted copy of `.env` is a backup copy, not
   a bootstrap substitute for this prerequisite.
3. Select the latest snapshot with tag and host `hermes`, then extract the
   archived ZIP with `restic dump` to the staging directory. Keep the ZIP mode
   `0600`; never change it to world-readable.
4. Check ZIP integrity before import. Stop the Compose service, then run
   `hermes import --force` in a one-off container from the project wrapper
   image. Override the image entrypoint for this one-off command so s6 does
   not start the gateway; keep the normal Compose entrypoint unchanged. Ensure
   Hermes home is `/opt/data` and the mounted host path is `HERMES_DATA_DIR`.
   Check the import exit status and warnings. Do not use `--keep-host`, which
   can retain the replacement host's Hermes auth/configuration instead of
   restoring the backup's. Verify this invocation against the pinned image.
5. Handle the documented memory-provider retry case explicitly. On a new
   machine, Hermes may install a provider plugin on the first import and exit
   incomplete because that plugin's external files could not yet be restored.
   Retry only when the warning identifies those provider files and the newly
   installed plugin; use the exact second-pass command printed by the pinned
   Hermes version (currently `hermes import --force -- <zipfile>` for the
   default profile). Treat other warnings or failures as fatal. The second
   pass may initialize provider state; verify the gateway remains stopped
   before starting the normal Compose service.
6. Verify that restored scheduled jobs are paused before starting the gateway.
   The backup command uses `--routines-paused`, which Hermes supports directly
   on `hermes backup`; the running jobs on the old VPS are unaffected. Keep
   restored jobs paused until the operator reviews them.
7. Start the wrapper image using the existing Compose service and restored
   `HERMES_DATA_DIR` mount, then remove the staged plaintext ZIP.
8. Write a secret-free recovery status record with the selected snapshot ID,
   timestamp, Restic repository verification result, import result, project
   Git commit, and `HERMES_VERSION`. After the gateway is healthy, run one
   noninteractive Hermes recovery task using the pinned release's supported
   one-shot CLI. Give it the status record and ask it to report the recovered
   snapshot and backup time, verify visible sessions and paused cron jobs, and
   summarize any interrupted or unknown work for the operator. Do not pass
   Restic credentials to this task or allow it to change restored data.

The scripts live in the repository's `scripts/` directory. Add Makefile targets
`backup-restic` and `restore-restic` so they run from the project root with
`.env` loaded. The restore target builds the wrapper image at the configured
`HERMES_VERSION` before the one-off import and starts the service only after
restore checks pass.

The script must never use `chmod 644` on the archive. If the Restic password is
wrong or repository access fails, it must exit before container startup. Use
the current wrapper image built from `Dockerfile` and the `HERMES_VERSION` in
the project `.env`; do not start the upstream image directly.

### 5.3 Schedule

Install the schedule separately during first-time setup; the restore script
must not be the only place that installs it. Use a root cron entry such as
this `/etc/cron.d` entry (replace `/root/jarvis` with the project checkout):

```cron
*/10 * * * * root cd /root/jarvis && make backup-restic >> /root/backup.log 2>&1
```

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
3. Run `make build` for the pinned `HERMES_VERSION`, initialize Restic once,
   then run `make backup-restic` and confirm a snapshot appears.
4. Install the ten-minute cron entry and confirm a later snapshot appears.
5. Test a restore to a separate temporary directory before relying on this
   procedure for a real VPS replacement.

### Every new VPS

1. Provision a VPS and install Docker, Docker Compose, Make, Restic, and cron.
2. Restore the project checkout at the recorded Git commit, its project-root
   `.env`, and `/root/hermes-backup.env` from independent recovery copies; set
   restrictive file permissions. Keep Restic credentials out of the project
   `.env`. Do not run `make init` with a fresh generated `.env` for recovery.
3. Set `HERMES_DATA_DIR` in the project `.env` to the desired host directory.
   Run `make restore-restic`. It builds the pinned wrapper, verifies and
   restores the backup, then starts the Compose service.
4. Review restored jobs before allowing them to run. Confirm memories and
   conversations are present, inspect recent cron runs, and resume interrupted
   interactive work from its saved session if needed. In-flight tasks are not
   automatically resumed. [Hermes sessions](https://hermesagent.com/docs/user-guide/sessions), [Hermes cron](https://hermesagent.com/docs/user-guide/features/cron)
5. Confirm the backup status file is updated after the next successful backup.

## 7. Acceptance criteria

- [ ] The pinned image's backup and import behavior, archive exclusions, and
  any required second import pass are verified.
- [ ] Restic can initialize, back up, list, dump, restore, forget, and prune
  against the chosen bucket.
- [ ] A clean VPS restores a test memory, conversation history, skills,
  configuration, credentials, and scheduled jobs.
- [ ] The restored data directory is accessible to the configured
  `HERMES_UID`/`HERMES_GID`, and the recorded project commit and
  `HERMES_VERSION` rebuild the expected wrapper image.
- [ ] The backup archive stores scheduled jobs paused; restore keeps them
  paused until reviewed and never starts Hermes after a failed restore or
  wrong Restic password.
- [ ] The restore command runs a one-time Hermes recovery review after startup
  and reports the selected snapshot and any interrupted or unknown work.
- [ ] The import one-off uses the configured `HERMES_DATA_DIR` and does not
  start the gateway through the image supervisor.
- [ ] Script-detected archive/import failures and catchable interruptions
  remove temporary plaintext ZIP files; abrupt VPS loss cannot run cleanup
  traps.
- [ ] The ten-minute cron schedule creates snapshots and status records; a
  manual backup succeeds.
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
| Restic lock remains after VPS deletion | Run `restic unlock` only after confirming no backup process is active |
| Restic password is lost | Keep an independent copy in a password manager |

## 9. Validation record

**Run date:** 2026-12-23

| Check | Result | Limits |
|---|---|---|
| S3-compatible Restic test using values from the local `.env` | Passed with Restic 0.19.1: initialized an isolated repository prefix, backed up synthetic data, listed and checked the snapshot, restored matching data, then forgot and pruned it. The isolated S3 objects were subsequently deleted and absence verified. | The configured base repository path was not initialized and was left untouched. This test does not validate lifecycle expiration or restore Hermes data from that base path. |
| Pinned Hermes wrapper build | Passed: `hermes-agent:v1.0.2` built from this repository's Dockerfile. | Build completed locally; no production service was started. |
| Hermes backup/import CLI | Passed with synthetic data in isolated Docker volumes: `hermes backup --routines-paused`, ZIP integrity check, and `hermes import --force` using an entrypoint override. | No live sessions, real scheduled jobs, external memory-provider files, or production data were tested. |
| Recovery workflow end to end | Not yet tested. | A clean VPS test must verify data ownership, actual scheduled-job pause state, memory-provider retry behavior if applicable, service startup, and the one-time recovery task. |
