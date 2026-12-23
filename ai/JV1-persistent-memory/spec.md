# SPEC.md --- Hermes Agent Disaster Recovery and Backup

**Project:** Hermes Agent Backup & Recovery\
**Issue Type:** Epic\
**Status:** Draft --- Updated for Technical Validation\
**Priority:** High\
**Operator Environment:** Provider-agnostic development/administration workspace\
**Deployment Host:** Provider-agnostic VPS running standalone Docker container\
**Backup Destination:** Private, validated S3-compatible object storage\
**Backup Technology:** Restic\
**Document Version:** 1.3\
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
data. Restic will create consistent snapshots and upload them to private,
validated S3-compatible object storage. Hugging Face Storage Buckets may be
evaluated, but are not the only permitted provider. Backups must be encrypted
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
source. No CI/CD workflow is currently checked into this repository; adding
and validating that workflow is an implementation requirement before
production use with real user data.

Repository review on 2026-12-23 confirmed that `make push` can manually
publish the tagged image, but it is not a CI/CD workflow and does not provide
the production digest or standalone service configuration. The current
Compose file is the only checked-in runtime definition. Treat production
deployment identity, paths, and launch configuration as unknown until a
production deployment exists and these values are recorded from that host.

``` text
Development:
Provider-agnostic development workspace
└── docker-compose.yml → Hermes development container

Production:
CI/CD pipeline → published project image
└── standalone Docker container on any VPS provider
    └── persistent host data directory mounted at /opt/data
```

The development workspace may access a Docker daemon for development. Confirm
whether the active setup uses the socket below or another Docker context
before designing a helper-container workflow; this review does not establish
that the socket is mounted or usable:

``` text
/var/run/docker.sock
```

The development Compose service mounts the configured `HERMES_DATA_DIR` at
`/opt/data`. For the default project configuration, this is `./data`. Resolve
the absolute workspace path from `HERMES_DATA_DIR`; confirm how the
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

Before implementing backup automation, record a path-discovery procedure and
the observed result for each environment. Resolve relative bind paths against
the Compose project directory and inspect the actual container mount with
`docker inspect`; record the active Docker context/daemon and verify that the
backup runner sees the same source. For named volumes, record the volume name,
driver, Docker host, and mountpoint as reported by `docker volume inspect`;
do not assume the mountpoint is visible inside the operator workspace. On the
production VPS, identify the actual standalone mount and host source directly.
For each source, verify read access to all required paths, free space for
staging and restore, owner UID/GID, and resulting file permissions. If the
runner cannot access the source directly, use a documented secure transfer or
host-local process; do not infer access from the presence of a Docker socket.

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
-   Store snapshots in private, validated S3-compatible object storage.
-   Schedule automatic backups every six hours.
-   Configure snapshot retention and pruning.
-   Log backup outcomes and detect failures.
-   Document and test full restoration from a replacement workspace to a
    provider-agnostic Docker host.

### Out of Scope

-   Moving Hermes runtime storage to remote object storage.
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
-   Production image name, immutable digest, and release/version tag, emitted
    by CI/CD as a build artifact or release record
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
staging archive must be created with `umask 077` in a `0700` directory and
have mode `0600`. It must be outside the live data directory and Restic source
tree, must never be sent to shell logs or command output, and must be removed
by a cleanup trap after success or failure. Secrets must never be printed in
logs, command output, or diagnostic reports.

The local `make backup` and `update.sh` pre-upgrade snapshots are operational
rollback conveniences only. They are not encrypted, scheduled, off-host
disaster-recovery backups and must not count toward the RPO, retention, or
recovery acceptance criteria here. `make backup` currently writes a plaintext
tar archive; it must not be treated as secret-protected storage. The DR backup
and restore commands must be separate and clearly named and documented.

### Restore secret and configuration precedence

The restore runbook must preserve and state this precedence explicitly:

1. A restored `/opt/data/config.yaml` is authoritative. The `00-render-config`
   hook leaves an existing file untouched unless `HERMES_FORCE_RENDER_CONFIG=1`;
   restore must not set that force flag. If the file is absent, the pinned
   image's template render is a bootstrap fallback and must be recorded as
   such, not described as restoration of the original config.
