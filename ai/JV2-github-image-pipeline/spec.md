# SPEC: GitHub Actions Docker Image Pipeline

**Version:** 1.0  
**Date:** 2026-12-29  
**Status:** Implemented; GHCR publication and deployment validation remain pending

## 1. Goal

As the maintainer of the Hermes deployment wrapper, I want GitHub Actions to
build and publish the project image to GitHub Container Registry (GHCR), so a
replacement VPS can pull a known image without building it on that host.

Pull requests must validate the Docker build without publishing. Trusted
commits must publish a traceable multi-platform image that contains this
repository's Dockerfile changes, including its configuration template and
startup hooks.

## 2. Scope

**In scope:** GitHub Actions workflows for pull request build validation and
GHCR image publication; multi-platform builds; image tags and metadata;
least-privilege workflow permissions; separation of wrapper image tags from
the upstream Hermes build version; and documentation for pulling a published
image.

**Out of scope:** automatic VPS provisioning or deployment, restarting a live
Hermes service, changing Restic backup and recovery behavior, changing Hermes
runtime settings, and automatically updating the pinned upstream Hermes
release.

The production host may run a standalone Docker container and must not depend
on Docker Compose. Existing local commands (`make build`, `make push`,
`make save`, and `make load`) remain available for development and manual
delivery.

## 3. Design

```text
Pull request
  -> GitHub Actions builds linux/amd64 without registry push

Trusted default-branch push or versioned release tag
  -> GitHub Actions builds linux/amd64 + linux/arm64
  -> GHCR publishes traceable image tags and OCI metadata
  -> operator pulls a selected version or immutable digest on the VPS
```

| Decision | Choice |
|---|---|
| Workflow | GitHub Actions using Docker Buildx |
| Registry | GHCR, under the GitHub repository owner and repository name |
| Pull request | Build only; no image publication or registry write permission |
| Published platforms | `linux/amd64` and `linux/arm64` in one manifest build |
| Authentication | Repository-scoped `GITHUB_TOKEN`; no personal access token |
| Upstream Hermes release | `HERMES_VERSION` build argument, separate from wrapper release tags |
| Production deployment | Pull an immutable version tag or image digest; no automatic rollout |

### 3.1 Image identity and tags

The published image name is `ghcr.io/<owner>/<repository>`, normalized to the
lowercase form required by GHCR. It is the wrapper image built from this
repository, not the upstream `nousresearch/hermes-agent` image.

Use these tags:

| Event | Tags |
|---|---|
| Default-branch push | `latest` and `sha-<short-commit>` |
| Versioned Git release tag `vX.Y.Z` | `vX.Y.Z` and `sha-<short-commit>` |
| Pull request | No pushed tag or manifest |

Release tags are immutable in the release process. Before publishing a
versioned release, the workflow must verify that the tag is unused; if it
already exists, fail without changing it. The short-SHA tag is a traceability
alias; the published digest is the immutable image identity operators can
record for recovery.

The wrapper release tag and upstream Hermes version are different values. The
workflow must pass `HERMES_VERSION` as the Docker build argument for
`FROM nousresearch/hermes-agent:${HERMES_VERSION}`. Configure it through a
GitHub repository variable or a documented workflow default matching the
supported pinned release. Never read the developer's ignored `.env` in CI.
Record the upstream value as an OCI label or release metadata so a published
wrapper image can be reproduced from its source commit and base version.

The deployment image reference must keep those values separate. Introduce or
document a wrapper tag setting such as `HERMES_IMAGE_TAG`; do not pass a
wrapper release tag as the Dockerfile's `HERMES_VERSION` build argument. The
Compose and standalone deployment instructions must be able to select
`ghcr.io/<owner>/<repository>:vX.Y.Z` or a digest while retaining the correct
upstream base version for local rebuilds.

The existing `make push` command currently publishes `:$(HERMES_VERSION)` and
`:latest`. It must not silently overwrite a CI release tag or publish a
different image under a tag with a different meaning. Update its tag handling
to share the documented wrapper tag setting, or clearly scope manual pushes to
a separate image reference.

