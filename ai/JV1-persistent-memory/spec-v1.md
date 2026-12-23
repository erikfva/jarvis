# SPEC.md --- Hermes Agent Disaster Recovery and Backup

**Project:** Hermes Agent Backup & Recovery\
**Issue Type:** Epic\
**Status:** Draft --- Updated for Technical Validation\
**Priority:** High\
**Operator Environment:** Provider-agnostic development/administration workspace\
**Deployment Host:** Provider-agnostic VPS running standalone Docker container\
**Backup Destination:** Private Hugging Face Storage Bucket\
**Backup Technology:** Restic\
**Document Version:** 1.1\
**Date:** 2026-12-23

------------------------------------------------------------------------

## 1. Executive Summary

Implement an automated, encrypted, incremental backup and
disaster-recovery solution for Hermes Agent deployed as a standalone
Docker container on a provider-agnostic VPS. The operator workspace and
development environment are provider-agnostic and may run in Codespaces,
Google Cloud, an AWS VPS, CodeSandbox, or another suitable environment.
The intended production image will be built and published by a CI/CD
pipeline; production deployment must not depend on Docker Compose.

The solution must allow the operator to recover Hermes Agent and its
deployment configuration if the operator workspace or deployment host is
deleted, corrupted, or otherwise unavailable. Recovery may be performed
from any suitable replacement workspace onto a Docker host at any VPS provider.

Hermes must continue using its existing local filesystem for runtime
data. Restic will create consistent snapshots and upload them to a
private Hugging Face Storage Bucket. Backups must be encrypted
client-side before leaving the backup runner environment.

The implementation must include backup automation, retention management,
integrity checks, and a documented restoration procedure.

## 2. Background and Current Architecture

The current `docker-compose.yml` is for development in the operator
workspace. The intended production flow is CI/CD builds and publishes the
project image, then a standalone Docker container runs that image on a VPS
from any provider. Production deployment must not require Compose. The
production host and the operator workspace's Docker context are separate environments;
the development data path must not be assumed to be the production backup
source. No CI/CD workflow is currently checked into this repository; the
image pipeline is a future production prerequisite.

``` text
Development:
Provider-agnostic development workspace
└── docker-compose.yml → Hermes development container

Production:
CI/CD pipeline → published project image
└── standalone Docker container on any VPS provider
    └── persistent host data directory mounted at /opt/data
```

The development workspace is configured to access a Docker daemon for
development. Confirm whether the active setup uses the socket below or
another Docker context:

``` text
/var/run/docker.sock
```

The development Compose service mounts the configured `HERMES_DATA_DIR` at
`/opt/data`. For the default project configuration, this is `./data`. The
Resolve the absolute workspace path from `HERMES_DATA_DIR`; confirm how the
development Docker daemon resolves it before using it from a helper container.
Production uses the persistent host directory configured for the standalone
container; its location is determined on each deployment host and is not
assumed to be this workspace path:

  ---------------------------------------------------------------------------------------
  Host path                         Container path    Mount type        Access
  --------------------------------- ----------------- ----------------- -----------------
  Resolved `HERMES_DATA_DIR` (default `./data`)  `/opt/data`  Bind mount  Read/write

  ---------------------------------------------------------------------------------------

The Docker daemon resolves the host-side bind-mount path. A Docker socket or
remote context does not, by itself, guarantee that this path is directly
accessible from the development workspace container. Validate the development
path mapping. For production backups, run the backup process on the VPS or
provide an explicitly secured connection to that host's data directory. This
does not constrain which provider supplies the deployment host.

## 3. Business Goal

Protect the operational state and user data of Hermes Agent from loss
caused by operator-workspace or deployment-host failure.

### Expected outcomes

-   Use a replacement operator workspace and restore
    Hermes Agent onto a Docker host without relying on the original
    workspace or deployment-host filesystem.
-   Preserve configuration, credentials, memories, sessions, databases,
    scheduled jobs, and relevant application data.
-   Minimize data loss through scheduled backups.
-   Avoid exposing credentials or unencrypted backup data to external
    storage.
-   Provide a repeatable and testable recovery procedure.
-   Support manual recovery when a free-tier VPS expires and shuts down;
    the operator manually provisions a replacement VPS and restores Hermes.

## 4. Scope

### In Scope

-   Back up the Hermes data directory mounted at `/opt/data`.
-   Back up deployment and configuration files required to recreate the
    environment.
-   Create consistent backups of SQLite databases, including databases
    using WAL mode.
