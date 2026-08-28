#!/usr/bin/env bash
# Expose the sandbox's Orca runtime to the internet by running cloudflared ON
# THE HOST. Run this on your machine, not inside the sandbox.
#
#   scripts/host-tunnel.sh                       throwaway trycloudflare.com URL
#   scripts/host-tunnel.sh https://orca.you.dev  a named tunnel you already run
#
# Why the host and not the sandbox: cloudflared's tunnel transport is raw TLS to
# a Cloudflare edge IP, and it checks the edge certificate against a CA compiled
# into the binary. A sandbox whose egress terminates and re-signs TLS cannot
# satisfy that -- the handshake fails with "TLS handshake with edge error: EOF"
# no matter which domains you allow. The host has no such constraint.
#
# It also keeps the shape you already chose: the sandbox stays a closed box, and
# the one thing crossing the boundary is a published port.
set -euo pipefail

SANDBOX="${SANDBOX:-orca}"
# Two different ports. The runtime binds 6768 INSIDE the sandbox and that never
# changes; the host side must not be 6768 on a machine that also runs the Orca
# desktop app, because the desktop's own runtime already owns it -- the tunnel
# would then front the desktop, not the sandbox.
PORT="${ORCA_PORT:-6768}"
HOST_PORT="${HOST_PORT:-6769}"
LOG="${TMPDIR:-/tmp}/orca-host-tunnel.$$.log"

command -v sbx >/dev/null || { echo "sbx not found -- run this on the host" >&2; exit 1; }
command -v cloudflared >/dev/null || {
  echo "cloudflared not installed on this host." >&2
  echo "  macOS:  brew install cloudflared" >&2
  echo "  Linux:  https://github.com/cloudflare/cloudflared/releases/latest" >&2
  exit 1; }

# The tunnel's origin is the published host port, so it must exist first.
sbx ports "$SANDBOX" --publish "${HOST_PORT}:${PORT}/tcp" >/dev/null 2>&1 || true
curl -fsS --noproxy '*' --max-time 5 -o /dev/null "http://127.0.0.1:${HOST_PORT}/web-index.html" || {
  echo "Nothing is answering on 127.0.0.1:${HOST_PORT}." >&2
  echo "  Check: sbx ports ${SANDBOX}    and    sbx exec ${SANDBOX} -- orca-pair --status" >&2
  exit 1; }
echo "origin ok: http://127.0.0.1:${HOST_PORT}"

if [ -n "${1:-}" ]; then
  url="$1"
  echo "using the tunnel you already run for ${url}"
else
  cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${HOST_PORT}" >"$LOG" 2>&1 &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT
  echo "waiting for the tunnel ..."
  url=""
  for _ in $(seq 1 40); do
    url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG" 2>/dev/null | head -1 || true)"
    [ -n "$url" ] && grep -q 'Registered tunnel connection' "$LOG" && break
    url=""
    sleep 2
  done
  [ -n "$url" ] || { echo "tunnel did not register -- see $LOG" >&2; tail -20 "$LOG" >&2; exit 1; }
  echo "tunnel up: $url"
  trap - EXIT   # leave cloudflared running; Ctrl-C this script's child yourself
fi

sbx exec "$SANDBOX" -- orca-pair --set "$url" >/dev/null

# Verify it actually took. `--set` used to be silently overridden by the kit's
# ORCA_PAIRING_ADDRESS default, and the script happily printed a pairing code
# that still pointed at 127.0.0.1 -- a URL the phone can only dial back to
# itself.
host="${url#*://}"; host="${host%%/*}"
adv="$(sbx exec "$SANDBOX" -- orca-pair --status 2>/dev/null | jq -r .advertisedEndpoint || true)"
case "$adv" in
  *"$host"*) echo "advertising ${adv}" ;;
  *) echo "FAILED: the runtime still advertises '${adv}', not ${host}." >&2
     echo "  The pairing code would send your client to that address instead of the tunnel." >&2
     echo "  Check ORCA_PAIRING_ADDRESS in the sandbox and ~/.config/orca-kit/pairing-address." >&2
     exit 1 ;;
esac
echo
echo "The pairing URL below is a credential -- give it only to your phone."
sbx exec "$SANDBOX" -- orca-pair

cat <<EOF

cloudflared is still running in this shell's process group. The URL dies when it
stops, and a throwaway URL is public while it lives: pairing is the only thing
guarding the endpoint. For anything long-lived use a named tunnel with
Cloudflare Access, and pass its hostname to this script instead.
EOF