2. A restored `/opt/data/.env` contains Hermes profile secrets and is part of
   the encrypted payload. The `016-inject-provider-key` hook normally leaves
   a non-empty provider key already in that file unchanged. Restore must keep
   `HERMES_INJECT_PROVIDER_KEY_FORCE` unset/empty unless an explicit key
   rotation is intended and documented. Verify the effective key variable
   name matches restored `config.yaml` `model.key_env`.
3. The production host environment file or secret manager supplies values
   passed to Docker at startup, such as the provider source key and API/auth
   environment variables. Its sanitized template is backed up with deployment
   files; actual values are restored from the encrypted payload or retrieved
   from each independent source named in the manifest. Do not assume the host
   environment and `/opt/data/.env` are interchangeable.
4. Before first restored startup, reconcile the host-provided values with the
   restored config and data `.env`; record any intentional rotation, then
   verify the hook logs show only variable names/status and never values.

The restore test must cover an existing non-empty provider key in restored
`/opt/data/.env`, an absent key, and an explicitly requested rotation, proving
which source wins in each case and that unrelated secrets are unchanged.

### Snapshot layout and recovery manifest

Every Restic snapshot must carry stable deployment and backup-type tags. Each
snapshot must contain a recovery manifest, the selected Hermes payload, and
deployment files in a documented logical layout. For example:

```text
snapshot root/
  manifest/recovery.yaml
  hermes/<selected native archive or full data capture>
  deployment/<versioned deployment files and sanitized templates>
```

The manifest must record backup timestamp, deployment ID, Hermes version and
immutable image reference (registry/name plus digest), payload format and
restore command, source host path or named-volume identity, container mount
target, required UID/GID, deployment file locations, and Restic snapshot ID.
It must identify each secret's recovery source without including secret
values: encrypted Hermes payload or named independent secret store. It must
reference the accepted exclusion register and identify the standalone
Docker startup/service configuration needed to recreate the container without
Compose. A sanitized `.env` template belongs in the deployment payload;
actual host-level secret values must exist only in the encrypted payload or
be retrieved from the named independent source.

## 6. Proposed Technical Architecture

``` text
CI/CD pipeline
  └── publishes image → standalone Hermes container on VPS
                           └── /opt/data bind-mounted to host storage
                                 └── Hermes-consistent backup input
                                       └── Restic + host scheduler
                                             └── encrypted snapshots
                                                   → private S3-compatible object storage
```

### Architecture principles

1.  Hermes continues reading and writing to its existing local
    `/opt/data` directory.
2.  Restic is responsible for snapshot creation, encryption, upload,
    retention, and restore.
3.  A validated S3-compatible provider is used as remote backup storage,
    not as live application storage. Hugging Face Storage Buckets are one
    candidate, not a requirement.
4.  Backup credentials and the Restic repository password must not exist
    only in the workspace being protected.
5.  Production backups must read the production VPS data directory. Run the
    backup process and scheduler on that VPS by default; the operator
    workspace's development bind mount or Docker daemon must not be assumed
    to expose production state.
6.  The implementation must verify the selected provider's endpoint,
    authentication, and S3-compatible API behavior before configuring Restic.

### Production data-use gate: remote storage details

The standalone production Hermes container may be started for deployment
validation and smoke testing before remote backup is ready, provided it is not
used with real production user data. Before real user data is stored or
production use begins, obtain and validate the remote-storage details. This
gate does not apply to the development Compose service. Record, without
recording secret values:

-   Private bucket name and the exact S3-compatible endpoint URL.
-   Region or location setting, if required by the bucket provider.
-   Authentication method, token scope, and the secure source from which the
    VPS backup process receives credentials.
-   Restic repository path/URI and any required S3 options, such as path-style
    addressing.
-   Provider limits or behavior that affect Restic operation, including
    multipart uploads, object size limits, and supported delete/list calls.

