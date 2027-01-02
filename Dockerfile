# =============================================================================
# Hermes Agent — deployment wrapper image
# =============================================================================
# Built on the OFFICIAL image. Nothing is reimplemented here: we only add a
# boot hook and a config template.
#
#   docker build --build-arg HERMES_VERSION=v1.1.3 -t hermes-agent:v1.1.3 .
#
# ENTRYPOINT and USER are deliberately NOT set. See the note below.
# =============================================================================

# Pin an exact release tag. Bumping HERMES_VERSION in .env and rebuilding is the
# whole upgrade path. Tags: https://hub.docker.com/r/nousresearch/hermes-agent/tags
# The default below is only a last-resort fallback: .env.example is the single
# source of truth for the pin, and the Makefile/CI read it from there.
ARG HERMES_VERSION=v1.1.3
FROM nousresearch/hermes-agent:${HERMES_VERSION}

ARG HERMES_VERSION
ARG OCI_SOURCE
ARG OCI_REVISION
ARG OCI_VERSION
ARG OCI_UPSTREAM_VERSION=${HERMES_VERSION}

LABEL org.opencontainers.image.title="hermes-agent-deploy" \
      org.opencontainers.image.description="Deployment wrapper for Nous Research Hermes Agent (config templating + boot hook)" \
      org.opencontainers.image.version="${OCI_VERSION:-manual}" \
      org.opencontainers.image.source="${OCI_SOURCE}" \
      org.opencontainers.image.revision="${OCI_REVISION}" \
      org.opencontainers.image.base.name="docker.io/nousresearch/hermes-agent:${HERMES_VERSION}" \
      org.opencontainers.image.base.version="${OCI_UPSTREAM_VERSION}" \
      org.hermes-agent.upstream-version="${OCI_UPSTREAM_VERSION}"

# -----------------------------------------------------------------------------
# DO NOT add `ENTRYPOINT`, `USER`, or `init: true` (in Compose).
#
#   ENTRYPOINT = docker/entrypoint-dispatch.sh -> s6-overlay /init as PID 1.
#   /init runs as root, runs /etc/cont-init.d/*, then drops privileges to the
#   `hermes` user (UID 10000) via s6-setuidgid for every supervised service.
#
#   Overriding the entrypoint removes the zombie reaper and the supervision
#   tree; the gateway is refused as root unless HERMES_ALLOW_ROOT_GATEWAY=1.
#   Extra packages, when needed, go in exactly like this:
#
#       USER root
#       RUN apt-get update && apt-get install -y --no-install-recommends <pkg> \
#        && rm -rf /var/lib/apt/lists/*
#
#   (USER root is already the image default for the build stage.)
# -----------------------------------------------------------------------------

# Audio support needs FFmpeg for Telegram audio conversion. Hermes' Python
# extras are installed at boot into /opt/data because Compose mounts that
# persistent directory over the image's /opt/data.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg curl \
 && rm -rf /var/lib/apt/lists/*

# Config template read by the boot hook. Kept outside /opt/hermes, which is
# root-owned and read-only to the runtime user.
COPY config/config.yaml.template /opt/hermes-templates/config.yaml.template

# Boot hook. cont-init.d runs in lexical order, so 00-* runs BEFORE the official
# 01-hermes-setup (UID remap, volume ownership, config seeding, migrations).
COPY scripts/00-render-config /etc/cont-init.d/00-render-config

# Provider-key bridge. The 016- prefix puts it AFTER the official
# 01-hermes-setup (which seeds /opt/data/.env only when it is absent, chowns
# it, and appends the generated API_SERVER_KEY) and BEFORE 02-reconcile-profiles
# starts the gateway. Creating .env earlier would suppress that seed.
# Source variable: HERMES_KEY_SOURCE (default OPENAI_API_KEY). Destination name:
# HERMES_PROVIDER_KEY_ENV, else model.key_env from config.yaml, else
# OPENAI_API_KEY.
COPY scripts/016-inject-provider-key /etc/cont-init.d/016-inject-provider-key

# Install and configure Hermes' voice extras after /opt/data is mounted and
# official setup has prepared it, before the gateway starts.
COPY scripts/017-setup-voice /etc/cont-init.d/017-setup-voice

RUN chmod 0755 /etc/cont-init.d/00-render-config \
 && chmod 0755 /etc/cont-init.d/016-inject-provider-key \
 && chmod 0755 /etc/cont-init.d/017-setup-voice \
 && chmod 0644 /opt/hermes-templates/config.yaml.template
