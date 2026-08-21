#!/usr/bin/env bash
# Generate a package list for a base image the kit does not ship yet.
#
# Orca's documented prerequisites (curl file jq xvfb zlib1g-dev) assume a real
# host where the desktop libraries already exist. A sandbox base image has
# neither those nor the ones the official .deb declares -- its Depends are only
# python3, python3-gi, gir1.2-atspi-2.0, at-spi2-core, xdotool, xclip, xvfb.
# The only reliable way to get the list is to ask the binary.
#
# Usage: scripts/find-missing-libs.sh [base-image] [orca-version]
set -euo pipefail

BASE="${1:-docker/sandbox-templates:claude-code}"
VERSION="${2:-v1.4.185}"
NAME="orca-libscan-$$"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "scanning $BASE for Orca $VERSION ..."
docker run -d --name "$NAME" -u 0 --entrypoint bash "$BASE" -lc 'sleep 900' >/dev/null

docker exec "$NAME" bash -lc "
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends curl ca-certificates file apt-file >/dev/null
cd /tmp
curl -fsSL 'https://github.com/stablyai/orca/releases/download/${VERSION}/orca-linux.AppImage' -o orca.AppImage
chmod +x orca.AppImage
./orca.AppImage --appimage-extract >/dev/null
apt-file update -q >/dev/null 2>&1 || true
echo '--- missing sonames -> candidate packages ---'
ldd squashfs-root/orca-ide 2>/dev/null | awk '/not found/{print \$1}' | sort -u | while read -r so; do
  pkg=\$(apt-file search -x \"/\${so}\\\$\" 2>/dev/null | awk -F: '{print \$1}' | sort -u | head -1)
  printf '%-32s %s\n' \"\$so\" \"\${pkg:-<no package found>}\"
done
"

cat <<'NOTE'

Add the package column to kit/files/home/.local/libexec/packages/<id>-<version_id>.txt,
keeping the two existing blocks (upstream prerequisites, and the .deb Depends).

Watch for virtual packages: on Ubuntu 26.04 `libasound2` resolves as a name but
has no installation candidate -- use `libasound2t64`. Prefer the t64 names on
24.04 and newer.

install-orca.sh fails loudly if any soname is still missing after the install,
so a wrong list breaks the build rather than the runtime.
NOTE