Before production use with real user data, verify from the VPS that the
credentials can access the intended private bucket and that the selected
Restic backend can initialize or open the repository and complete a small
encrypted test snapshot. Keep the Restic repository password in an independent
recovery location. Record this as a release/data-use gate; initial empty-data
startup and smoke testing may happen earlier.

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

The implementation must use one of the following safe approaches:

### Capture-method decision: validate both approaches

Do not select the recovery payload format from documentation alone. Before
production use with real user data, prototype and compare both safe approaches
below against the pinned Hermes image and discovered production data. Record
archive contents, excluded paths, database coverage, capture duration, restore
steps, and representative Restic upload size/deduplication. Then select one
canonical format only after its omissions and restore behavior have been
reviewed against the recovery requirements. Record that choice and accepted
exclusions in the recovery manifest. Do not silently fall back to the other
format if the canonical method fails; a fallback is allowed only if separately
documented, approved, and restore-tested with its own unambiguous payload
identification.

### Approach A: Hermes-native backup archive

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
browser-profile credential stores, symlinks, and device/socket entries. It
preserves specific durable media and citation cache paths. The implementation
must compare these exclusions with this spec's recovery scope and explicitly
accept them or choose Approach B. Do not claim
that the Hermes archive includes the entire data directory.

### Approach B: Graceful application shutdown and full filesystem capture

-   Stop Hermes gracefully.
-   Confirm that all Hermes processes using the data directory are stopped;
    do not rely on copying only `.db` files or on manually checkpointing a
    database with live users.
-   Copy the data.
-   Restart Hermes.
-   Ensure the application is restarted even if the backup operation
    fails.

The current repository's `make backup` target is a plain `tar` of
`HERMES_DATA_DIR`; it does not stop Hermes, check that Hermes is stopped, or
provide a consistency guarantee. Although `update.sh` has a stop-and-backup
workflow, invoking `make backup` directly while Hermes runs can capture
inconsistent SQLite state. The README's statement that the gateway is stopped
before a snapshot is true only for that calling workflow, not for the target
itself. Before this target may be used by any backup workflow, either make it
enforce a graceful stop/verify/capture/restart sequence or deprecate it and
make it refuse to run while Hermes is active. Never rely on a caller's
undocumented promise to stop Hermes. Raw copies of SQLite `.db` files while
any process can write to them are forbidden, including as fallback after a
native-backup error, exception, timeout, or partial archive. A consistency
failure must abort, return non-zero, retain earlier snapshots, and report the
failure without secret contents.

### Capture-method acceptance criteria

- Both approaches have been exercised against the pinned image and a
  representative data directory before choosing the production format.
- The native archive's actual included and excluded paths are compared with
  the discovered inventory; every omitted path has a documented restore
  impact and explicit acceptance.
- The stopped-filesystem method demonstrates graceful stop, confirmation that
  writers have exited, complete capture, and restart after both success and
  injected failure.
- A restore from each candidate is tested in an isolated destination, with
  SQLite integrity and expected application state checked.
- Capture duration and representative Restic storage/upload behavior are
  recorded to inform the choice.
- The production recovery manifest names the selected payload format and
  gives matching restore instructions.
- A test proves that native backup errors, timeouts, overlapping-backup exit
  status, or incomplete archives cannot trigger a raw live SQLite copy.
- `make backup` is either guarded by its own consistency enforcement or
  deprecated with a clear failure message; no documented story treats the
  current unguarded `tar` target as acceptable.

### Native archive restore contract