The default-branch image tag may move as commits land. Production recovery
instructions must use a versioned tag or digest, not `latest` or a moving
branch tag.

### 3.2 Workflow triggers

The pull request workflow runs for changes that can affect the image build,
including `Dockerfile`, `config/**`, `scripts/**`, `.dockerignore`, and the
workflow definition. It builds at least `linux/amd64`, does not log in to
GHCR, and does not push an image.

The publishing workflow runs on pushes to the repository's default branch and
on versioned release tags. Fork pull requests and other untrusted events must
never receive package-write permissions or publish an image. Workflow
permissions are scoped to the job that needs them: `contents: read` for the
build and `packages: write` only for trusted publishing.

## 4. Secrets and build context

The image build must not require provider, Restic, or runtime credentials.
Use the built-in `GITHUB_TOKEN` only for GHCR login and grant no package-write
permission to pull request jobs.

The existing `.dockerignore` is the authority for local build context
exclusions. Keep `.env` and `.env.*` excluded except for the committed
`.env.example`; exclude `data/`, `backups/`, `dist/`, and local/VCS files.
Review any future Dockerfile `COPY` instruction to ensure it cannot add
restored Hermes state, API keys, Restic credentials, or the Hugging Face model
cache to the image.

Do not upload `.env`, `data/`, `backups/`, local model caches, or runtime logs
as workflow artifacts or build cache content. Build cache may contain only
layers derived from the safe repository build context and base image.

## 5. Workflow requirements

### 5.1 Pull request build

The workflow must:

1. Check out the pull request commit without exposing write credentials.
2. Set up Buildx and build the wrapper image for `linux/amd64`.
3. Pass the configured `HERMES_VERSION` build argument.
4. Avoid registry login, `--push`, release creation, or deployment.
5. Fail the required build status when Dockerfile parsing or image building
   fails.

The pull request check validates that the image can be built. It does not
claim that the image runs correctly on a VPS or that voice providers work at
runtime.

### 5.2 Trusted image publication

The publishing workflow must:

1. Set up Buildx and authenticate to GHCR with the job's `GITHUB_TOKEN`.
2. Derive the lowercase package name, Git revision, and allowed tags from the
   trusted event metadata.
3. Build the Dockerfile with `HERMES_VERSION` and the target platforms
   `linux/amd64,linux/arm64` in a single Buildx invocation.
4. Push only the tags permitted for that event: `latest` and a short SHA for
   the default branch, or the version and short SHA for a release tag.
5. Add OCI source, revision, and version labels. Include the upstream
   `HERMES_VERSION` in metadata or a dedicated label.
6. Use GitHub Actions Buildx cache to reduce repeat builds without caching
   runtime state or secrets.
7. Report the resulting image tags and digest in the workflow summary without
   printing credentials.

Pin third-party GitHub Actions to reviewed immutable commit SHAs. Do not use a
pull request title, branch name, or other untrusted text directly in a shell
command. Limit workflow concurrency so two runs cannot race to publish the
same moving tag; do not cancel an in-progress release publication after it has
started pushing manifests.

### 5.3 Registry access

Document whether the GHCR package is public or private. For a private package,
document how the VPS authenticates for pulls without putting a registry token
in the image or project `.env`. The image reference and selected tag or digest
must be sufficient to identify the artifact; credentials remain an operator
deployment concern.

## 6. Procedures

### Pull request review

1. Open a pull request that changes an image input.
2. Confirm the build workflow runs and reports a successful `linux/amd64`
   image build.
3. Confirm the workflow did not publish an image and that no repository or
   runtime secrets were required.
4. Resolve any failed build before merging.

### Release and VPS pull

1. Confirm the wrapper release tag and configured upstream `HERMES_VERSION`.
2. Push a versioned Git tag in the documented release format.
3. Confirm the workflow publishes the version tag and short-SHA tag for both
   supported architectures and reports the image digest.
