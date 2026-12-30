ARG OPENCLAW_VERSION=2026.12.24
ARG RELEASE_VERSION=2026.12.24_2

# Stage 1: Get Lagoon commons tools
FROM uselagoon/commons:26.12.3@sha256:bfc746b9452351ae8d6857a0c0f015d9066867bef8ae1325b60061763dda7c07 AS commons

# Stage 2: Build the runtime image from the official OpenClaw image
FROM ghcr.io/openclaw/openclaw:${OPENCLAW_VERSION}-browser

# Switch to root to perform setup and package installation
USER root

# Install Lagoon fix-permissions tool from commons
COPY --from=commons /bin/fix-permissions /bin/fix-permissions

ARG EXTRA_APT_PACKAGES=""
RUN apt-get update && apt-get install -y --no-install-recommends \
    tini \
    git \
    bash \
    curl \
    nano \
    vim-tiny \
    openssh-client \
    python3 \
    python3-pip \
    python3-venv \
    jq \
    procps \
    sqlite3 \
    $EXTRA_APT_PACKAGES \
    && rm -rf /var/lib/apt/lists/*

RUN ln -sf /bin/bash /bin/sh

RUN if ! getent group openclaw >/dev/null 2>&1; then \
      groupadd --gid 10000 openclaw; \
    fi && \
    if ! getent passwd openclaw >/dev/null 2>&1; then \
      useradd --uid 10000 --gid 0 --groups openclaw --home-dir /home --shell /bin/bash --no-create-home openclaw; \
    fi

RUN mkdir -p /lagoon/entrypoints /lagoon/bin /home
COPY .lagoon/entrypoints.sh /lagoon/entrypoints.sh
COPY .lagoon/bashrc /home/.bashrc
COPY .lagoon/profile /home/.profile
COPY .lagoon/amazeeai-bootstrap /lagoon/amazeeai-bootstrap
COPY .lagoon/amazeeai-skills /lagoon/amazeeai-skills
COPY .lagoon/polydock_claim.sh /lagoon/polydock_claim.sh
COPY .lagoon/polydock_post_deploy.sh /lagoon/polydock_post_deploy.sh
COPY .lagoon/fix-claw-permissions /bin/fix-claw-permissions

RUN chmod +x /bin/fix-permissions /bin/fix-claw-permissions /lagoon/entrypoints.sh /lagoon/polydock_claim.sh /lagoon/polydock_post_deploy.sh && \
    fix-permissions /home

# OpenClaw 2026.12.10+ refuses state/temp dirs below a group-writable directory
# that has no sticky bit. Keep g+w for Lagoon's uid 10000 / gid 0 model and add
# the sticky bit. The root of the volume mounted at /home/.openclaw needs the
# same bit, but that can only be set on the volume itself.
RUN chmod +t /home

COPY .lagoon/00-gateway-port-proxy.sh /lagoon/entrypoints/00-gateway-port-proxy.sh
COPY .lagoon/gateway-port-proxy.js /lagoon/gateway-port-proxy.js
COPY .lagoon/05-ssh-key.sh /lagoon/entrypoints/05-ssh-key.sh
COPY .lagoon/10-passwd.sh /lagoon/entrypoints/10-passwd.sh
COPY .lagoon/50-shell-config.sh /lagoon/entrypoints/50-shell-config.sh
COPY .lagoon/amazeeai-model-refresher.js /lagoon/amazeeai-model-refresher.js
COPY .lagoon/openclaw-patch.js /lagoon/openclaw-patch.js
COPY .lagoon/60-amazeeai-config.sh /lagoon/entrypoints/60-amazeeai-config.sh
COPY .lagoon/70-device-auto-approve.sh /lagoon/entrypoints/70-device-auto-approve.sh
COPY .lagoon/ssh_config /etc/ssh/ssh_config

# amazee.io MCP server plugin. Baked in but NOT wired up: 60-amazeeai-config.sh
# only adds it to plugins.load.paths when OPENCLAW_MCP_TOKEN is present, and the
# plugin itself registers no route without a token. Instances that never enable
# MCP carry ~20KB of dormant JS and nothing else.
COPY .lagoon/openclaw-mcp /lagoon/openclaw-mcp

RUN mkdir -p /home/.openclaw /home/.openclaw/npm \
    && fix-claw-permissions /home/.openclaw

ENV NODE_ENV=production \
    NODE_OPTIONS="--require /lagoon/openclaw-patch.js --max-old-space-size=3072" \
    HOME=/home \
    # Gateway listens here; the Lagoon service port 3000 is held by gateway-port-proxy.js.
    OPENCLAW_GATEWAY_PORT=3001 \
    OPENCLAW_NO_RESPAWN=1 \
    OPENCLAW_NO_AUTO_UPDATE=1 \
    XDG_DATA_HOME=/home/.openclaw/.local/share/ \
    PNPM_HOME=/home/.openclaw/.local/share/pnpm \
    npm_config_cache=/tmp/.npm \
    npm_config_prefix=/home/.openclaw/npm \
    NODE_COMPILE_CACHE=/tmp/openclaw-compile-cache \
    PATH="/home/.openclaw/bin:/home/.openclaw/npm/bin:/home/.openclaw/.local/share/pnpm:$PATH" \
    LAGOON=openclaw \
    TMPDIR=/tmp \
    TMP=/tmp \
    BASH_ENV=/home/.bashrc \
    ENV=/home/.profile

# Pre-install the default channel plugins at build time into an image-baked seed
# dir that lives OUTSIDE the runtime state volume (/home/.openclaw is a mounted
# persistent volume at runtime, so anything installed there during build is
# hidden). The entrypoint copies this seed onto the volume on boot, so instances
# get channel plugins without running `openclaw plugins install` (npm over the NFS
# volume) at runtime -- that install storm is what stalled rollouts. Plugin
# project dir names are a deterministic hash of the package name, so the seeded
# paths match exactly what the gateway looks for. We keep only the npm/ tree (the
# gateway rebuilds install records from a filesystem scan at startup) and drop the
# build-time state/config so no stale config is seeded.
ENV OPENCLAW_SEED_DIR=/lagoon/seed-openclaw
# Expose the runtime OpenClaw version to boot scripts: 60-amazeeai-config.sh gates
# legacy config keys (gateway.controlUi.dangerouslyDisableDeviceAuth) on it —
# 2026.7.2-beta.4+ migrates that key away and rejects it if re-added.
ARG OPENCLAW_VERSION
ENV OPENCLAW_RUNTIME_VERSION=${OPENCLAW_VERSION}
# brave-plugin is seeded (code on disk) but only ENABLED at boot when
# BRAVE_API_KEY is set on the environment -- see 60-amazeeai-config.sh.
ARG DEFAULT_PLUGINS="@openclaw/slack @openclaw/discord @openclaw/whatsapp @openclaw/msteams @openclaw/googlechat @openclaw/brave-plugin"
# `openclaw plugins install` takes ONE package per invocation, so loop. Refresh
# the registry first so version resolution against the fresh seed state dir works.
# set -e makes any plugin install failure fail the build, so a shipped image
# always has the complete default plugin set (no silent partial seed).
# This RUN executes as root with npm_config_cache=/tmp/.npm, so it bakes a
# root-owned npm/node cache into the image. At runtime the container is uid 10000
# and cannot write it, so installing a configured-but-not-seeded plugin (e.g. a
# user-enabled brave plugin) fails with EACCES and the gateway refuses to start.
# The final rm drops the build caches so npm/node recreate them as the runtime
# user on first use.
RUN set -eu; \
    export OPENCLAW_STATE_DIR="$OPENCLAW_SEED_DIR" HOME="$OPENCLAW_SEED_DIR"; \
    mkdir -p "$OPENCLAW_SEED_DIR"; \
    # Beta runtimes need the @beta plugin builds: the stable plugin releases
    # target the stable core's plugin/migration APIs (2026.7.1 plugins on a
    # beta.7 core fail startup state-migrations and channel module loading).
    case "$OPENCLAW_VERSION" in *-beta*) plugin_tag="@beta";; *) plugin_tag="";; esac; \
    openclaw plugins registry --refresh || true; \
    for pkg in $DEFAULT_PLUGINS; do \
      echo "[seed] installing ${pkg}${plugin_tag}"; \
      openclaw plugins install "${pkg}${plugin_tag}"; \
    done; \
    rm -rf "$OPENCLAW_SEED_DIR/state" "$OPENCLAW_SEED_DIR/logs" "$OPENCLAW_SEED_DIR"/*.json "$OPENCLAW_SEED_DIR"/*.json.bak*; \
    # a+rX must cover the seed dir ITSELF, not just npm/: the openclaw CLI runs
    # above with HOME=$OPENCLAW_SEED_DIR and chmods its state dir to 0700, which
    # made the whole seed invisible to the runtime uid 10000 — boot logged
    # "no baked plugin seed" and every fresh instance fell back to clawhub.
    chmod -R a+rX "$OPENCLAW_SEED_DIR"; \
    rm -rf /tmp/.npm /tmp/openclaw-compile-cache

RUN chown -R openclaw:openclaw /home/.openclaw && \
    fix-claw-permissions /home/.openclaw

WORKDIR /home/.openclaw
EXPOSE 3000
ENTRYPOINT ["/usr/bin/tini", "--", "/lagoon/entrypoints.sh"]
CMD ["openclaw", "gateway", "--bind", "lan"]