If the native archive is selected, the recovery runbook must use the pinned
image and the documented `hermes import <archive.zip>` command with the
archive mounted or copied to a protected restore path. Stop the gateway and
all other writers before import; verify from the pinned release how to run
the importer in a maintenance container while mounting the intended host data
directory at `/opt/data`. The manifest must identify the exact target host
path or named volume and immutable image digest. Do not import over an active
gateway. Document when `--force` is appropriate; do not use it to bypass an
unresolved target conflict. After import, verify the import exit status and
warnings, file ownership/modes, all discovered SQLite databases with
integrity checks, expected state and cron jobs, then perform a cold startup
and functional check. Before import, preserve the target (or use an empty
isolated restore destination); if import is incomplete or verification fails,
discard/restore that pre-import copy, correct the cause, and repeat. Never
continue production startup from a partial restore.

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
- Resolve and validate bind-mount paths against the actual Docker daemon and
context. If a named volume is used, inspect its name, driver, host, and
mountpoint and prove how the backup runner reads and restores it. - Check
permissions, UID/GID, and available staging/restore disk space. - Confirm how the host-side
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
- Bind-mount and named-volume paths, Docker context, permissions, UID/GID,
and runner visibility are recorded and validated for every environment in
scope.
- A checked-in CI/CD workflow builds and publishes the production image,
records its immutable digest with its source revision and version tag, and
makes that reference available to the recovery manifest.
- The standalone startup configuration uses the published immutable image
reference and the recorded data path without requiring Compose.

CI/CD is an implementation deliverable, not a future assumption: add a
repository workflow that builds and publishes the production image, records
the pushed image's immutable digest with its source revision and version tag,
and makes that reference available to the deployment/recovery manifest. The
workflow must not publish production secrets. Document the standalone
container startup configuration and verify it uses the published immutable
reference and the recorded data mount; Compose remains a development tool.

### STORY HERMES-BACKUP-2 --- Configure remote S3-compatible storage

**User story:**\
As the deployment owner, I want a private remote repository so that
encrypted snapshots survive operator-workspace or deployment-host loss.

**Tasks:** - Select and configure a private S3-compatible object-storage
provider. - Obtain the bucket name, exact endpoint, required region/location
and S3 options, and verify provider limits and supported operations. Hugging
Face Storage Buckets may be evaluated but are not mandatory. - Create a
dedicated access token with minimum required permissions and store its
delivery method securely. - Configure Restic on the VPS. - Initialize or
open the repository and upload a small encrypted test snapshot before
production use with real user data.

**Acceptance criteria:** - Before production use with real user data, Restic
can initialize or access the remote repository from the VPS and upload/list
a small encrypted test snapshot. Empty-data startup for deployment validation
and smoke testing is allowed before this check. - The bucket is private. - Credentials are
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
version. - Use Hermes' `hermes backup` archive where the pinned release
supports it and its exclusions meet the recovery requirements; otherwise
use an approved graceful-shutdown full-filesystem capture. - Include configuration,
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
from an independent secure location. - Restore the selected snapshot to the
expected filesystem layout. - Pull the recorded CI/CD image by immutable
digest (or rebuild from the documented source if unavailable) and start the
standalone Hermes container without Compose. - If the selected
payload is a Hermes backup archive, restore it with the documented
`hermes import` command and follow its gateway-stop requirements; if it is a
full filesystem capture, restore the data directory before starting Hermes.
- Restore to the exact host path or named volume recorded in the manifest.
- For a named-volume deployment, the runbook must create or identify the
  target volume, mount it at `/opt/data` for restore, and verify its restored
  contents and UID/GID before starting Hermes.
- Follow the manifest's standalone startup configuration and immutable image
reference.
- Restore each runtime secret from the encrypted snapshot or the independent
secret source named in the recovery manifest; apply correct file ownership
and permissions. - Verify `config.yaml`, SQLite integrity and state, cron
jobs, and a cold standalone-container startup. - Verify application state
and integrations.

**Acceptance criteria:** - A restore can be completed without access to
the original workspace filesystem. - Configuration, memories, sessions,
databases, and required deployment files are restored. - Hermes starts
successfully after restoration. - A basic functional verification
confirms that expected state is available. - The recovery procedure is
documented and reproducible.
Native-import restores must verify importer status and warnings, and roll
back to the pre-import copy or discard the isolated target if verification
fails.

### STORY HERMES-BACKUP-8 --- Validate recovery and operational readiness

**User story:**\
As the deployment owner, I want a tested recovery process so that I can
trust the backups when a real failure occurs.