4. On the VPS, authenticate to GHCR if the package is private, then pull the
   selected version or digest.
5. Record the wrapper source commit, wrapper image tag/digest, and upstream
   `HERMES_VERSION` in the deployment/recovery notes.

### Default-branch build

Each trusted default-branch push publishes `latest` and a short-SHA tag. Use
`latest` for convenient development pulls only. Do not use it as the recorded
production recovery image because it changes on subsequent pushes.

## 7. Acceptance criteria

- [ ] Changes to the Docker build inputs trigger a pull request build.
- [ ] Pull request builds validate `linux/amd64`, pass `HERMES_VERSION`, do
  not push, and do not receive package-write permission.
- [ ] Default-branch pushes publish `latest` and `sha-<short-commit>` to GHCR.
- [ ] Versioned release tags publish an immutable version tag and
  `sha-<short-commit>` to GHCR; the workflow fails before pushing if the
  release tag already exists.
- [ ] Published images support `linux/amd64` and `linux/arm64` through one
  multi-platform manifest.
- [ ] The GHCR package path is derived from the GitHub repository and is
  normalized to lowercase.
- [ ] Only trusted publish jobs receive `packages: write`; all workflow jobs
  use the minimum permissions required.
- [ ] The build uses `GITHUB_TOKEN`, not a personal access token or a secret
  stored in the repository `.env`.
- [ ] `.env`, runtime data, backups, model caches, and credentials are not
  present in the image, workflow artifacts, or build cache.
- [ ] OCI metadata identifies source, commit revision, wrapper image version,
  and upstream `HERMES_VERSION`.
- [ ] The workflow summary reports tags and digest, and an operator can pull
  the image by immutable version tag or digest.
- [ ] Repository documentation explains package visibility, pull
  authentication, image tags, and VPS usage.
- [ ] Compose and standalone deployment instructions can select a published
  wrapper tag or digest independently of the upstream `HERMES_VERSION` build
  argument.
- [ ] `make push` cannot silently overwrite a CI-managed release tag with a
  different semantic meaning.
- [ ] Existing local build and manual publishing commands continue to work.
- [ ] A clean VPS can run the published wrapper image with its persistent
  `/opt/data` mount and without Docker Compose.

## 8. Risks

| Risk | Mitigation |
|---|---|
| Pull request code receives registry credentials | Keep PR jobs read-only and never log in to GHCR on pull request events |
| A mutable tag points at an unexpected build | Use a release tag or recorded image digest for production and recovery |
| Wrapper tag is confused with upstream Hermes version | Keep wrapper release tag separate; pass and record `HERMES_VERSION` independently |
| Multi-platform build publishes only one architecture | Build both platforms in one Buildx invocation and inspect the published manifest |
| GHCR package is private and VPS cannot pull it | Document package visibility and provision pull-only VPS authentication out of band |
| Build cache accidentally retains state or secrets | Exclude runtime paths from context and use no secret-bearing build arguments |
| Two workflows race while publishing a moving tag | Use workflow concurrency for the default-branch publishing group |
| Upstream base release is unavailable or incompatible | Keep `HERMES_VERSION` pinned and fail the build; update it through a reviewed change |

## 9. Validation record

**Run date:** 2026-12-30

| Check | Result | Limits |
|---|---|---|
| Workflow implementation | In place | PR validation and trusted publication workflows are present |
| Local Dockerfile syntax check | Passed | `docker build --check`; does not build or run the image |
| Compose configuration check | Passed | `docker compose config -q`; does not verify image availability |
| Pull request image build | Not run | Requires a pull-request-triggered GitHub Actions run |
| GHCR authentication and publication | Not run | Requires a trusted push/release and repository package permission |
| Multi-platform manifest pull | Not run | Must be verified after first publication |
| Standalone VPS deployment by version/digest | Not run | Requires a published image and a clean Docker host |
