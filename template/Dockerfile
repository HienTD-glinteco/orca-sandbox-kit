# Orca baked into a Docker Sandboxes template.
#
# The sandbox IS the boundary. Orca runs directly inside it -- no nested
# container. This image only adds what the base is missing.
#
# The base variant matters: `sbx run <agent>` must match the variant you extend.
# This extends claude-code, so run it with `claude`.
#
# What the base already provides, and what this must NOT re-add:
#   * a non-root `agent` user at uid 1000 with passwordless sudo
#   * tini as the entrypoint (so Orca's Xvfb children get reaped)
#   * node, npm, git, jq, curl, and Claude Code itself
#   * HTTP_PROXY / HTTPS_PROXY / NO_PROXY, managed by the sandbox
#
# The installer is the same file the kit ships, so a template build and a
# template-less kit install produce an identical runtime.
#
# Build from the REPO ROOT:
#   docker build -t <you>/orca-sandbox:v1 -f template/Dockerfile .
ARG BASE_TEMPLATE=docker/sandbox-templates:claude-code
FROM ${BASE_TEMPLATE}

ARG ORCA_VERSION=v1.4.187
# sha256 of the v1.4.187 orca-linux.AppImage. Bump both together, or set to
# `skip` to bypass (not recommended -- Orca has no headless --version, so the
# pinned tag plus this digest is the only audit trail you get).
ARG ORCA_SHA256=cf8fb8fccb5f573f0601f76a5e2bc69692752ac7ae9381fd2ac9947a4e27f075

# Coding agents Orca can launch in a worktree. Orca finds an agent by looking for
# its binary name on PATH -- `opencode` for opencode, `pi` for pi -- so installing
# the CLI is the whole integration. Claude Code is already in the base image.
# Set to "" to skip.
#   omp (oh-my-pi) is deliberately absent: its CLI requires `bun`, which the base
#   image does not ship. Add bun first if you want it.
ARG EXTRA_AGENT_PACKAGES="opencode-ai @earendil-works/pi-coding-agent"

# cloudflared, for reaching the runtime from a phone over the internet without
# opening an inbound port. See MOBILE.md. Set to 0 to skip.
ARG INSTALL_CLOUDFLARED=1

USER root
COPY kit/files/home/.local/libexec/ /usr/local/libexec/orca/
RUN ORCA_VERSION="${ORCA_VERSION}" \
    ORCA_SHA256="${ORCA_SHA256}" \
    PKG_DIR=/usr/local/libexec/orca/packages \
    bash /usr/local/libexec/orca/install-orca.sh

# --- extra coding agents -----------------------------------------------------
RUN set -eux; \
    if [ -n "${EXTRA_AGENT_PACKAGES}" ]; then \
      npm install -g ${EXTRA_AGENT_PACKAGES}; \
      npm cache clean --force; \
    fi

# --- cloudflared -------------------------------------------------------------
RUN set -eux; \
    if [ "${INSTALL_CLOUDFLARED}" = "1" ]; then \
      arch="$(dpkg --print-architecture)"; \
      curl -fL --retry 3 \
        "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}.deb" \
        -o /tmp/cloudflared.deb; \
      apt-get update -qq; \
      apt-get install -y -qq /tmp/cloudflared.deb; \
      rm -f /tmp/cloudflared.deb; \
      rm -rf /var/lib/apt/lists/*; \
      cloudflared --version; \
    fi

# Fail the build if an agent binary did not land on PATH -- a silently missing
# agent only shows up later as "the terminal did not start".
RUN set -eux; \
    for b in claude ${EXTRA_AGENT_PACKAGES:+opencode pi}; do \
      command -v "$b" >/dev/null || { echo "agent binary missing: $b" >&2; exit 1; }; \
    done

# Back to the sandbox's own user for anything that lands in the home directory.
# Upstream is explicit that tools installing into $HOME must run as `agent`, or
# they end up under /root and are invisible in the sandbox.
USER agent