**Tasks:** - Create a test snapshot. - Verify snapshot integrity. -
Restore from a replacement operator workspace onto a replacement Docker host
that cannot access the original workspace or production host. Use an
isolated host path or named volume. - Validate
ownership/UID/GID, restored secrets, `config.yaml`, SQLite integrity and
state, scheduled jobs, and cold standalone-container startup. - Record
recovery duration and missing dependencies. - Correct issues and repeat the
test.

**Acceptance criteria:** - At least one end-to-end restore test
succeeds on a replacement Docker host without relying on either original
filesystem. - The restored Hermes instance starts and can access its
expected data. - The test does not overwrite the production instance. -
Recovery steps, dependencies, measured recovery duration, and known
limitations are documented. The test verifies ownership and permissions,
secret precedence, SQLite integrity/state, cron state, and cold startup.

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
-   Compare interruption time and Restic storage/upload behavior for both
    capture candidates before selecting the canonical format.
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

-   S3-compatible bucket name.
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

  Object-storage API      Backup upload fails     Validate S3-compatible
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

## 14. Implementation Gates

The following values are not repository facts yet. Resolve and record them
as implementation gates before production use with real user data; they are
not permission to leave the recovery design unspecified:

1. Record the production host, actual data source (bind path or named volume),
   mount target, Docker context/daemon, UID/GID, and standalone service
   configuration using the discovery procedure in section 2.
2. Add the CI/CD workflow and record the published immutable image digest,
   source revision, version tag, and registry access/recovery procedure.
3. Select one private S3-compatible provider and record/test its endpoint,
   region/options, auth scope, supported operations, limits, and Restic
   repository configuration before the section 6 data-use gate.
4. Record an independent recovery location and retrieval procedure for the
   Restic password and every remote-storage credential; record separately
   where each host-level Hermes secret is restored from.
5. Select a VPS-native scheduler supported by the actual host and verify
   six-hour UTC operation, reboot catch-up or retry behavior, locking, and
   status persistence. A systemd timer is the reference option; an equivalent
   host scheduler is acceptable if it meets the same criteria.
6. Measure the end-to-end restore duration on a replacement Docker host and
   record the measured RTO. The deployment owner must record an acceptable
   RTO target and confirm the measured procedure meets it before operational
   readiness is declared.
7. Initial backups include the complete data directory subject only to
   explicitly reviewed format exclusions; do not exclude logs, caches, or
   other paths merely to reduce storage before the inventory and restore
   impact have been reviewed.

## 15. Definition of Done

The Epic is complete when:

-   [ ] Backup source paths and permissions are validated.
-   [ ] The runbook supports restoring either the recorded bind-mount path or
    a Docker named volume at `/opt/data`, including ownership verification.
-   [ ] A private S3-compatible object-storage provider is configured and
    validated with the selected Restic backend.
-   [ ] S3 bucket details and Restic access are verified from the VPS before
    production use with real user data. Empty-data deployment validation may
    happen before this gate.
-   [ ] A checked-in CI/CD workflow builds and publishes the production image
    and records the immutable digest, source revision, and version tag.
-   [ ] The standalone startup configuration uses that immutable image
    reference and is documented and verified on a VPS without Compose.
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
-   [ ] A full restore from a replacement operator workspace onto a replacement
    Docker host succeeds without access to the original workspace or VPS.
-   [ ] The restore procedure matches the selected payload format (`hermes
    import` for a Hermes archive, or documented filesystem restore for a full
    data-directory capture).
-   [ ] Recovery documentation is complete.
-   [ ] Secrets are stored independently of the operator workspace and are not
    exposed in logs or source control.

------------------------------------------------------------------------

## 16. Implementation Notes

This specification describes the target behavior and architecture. It
does not assume that any S3-compatible provider has already been
validated with the selected Restic backend.

The first implementation milestone must validate the filesystem path and
remote-storage compatibility before automation is introduced.

The initial backup should favor completeness over aggressive storage
optimization. Hermes' native backup command has documented exclusions; review
them against the recovery requirements before adopting that format. For a full
filesystem capture, exclusions can be added later after the contents of
`cache/`, `scratch/`, and other potentially user-relevant directories have
been reviewed.