-   Encrypt backups locally with Restic.
-   Store snapshots in a private Hugging Face Storage Bucket.
-   Schedule automatic backups every six hours.
-   Configure snapshot retention and pruning.
-   Log backup outcomes and detect failures.
-   Document and test full restoration from a replacement workspace to a
    provider-agnostic Docker host.

### Out of Scope

-   Moving Hermes runtime storage to Hugging Face.
-   Mounting a remote bucket as the live `/opt/data` directory.
-   Changing Hermes application behavior or its database schema.
-   Automatically recreating or deleting operator workspaces.
-   Automatically restarting or replacing a VPS after its free period expires.
-   Backing up external services or data that is not stored in the
    identified deployment, unless separately specified.
-   Guaranteeing recovery of data that was never successfully backed up.

## 5. Data Inventory and Backup Requirements

The initial backup policy should include the complete Hermes data
directory. Exclusions must not be introduced until the contents and
purpose of each directory have been reviewed.

Known important paths include:

  -----------------------------------------------------------------------
  Path                                Purpose / Data
  ----------------------------------- -----------------------------------
  `/opt/data/config.yaml`             Hermes configuration

  `/opt/data/.env`                    Environment variables and secrets

  `/opt/data/SOUL.md`                 Agent instructions/personality

  `/opt/data/memories/`               Persistent agent memories

  `/opt/data/state.db`                Canonical session metadata and message history (SQLite)

  `/opt/data/sessions/`               Legacy gateway routing mirror and saved/exported session files; not the canonical session store

  `/opt/data/kanban.db`               Kanban state (include if present)

  `/opt/data/response_store.db`       Response storage (include if present)

  `/opt/data/cron/`                   Scheduled jobs and execution state

  `/opt/data/pairing/`                Pairing and connection state

  `/opt/data/plugins/`                Installed plugins

  `/opt/data/plugin-data/`            Plugin-specific data

  `/opt/data/skills/`                 Skills and related files

  `/opt/data/environments/`           Agent environments

  `/opt/data/installs/`               Installed components

  `/opt/data/cache/`                  Potentially user-relevant
                                      artifacts; review before exclusion

  `/opt/data/.curator_backups/`       Internal backup blobs

  `/opt/data/backups/`                Existing backup data

  `/opt/data/logs/`                   Diagnostic logs
  -----------------------------------------------------------------------

Other discovered SQLite databases include:

-   `/opt/data/cron/executions.db`
-   `/opt/data/.cache/Microsoft/DeveloperTools/.onnxruntime/onnxruntime.db`

