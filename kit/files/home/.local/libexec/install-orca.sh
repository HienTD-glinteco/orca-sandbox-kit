#!/usr/bin/env bash
# Install the Orca runtime into a Docker Sandboxes image or a live sandbox.
#
# One script, two entry points:
#   * baked into a template  -> template/Dockerfile runs it at build time
#   * no template at all     -> kit/spec.yaml runs it as a setup.install command
#
# Must run as root. Leaves the install root-owned and world-readable, which is
# what upstream asks for: the service user must be able to read and execute the
# app but must not be able to replace it.
set -euo pipefail

ORCA_VERSION="${ORCA_VERSION:-v1.4.187}"
ORCA_SHA256="${ORCA_SHA256:-cf8fb8fccb5f573f0601f76a5e2bc69692752ac7ae9381fd2ac9947a4e27f075}"
ORCA_PREFIX="${ORCA_PREFIX:-/opt/orca}"
PKG_DIR="${PKG_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/packages}"

[ "$(id -u)" = "0" ] || { echo "install-orca: must run as root" >&2; exit 1; }

# Idempotence: the kit path re-runs this on `sbx kit add`.
if [ -x "${ORCA_PREFIX}/squashfs-root/AppRun" ] && \
   [ "$(cat "${ORCA_PREFIX}/VERSION" 2>/dev/null || true)" = "$ORCA_VERSION" ]; then
  echo "install-orca: ${ORCA_VERSION} already installed at ${ORCA_PREFIX}"
  exit 0
fi

# ------------------------------------------------------------------ packages ---
. /etc/os-release
list="${PKG_DIR}/${ID}-${VERSION_ID}.txt"
if [ -f "$list" ]; then
  pkgs="$(grep -vE '^\s*(#|$)' "$list" | tr '\n' ' ')"
else
  # No pinned list for this base: fall back to the set verified on Ubuntu 24.04
  # and 26.04. If the build then fails, run scripts/find-missing-libs.sh and add
  # a list for this base.
  echo "install-orca: no package list for ${ID}-${VERSION_ID}; using the t64 fallback set" >&2
  pkgs="file xvfb libgtk-3-0t64 libatk1.0-0t64 libatk-bridge2.0-0t64 libatspi2.0-0t64 \
libcups2t64 libasound2t64 libglib2.0-0t64 libpango-1.0-0 libpangocairo-1.0-0 libcairo2 \
libcairo-gobject2 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libxtst6 \
libdbus-1-3 libgbm1 libdrm2 libxshmfence1 libx11-xcb1 fonts-liberation xdg-utils \
at-spi2-core xdotool xclip python3-gi gir1.2-atspi-2.0"
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# shellcheck disable=SC2086
apt-get install -y -qq --no-install-recommends $pkgs
rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------- orca ---
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# -sS when stderr is not a terminal: the progress meter turns an upgrade log
# into 200 lines of carriage returns.
#
# --retry on its own does NOT cover the failure this download actually hits.
# curl counts only timeouts and 408/429/5xx as transient, so a connection cut
# part-way through the ~200 MB asset -- `curl: (56) OpenSSL SSL_read: ...
# unexpected eof while reading` -- aborts the install outright with no retry.
# That is exactly what a sandbox's intercepting egress proxy produces on a long
# transfer. --retry-all-errors covers it; -C - makes each attempt resume from
# the bytes already on disk instead of starting the 200 MB over, and the
# sha256sum below is what catches a resume that went wrong.
curl -fL --retry 5 --retry-all-errors --retry-delay 3 -C - --connect-timeout 20 \
  $( [ -t 2 ] || echo -sS ) \
  "https://github.com/stablyai/orca/releases/download/${ORCA_VERSION}/orca-linux.AppImage" \
  -o "$tmp/orca.AppImage"

if [ "$ORCA_SHA256" != "skip" ]; then
  echo "${ORCA_SHA256}  ${tmp}/orca.AppImage" | sha256sum -c -
fi
file "$tmp/orca.AppImage" | grep -q 'ELF .* executable'

chmod +x "$tmp/orca.AppImage"
rm -rf "${ORCA_PREFIX}/squashfs-root"
mkdir -p "$ORCA_PREFIX"
( cd "$ORCA_PREFIX" && "$tmp/orca.AppImage" --appimage-extract >/dev/null )

# The AppImage is never executed through FUSE. Upstream: "Docker commonly has no
# FUSE device. Use --appimage-extract once ... neither requires a privileged
# container." Launch AppRun, not the bare orca-ide binary.
printf '%s\n' "$ORCA_VERSION" > "${ORCA_PREFIX}/VERSION"

chown -R root:root "$ORCA_PREFIX"
chmod 755 "$ORCA_PREFIX" "${ORCA_PREFIX}/squashfs-root"
# --appimage-extract creates squashfs-root as 0700; without this the agent user
# gets "Permission denied" before Orca ever starts.
chmod -R go+rX "${ORCA_PREFIX}/squashfs-root"

# Chromium's SUID sandbox helper is extracted 0755. Without the setuid bit a
# non-root user loses the embedded browser on hosts with unprivileged user
# namespaces restricted.
if [ -f "${ORCA_PREFIX}/squashfs-root/chrome-sandbox" ]; then
  chown root:root "${ORCA_PREFIX}/squashfs-root/chrome-sandbox"
  chmod 4755 "${ORCA_PREFIX}/squashfs-root/chrome-sandbox"
fi

# Fail now, not at first launch, if a shared library is missing.
if ldd "${ORCA_PREFIX}/squashfs-root/orca-ide" 2>/dev/null | grep 'not found'; then
  echo "install-orca: missing shared libraries (see above)" >&2
  echo "install-orca: run scripts/find-missing-libs.sh <base-image> and extend packages/" >&2
  exit 1
fi

echo "install-orca: ${ORCA_VERSION} installed at ${ORCA_PREFIX}"