These deployment observations are not a complete or stable upstream database
inventory. The [official sessions documentation](https://hermesagent.com/docs/user-guide/sessions)
identifies `state.db` as the canonical store and `sessions/sessions.json` as a
legacy routing mirror. Record the image version, discovery method, and whether each path
exists at implementation time. In particular, `runs_idempotency.db`,
`cron/executions.db`, and the ONNX Runtime database are not identified in the
current official Hermes backup documentation. Include discovered databases in
the selected backup method unless their exclusion is explicitly reviewed.

The [official Docker data-volume inventory](https://hermesagent.com/docs/user-guide/docker)
also includes `/opt/data/home/` (tool subprocess home), `hooks/`, and `skins/`,
among other user-managed state.
Back up the complete data directory unless the implementation documents and
approves a specific exclusion. See the Hermes Docker persistent-volume
documentation.

Maintain an exclusion register for the selected backup format. For every
excluded path, directory, or database, record its exact location, why it is
excluded, whether it is regenerable, its restore impact, and who accepted the
loss. Review every exclusion declared by `hermes backup` or Restic against the
discovered `/opt/data` inventory. No exclusion may silently become part of the
recovery design; the register must be reviewed and accepted before that format
is approved as the recovery payload.

### Deployment files

The backup must also preserve the information needed to deploy the CI/CD-built
image as a standalone container on a new VPS. Include or identify, where
present:

-   `Dockerfile`
-   CI/CD workflow and image publishing configuration
-   Production image name, immutable digest, and release/version tag
-   Standalone container startup/service configuration and host mount paths
-   Production environment variable names and non-secret configuration
    templates (never expose secret values outside the encrypted backup)
-   A sanitized production `.env` template and a documented source for every
    actual secret required by standalone startup
-   Startup and maintenance scripts required on the VPS
-   The development `docker-compose.yml` and `Makefile` as development tools,
    not production runtime prerequisites

The deployment root and exact file locations must be identified during
implementation. Restoration must be possible from the published image and
documented standalone run configuration; a Compose file must not be required
to start production Hermes. Create a secret-recovery manifest that says, for
each deployment secret, whether its value is restored from the encrypted
Restic snapshot or retrieved independently from a secret manager. The Hermes
`/opt/data/.env` is part of the Hermes data payload; host-level Docker
environment secrets must have an explicit source too. A sanitized template
alone is not sufficient to start production.

**Security requirement:** Persisted remote backup data containing secrets
must exist only inside Restic-encrypted snapshots. Any temporary plaintext
staging archive must be access-restricted and deleted after the Restic
operation. Secrets must never be printed in logs, command output, or
diagnostic reports.

## 6. Proposed Technical Architecture

``` text
CI/CD pipeline
  └── publishes image → standalone Hermes container on VPS
                           └── /opt/data bind-mounted to host storage
                                 └── Hermes-consistent backup input
                                       └── Restic + host scheduler
                                             └── encrypted snapshots
                                                   → private Hugging Face bucket
```

### Architecture principles

1.  Hermes continues reading and writing to its existing local
    `/opt/data` directory.
2.  Restic is responsible for snapshot creation, encryption, upload,
    retention, and restore.
3.  Hugging Face is used as remote backup storage, not as live
    application storage.
4.  Backup credentials and the Restic repository password must not exist
    only in the workspace being protected.
5.  Production backups must read the production VPS data directory. Run the
    backup process and scheduler on that VPS by default; the operator
    workspace's development bind mount or Docker daemon must not be assumed
    to expose production state.
6.  The implementation must verify Hugging Face Storage Bucket endpoint
    and S3-compatible API requirements before configuring Restic.

### Initial production launch gate: S3 bucket details

Obtain and validate the remote-storage details before starting the standalone
production Hermes container for the first time, and repeat the validation when
the bucket, endpoint, Restic repository, or backup credentials change. This
gate does not apply to the development Compose service or require a new test
upload on ordinary restarts. Record, without recording secret values:

-   Private bucket name and the exact S3-compatible endpoint URL.
-   Region or location setting, if required by the bucket provider.
-   Authentication method, token scope, and the secure source from which the
    VPS backup process receives credentials.
-   Restic repository path/URI and any required S3 options, such as path-style
    addressing.
-   Provider limits or behavior that affect Restic operation, including
    multipart uploads, object size limits, and supported delete/list calls.

Before initial production launch, verify from the VPS that the credentials can
access the intended private bucket and that the selected Restic backend can
initialize or open the repository and complete a small encrypted test snapshot.
Keep the Restic repository password in an independent recovery location. Do
not start the production Hermes container until this storage configuration is
verified and the backup path is documented.

During disaster recovery, do not repeat the test upload before restoring. The
replacement VPS must first verify that it can authenticate to the existing
repository, list the selected snapshot, and read the required snapshot data.
Restore Hermes from that snapshot, then start the standalone container. A
host-side recovery step must do this before the gateway starts; Hermes cannot
restore its own `/opt/data` after starting without risking writes against data
being replaced. Before enabling the gateway, inspect restored scheduled jobs
and pause them until their overdue-run behavior is reviewed, unless the
operator explicitly approves the pinned release's catch-up behavior. Hermes
can run overdue recurring jobs after restart, and restored execution history
may not include runs since the last snapshot. A post-start check alone is too
late to prevent those jobs from running. After the gateway is ready, run a
one-time recovery review through a pinned-version-supported Hermes CLI or task
mechanism. That review checks restored session and cron state and reports work
requiring operator attention. It receives only sanitized recovery metadata,
never Restic credentials, and must not make destructive changes to restored
user or application data. Normal Hermes session logging is allowed.

For a first-ever production deployment with no Hermes snapshot, the host-side
step verifies the configured repository and the already completed encrypted
test snapshot, then permits normal Hermes startup. The post-start recovery
review is required only after restoring a Hermes snapshot.

### Backup execution location

For production, run Restic and the six-hour scheduler on the VPS alongside
the standalone Hermes container, with read access to its persistent data
directory. This allows backups to continue while the operator workspace is
stopped. If backups are instead initiated from that workspace, establish a secure, explicit
connection to the production VPS and validate path visibility and permissions.
The development Compose data directory is a separate source and does not
represent production data.

For development-only snapshots, either of these options is allowed:

-   **Option A:** Run Restic from the operator workspace container if the
    host-side source directory is directly accessible and readable.
-   **Option B:** Run Restic in a dedicated helper container launched
    through the shared Docker daemon. Mount the Hermes data directory
    read-only into the helper container.

Select the option only after validating path visibility, permissions,
and network access.

## 7. SQLite Consistency Requirements

Hermes uses SQLite databases with Write-Ahead Logging (WAL). A raw copy
of a `.db` file while the application is running may omit committed data
still present in the WAL file.

Routine six-hour backups use the Hermes-native archive as the primary
recovery payload. It captures persisted Hermes state without stopping the
gateway and uses SQLite's WAL-safe backup API. Use the stopped-filesystem
capture only as a documented fallback if validation shows that the native
archive omits state required by the recovery scope and the omission is not
accepted. Record the chosen format and the reason for any fallback before
production backup automation is approved.

### Primary: Hermes-native backup archive

-   Evaluate the version-pinned image's `hermes backup` command as the
    application-consistent capture step. The [official CLI documentation](https://hermesagent.com/docs/reference/cli-commands)
    says it uses SQLite's `backup()` API, is WAL-safe while Hermes is running, and
    returns non-zero for incomplete archives; exit status `2` indicates an
    overlapping backup.
-   Write the archive to a temporary location outside `/opt/data` and outside
    the Restic source tree to avoid recursively backing up the archive. The
    archive contains secrets before Restic reads it: create it in a directory
    accessible only to the backup account (directory mode `0700`, file mode
    `0600`, with `umask 077`), do not log its contents or enable shell tracing,
    and remove it with a cleanup trap after Restic succeeds or fails. Prefer
    encrypted temporary storage when available. Ensure the host Restic process
    can read this staging file, using a protected host staging directory or a
    secure container-to-host copy; do not make `/opt/data` broadly writable.
-   Upload the archive with Restic, or use another explicitly documented
    method that preserves a consistent Hermes archive remotely. Include the
    deployment files separately.
-   Verify which `hermes backup` options and exclusions exist in the pinned
    Hermes release before relying on this behavior.

Hermes' archive is not a byte-for-byte copy of `/opt/data`. Its documented
exclusions include SQLite WAL/SHM/journal sidecars (the database is backed up
through SQLite), checkpoint caches, some regenerable runtime/cache data,
browser-profile credential stores, symlinks, and device/socket entries. The
current official CLI documentation also lists root `portal-recovery/` and
`lost+found/` directories, root and profile-level `models/`, `runtimes/`, and
`node/` directories, and regenerable entries in root and profile-level
`cache/`. It preserves specific durable media and citation cache paths. These
patterns and exclusions can change between Hermes releases; record the pinned
image version and verify the actual archive contents and current documentation
before approving this format. In particular, explicitly check whether
`/opt/data/.cache/Microsoft/DeveloperTools/.onnxruntime/onnxruntime.db` is
included by the pinned release. The exclusion register must cover every
documented or observed omission, its restore impact, and explicit acceptance,
or the implementation must choose the stopped-filesystem alternative below.
Do not claim that the Hermes archive includes the entire data directory.

### Fallback: Graceful application shutdown and full filesystem capture

-   Stop Hermes gracefully.
-   Confirm that all Hermes processes using the data directory are stopped;
    do not rely on copying only `.db` files or on manually checkpointing a
    database with live users.
-   Copy the data.
-   Restart Hermes.
-   Ensure the application is restarted even if the backup operation
    fails.

Neither backup format preserves a running process's in-memory execution
state, so automatic continuation of an in-flight run is not a requirement of
this specification. After a VPS is lost, the operator must use restored
session history and job state to identify work interrupted after the last
successful snapshot, decide whether it is safe to resume, and restart or
reconcile that work. Persisted session history and scheduled jobs must be
restored and verified. The recovery procedure must explain these steps and
must not promise automatic resumption of an in-flight run.

The current repository's `make backup` target is a plain `tar` of
`HERMES_DATA_DIR` and does not itself stop Hermes. The README's `update.sh`
sequence does stop the gateway before invoking its backup step, but running
`make backup` directly does not. Do not treat the standalone Make target as a
consistent live backup unless the caller has stopped all writers. The README
also describes the tar snapshot as sufficient for a plain restore; that claim
must not be used to approve the production recovery format without checking
the complete data inventory and SQLite consistency. Never silently fall back
to copying only `.db` files while SQLite is active.

## 8. Jira Epic and Stories

### EPIC: HERMES-BACKUP --- Implement encrypted disaster recovery for Hermes Agent

**Description:**\
As the Hermes deployment owner, I want automated encrypted backups stored
outside both the operator workspace and the deployment host so I can restore the
agent and its data after either environment is lost.

**Epic acceptance criteria:**

-   A backup can be created and uploaded to the remote repository.
-   Backups are encrypted before upload.
-   All required application and deployment data is included.
-   SQLite data is backed up consistently.
-   Automatic backups run every six hours.
-   Retention and repository maintenance are configured.
-   A full restore from a replacement workspace onto a Docker host has been tested
    and documented.

------------------------------------------------------------------------

### STORY HERMES-BACKUP-1 --- Validate backup source access

**User story:**\
As the deployment owner, I want to verify how the backup process can
access the Hermes data directory so that the backup implementation uses
the correct execution environment.

**Tasks:** - Identify the production VPS data directory mounted at
`/opt/data` and confirm the proposed on-host backup process can read it.
- Check permissions and available disk space. - Confirm how the host-side
backup process will invoke Hermes' consistent backup command in the
standalone container and stage its archive outside the live data directory.
- Identify the CI/CD image reference and standalone deployment settings
needed for recovery. - Treat the operator workspace's Compose data path as development
data only.

**Acceptance criteria:** - The production source directory is accessible
to the selected on-host backup process. - The backup process can read all
required files without modifying the live data directory. - The production
image reference, standalone startup settings, source directory, and backup
file list are documented. - Development Compose data is not confused with
production state.

### STORY HERMES-BACKUP-2 --- Configure Hugging Face remote storage

**User story:**\
As the deployment owner, I want a private remote repository so that
encrypted snapshots survive operator-workspace or deployment-host loss.

**Tasks:** - Create or identify a private Hugging Face Storage Bucket. -
Obtain the bucket name, exact endpoint, required region/location and S3
options, and verify provider limits and supported operations. - Create a
dedicated access token with minimum required permissions and store its
delivery method securely. - Configure Restic on the VPS. - Initialize or
open the repository and upload a small encrypted test snapshot before the
first production Hermes startup.

**Acceptance criteria:** - Before first production Hermes startup, Restic
can initialize or access the remote repository from the VPS and upload/list
a small encrypted test snapshot. - The bucket is private. - Credentials are
supplied securely and are not hardcoded in scripts. - The endpoint, bucket,
required region/options, limits, and authentication method are documented
without exposing secret values.

### STORY HERMES-BACKUP-3 --- Implement consistent data snapshot

**User story:**\
As the deployment owner, I want all relevant Hermes data included in a
consistent snapshot so that recovery does not omit application state.

**Tasks:** - Inventory the complete `/opt/data` directory and compare it
with Hermes' current Docker and backup documentation. - Record all
SQLite databases found, their discovery method, and the pinned image
version. - Use Hermes' `hermes backup` archive as the primary payload and
verify its behavior and exclusions in the pinned release. If validation finds
required state that it omits and the omission is not accepted, use the
approved graceful-shutdown full-filesystem capture fallback. - Include configuration,
memories, sessions, plugins, skills, cron data, and other relevant
files. - Include deployment files required to rebuild the environment. -
Create and obtain approval for an exclusion register covering every
omitted path, directory, or database, including native Hermes archive
exclusions. - Initially exclude no potentially user-relevant directories.

**Acceptance criteria:** - All required SQLite databases are included
in a consistent form using the selected supported method. - WAL-related
committed data is preserved. - Every excluded path or database is recorded
with rationale and restore impact and explicitly accepted before the
selected format is approved. -
Configuration and user data are included. - Deployment files are
included. - Temporary files are cleaned up safely. - No secrets are
written to logs.

### STORY HERMES-BACKUP-4 --- Implement encrypted Restic backups

**User story:**\
As the deployment owner, I want backups encrypted and incremental so
that remote storage is secure and efficient.

**Tasks:** - Install or provide a pinned Restic version. - Configure the
Restic repository and password securely. - Implement backup commands and
required environment variables. - Configure tags identifying the
deployment and backup type. - Capture exit codes and useful operational
logs. - Ensure a temporary Hermes archive is created outside `/opt/data`
with directory/file modes `0700`/`0600`, no shell tracing or content logs,
and a cleanup trap that removes it on both success and failure.

**Acceptance criteria:** - Backup data is encrypted client-side. - A
second unchanged backup does not upload a full duplicate of all data. -
Backup failures return a non-zero status. - Logs contain timestamps,
status, and error details but no secrets. - The Restic repository can be
checked and snapshots listed.

### STORY HERMES-BACKUP-5 --- Schedule backups every six hours

**User story:**\
As the deployment owner, I want backups to run automatically every six
hours on the VPS so that protection continues when the operator workspace is stopped.

**Tasks:** - Configure a VPS-native scheduler, such as a systemd timer with
`Persistent=true` and a service using `Restart=on-failure`, or an equivalent
with catch-up after host reboot and transient-failure retry behavior. - Run
the backup process every six hours in UTC while the VPS is operational. -
Prevent overlapping runs with a lock. - Set explicit exit-code handling. -
Record UTC timestamps for last success and most recent failure.
- Provide a status command and an optional alert to a monitoring destination
independent of the VPS.

**Acceptance criteria:** - The VPS scheduler triggers backups every six
hours in UTC while running, independently of the operator workspace and its
network connection. - Concurrent executions are prevented. - Failures return
non-zero and do not invalidate earlier snapshots. - UTC last-success and
last-failure status can be inspected, and an external alert can optionally
report failures even if the VPS later becomes unavailable.

### STORY HERMES-BACKUP-6 --- Configure retention and repository maintenance

**User story:**\
As the deployment owner, I want old snapshots managed automatically so
that remote storage usage remains controlled.

**Proposed initial retention policy:** `restic forget --keep-daily 7
--keep-weekly 4 --keep-monthly 3`, followed by `restic prune`, scoped to the
dedicated deployment repository (or explicitly filtered to this deployment
if a repository is shared). Restic keeps the latest snapshot in each of the
last 7 days, 4 weeks, and 3 months that contain snapshots; periods can overlap,
so the distinct snapshot total is not necessarily 14. See the [Restic forget
documentation](https://restic.readthedocs.io/en/stable/060_forget.html).

**Tasks:** - Configure and document the exact `forget` flags, snapshot
scope/tags, and matching `--group-by` behavior used for backups. - Run
`forget --dry-run` and review the proposed removals before enabling deletion.
- Only run `forget` after a successful backup and confirmation that its new
snapshot ID appears in `restic snapshots`. - Run `prune` only after `forget`
succeeds; serialize backup and maintenance with the same lock, and run
pruning after the backup has fully completed. - Schedule repository integrity
checks (including data reads at an appropriate cadence) and document how to
change retention.

**Acceptance criteria:** - A reviewed dry run confirms the policy and
correct deployment scope. - Retention uses the documented Restic flags and
has the stated calendar-period semantics. - `forget` and `prune` run only
after a successful backup and snapshot verification. - Repository checks
can be run manually. - Retention and group/scope settings are configurable
and documented.

### STORY HERMES-BACKUP-7 --- Implement disaster recovery procedure

**User story:**\
As the deployment owner, I want to manually provision a replacement VPS and
restore Hermes from a replacement operator workspace after the original VPS
expires or becomes unavailable.

**Tasks:** - Document the manual steps to provision a provider-agnostic
replacement VPS and prepare its operator workspace. - Install or provide
Docker and Restic on the new VPS as required.
- Retrieve the Restic repository password and remote-storage credentials
from an independent secure location. Verify access to the existing repository
and selected snapshot, then restore it; do not require a new test upload during
recovery. - Restore the selected snapshot to the
expected filesystem layout. - Pull the recorded CI/CD image by immutable
digest (or rebuild from the documented source if unavailable). For the
primary Hermes archive, start the container in a way that permits `hermes
import` while the gateway is stopped; check the command's exit status and
warnings, since an incomplete import is not a successful restore. Use
`--keep-host` only when the recovery manifest explicitly calls for preserving
the new host's settings, because it changes which root-level configuration and
secret values come from the backup. If the approved fallback is a full
filesystem capture, restore the data directory before starting Hermes. Start
the standalone Hermes container without Compose.
- Restore each runtime secret from the encrypted snapshot or the independent
secret source named in the recovery manifest; apply correct file ownership
and permissions. - Verify `config.yaml`, SQLite integrity and state, cron
    jobs, and a cold standalone-container startup. Verify persisted session
    context and scheduled jobs, then demonstrate how an operator identifies,
    reviews, and restarts or reconciles interrupted work. Verify application
    state and integrations.

Before enabling the gateway, inspect restored cron jobs and their missed-run
settings, then pause them or explicitly approve the resulting catch-up actions.
After startup, inspect `hermes cron runs` for missed and `unknown` attempts.
For interrupted interactive work, identify the saved session and use the
pinned Hermes CLI's session-resume command to continue from its transcript;
this starts a new turn and does not replay the lost process's in-memory state.

If the first `hermes import` on the replacement host reports that memory
provider files were skipped because their plugin was not yet installed, follow
Hermes' documented recovery: allow the first pass to install the plugin, then
rerun the same import after the plugin is available. Treat recovery as
incomplete until the second pass and final verification succeed. Do not apply
this retry blindly to unrelated import warnings.

**Acceptance criteria:** - A restore can be completed without access to
the original workspace filesystem. - Configuration, memories, sessions,
databases, and required deployment files are restored. - Hermes starts
successfully after restoration. - A basic functional verification
confirms that expected state is available. - The recovery procedure is
documented and reproducible.

### STORY HERMES-BACKUP-8 --- Validate recovery and operational readiness

**User story:**\
As the deployment owner, I want a tested recovery process so that I can
trust the backups when a real failure occurs.

**Tasks:** - Create a test snapshot. - Verify snapshot integrity. -
Restore into a separate test directory on a Docker host or a new deployment
host. - Validate
ownership/UID/GID, restored secrets, `config.yaml`, SQLite integrity and
state, scheduled jobs, and cold standalone-container startup. - Record
recovery duration and missing dependencies. - Correct issues and repeat the
test.

**Acceptance criteria:** - At least one end-to-end restore test
succeeds. - The restored Hermes instance starts and can access its
expected data. - The test does not overwrite the production instance. -
Recovery steps, dependencies, and known limitations are documented.

## 9. Non-Functional Requirements

### Security

-   Use a private remote bucket.
-   Encrypt all backup contents client-side using Restic.
-   Keep the Restic password outside the protected operator workspace.
-   Use least-privilege access tokens.
-   Do not expose tokens or passwords in process logs, shell tracing,
    command output, or source control.
-   Restrict access to local secret files.
-   Document credential rotation and recovery.

### Reliability

-   A failed backup must not delete prior snapshots.
-   Prevent concurrent backup runs.
-   Use explicit exit-code handling.
-   Verify uploaded snapshots.
-   Preserve the last known good snapshot.
-   Provide an optional failure alert through a monitoring destination
    independent of the VPS; local logs/status remain the baseline.

### Performance

-   Use incremental backups.
-   Avoid unnecessary interruption of Hermes.
-   Prefer Hermes' documented `hermes backup` SQLite-safe capture when
    supported by the pinned image and its exclusions meet recovery needs.
-   Avoid unnecessary copying of large unchanged files.

### Portability

-   A replacement operator workspace must be able to retrieve and restore the backup onto a
    provider-agnostic Docker host.
-   Do not depend on the original workspace ID or either original filesystem.
-   Pin relevant tool and container versions where practical.

## 10. Recovery Objectives

  -----------------------------------------------------------------------
  Metric                  Initial target          Notes
  ----------------------- ----------------------- -----------------------
  Backup interval         6 hours                 Only while the VPS
                                                  scheduler is running

  Target RPO              Up to 6 hours           Depends on successful
                                                  scheduled execution

  RTO                     To be measured          Must be established
                                                  through restore testing

  Remote retention        7 daily, 4 weekly, 3    Initial proposal;
                          monthly                 adjust after storage
                                                  validation

  Encryption              Required                Client-side Restic
                                                  encryption
  -----------------------------------------------------------------------

The six-hour RPO is a target, not a guarantee. If the VPS free period expires,
the VPS shuts down, or it is otherwise unavailable before a scheduled backup,
changes since the last successful snapshot may be lost. No scheduled backups
run while no VPS is active. The operator manually provisions and initializes a
replacement VPS, then follows the restore procedure. Operator-workspace
availability does not affect the on-host schedule while the VPS is running.

## 11. Operational Commands and Procedures

The implementation should provide documented commands or scripts for:

-   `backup` --- create and upload a snapshot.
-   `snapshots` --- list available snapshots.
-   `check` --- verify repository integrity.
-   `restore` --- restore a selected snapshot to a specified
    destination.
-   `forget/prune` --- apply retention and reclaim repository storage.
-   `status` --- report the last successful backup and most recent
    failure.

Exact script names and command syntax will be determined during
implementation.

## 12. Configuration and Secrets

The following values must be configurable without modifying application
code:

-   Hugging Face bucket name.
-   S3-compatible endpoint.
-   Repository identifier.
-   Restic repository password.
-   Access credentials or token.
-   Backup interval.
-   Retention policy.
-   Source and deployment paths.
-   Logging level and location.

Secrets must be injected through a secure environment or
secret-management mechanism. They must not be committed to Git.

At least one independent recovery copy of the Restic password and
required remote-storage credentials must be maintained outside the
operator workspace.

## 13. Risks and Mitigations

  -----------------------------------------------------------------------
  Risk                    Impact                  Mitigation
  ----------------------- ----------------------- -----------------------
  Production data path is Backup cannot read      Validate the VPS data
  inaccessible to runner  source data             mount and grant the
                                                  on-host backup process
                                                  read access

  SQLite WAL data is      Inconsistent or         Use Hermes' supported
  omitted                 incomplete restore      WAL-safe backup command
                                                  or stop all writers before
                                                  full filesystem capture

  VPS is stopped or lost  Scheduled backup does   Keep the scheduler on the
                          not run                 VPS; explain that no new
                                                  snapshot can be made while
                                                  it is unavailable

  Restic password is lost Backups cannot be       Store recovery password
                          decrypted               independently and
                                                  securely

  Hugging Face API or     Backup upload fails     Validate S3-compatible
  storage behavior                                endpoint,
  differs from                                    authentication, and
  assumptions                                     limits before
                                                  implementation

  Important cache data is User artifacts may be   Initially back up the
  excluded                lost                    full data directory;
                                                  review exclusions later

  Backup silently fails   Recovery point becomes  Record status, exit
                          stale                   codes, and last
                                                  successful snapshot

  Remote credentials are  Unauthorized repository Least privilege, secret
  exposed                 access                  injection, and no
                                                  secret logging
  -----------------------------------------------------------------------

## 14. Open Questions / Decisions Required

1.  What standalone container startup mechanism and host data path will
    production use on the VPS?
2.  Which CI/CD image registry, tag, and immutable digest should be recorded
    for recovery?
3.  Which Hugging Face Storage Bucket endpoint and authentication method
    will be used?
4.  Where will the Restic password and remote-storage credentials be
    stored independently of the operator workspace?
5.  Which VPS scheduler and service manager will run backups independently
    of the operator workspace?
6.  What RTO is acceptable for a complete restore?
7.  Should logs and regenerable caches eventually be excluded to reduce
    storage usage?

## 15. Definition of Done

The Epic is complete when:

-   [ ] Backup source paths and permissions are validated.
-   [ ] A private Hugging Face Storage Bucket is configured.
-   [ ] S3 bucket details and Restic access are verified from the VPS before
    the first production Hermes container startup and whenever backup storage
    or credentials change; a small encrypted test snapshot is uploaded then.
-   [ ] CI/CD builds and publishes the production image, and the standalone
    container startup is documented and verified on a VPS.
-   [ ] Restic is initialized and client-side encryption is verified.
-   [ ] All required Hermes data and deployment files are included.
-   [ ] Every backup exclusion is listed, justified, and accepted with its
    restore impact recorded.
-   [ ] SQLite databases are backed up consistently.
-   [ ] Automatic six-hour scheduling works on the VPS independently of
    the operator workspace.
-   [ ] Retention and pruning are configured.
-   [ ] Backup status and failures can be inspected.
-   [ ] Cold-restore testing verifies UID/GID and permissions, secrets,
    `config.yaml`, SQLite data/integrity, scheduled jobs, and standalone
    production startup.
-   [ ] A full restore from a replacement operator workspace onto a Docker host succeeds.
-   [ ] The primary restore procedure uses `hermes import`, checks import
    status and warnings, and verifies persisted sessions and scheduled jobs.
-   [ ] Recovery verifies Restic repository access and restores the selected
    snapshot before the Hermes gateway starts, then writes only sanitized
    snapshot metadata to the recovery manifest.
-   [ ] After a restore, a one-time post-start Hermes review checks persisted
    session and cron state and reports interrupted work for operator review;
    it has no Restic credentials and makes no destructive changes to restored
    user or application data.
-   [ ] Restored scheduled jobs are inspected and paused before gateway start,
    unless the operator explicitly approves the pinned release's catch-up
    behavior. The restore test verifies how overdue recurring and one-shot
    jobs are handled and checks for `unknown` interrupted attempts.
-   [ ] If import reports missing memory-provider files because a plugin is
    not installed yet, the documented second import pass is completed and
    verified before recovery is marked successful.
-   [ ] Cron recovery testing covers overdue recurring jobs, one-shot jobs,
    and interrupted attempts, with the pinned release's catch-up settings
    recorded and unexpected duplicate side effects ruled out.
-   [ ] Any fallback to full filesystem capture is justified by a reviewed
    native-archive omission and has a documented restore procedure.
-   [ ] Recovery documentation explains that an in-progress job's live
    execution state is not preserved, and demonstrates operator-guided
    identification, review, and restart or reconciliation of interrupted work.
-   [ ] Recovery documentation is complete.
-   [ ] Secrets are stored independently of the operator workspace and are not
    exposed in logs or source control.

------------------------------------------------------------------------

## 16. Implementation Notes

This specification describes the target behavior and architecture. It
does not assume that Hugging Face Storage Buckets have already been
validated with the selected Restic backend.

The first implementation milestone must validate the filesystem path and
remote-storage compatibility before automation is introduced.

The initial backup should favor completeness over aggressive storage
optimization. Hermes' native backup command is the primary format, subject to
review of its documented exclusions against the recovery requirements and
verification against the pinned release. If a required omission is not
accepted, use the approved full-filesystem fallback. For a full filesystem
capture, exclusions can be added later after the contents of `cache/`,
`scratch/`, and other potentially user-relevant directories have been
reviewed.
