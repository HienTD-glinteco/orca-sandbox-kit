#!/usr/bin/env bash
# Pair ONE sandbox with BOTH clients -- desktop and phone -- in one command.
#
#   scripts/pair-sandbox.sh <sandbox> [host-port]
#   make pair-all SANDBOX=<sandbox> [PORT=6769]
#
# Why this is not just "print the pairing code twice". Three facts, each one
# measured the hard way:
#
#  1. The two clients need DIFFERENT endpoints. The desktop runs on this host
#     and cannot reach the host's own tailnet address -- Orca reports
#     `host-unreachable` and refuses the link. It must dial 127.0.0.1. The
#     phone is off-host and must dial the tailnet address. So the sandbox port
#     is published twice, and each link is issued against its own address.
#
#  2. `--mobile-pairing` is a SERVE-TIME flag, so the two scopes are
#     alternatives, never both at once. One link costs one runtime restart.
#     There is no CLI to mint an offer on a running runtime (checked in
#     src/cli/help.ts) -- the restarts are the price, not an oversight.
#
#  3. Neither flip disturbs a client that is already paired. A paired client
#     stores the endpoint from its own link, `orca-serve` always binds
#     0.0.0.0 regardless of what it advertises, and the device registry keeps
#     one entry per device with its own scope -- `getOrCreatePendingDevice`
#     only ever touches never-scanned entries of the scope being served.
#
# Do NOT use 6768: the desktop Orca's own runtime listens there
# (DEFAULT_WS_PORT in src/main/runtime/runtime-rpc.ts). Pointing a sandbox
# link at 6768 makes the client reach the DESKTOP instead, which fails at
# authentication with a token the desktop's registry has never seen.
set -uo pipefail

SANDBOX="${1:-}"
PORT="${2:-}"
HERE_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CPORT="${ORCA_PORT:-6768}"          # the port INSIDE the sandbox; never changes
ASSUME_YES="${ASSUME_YES:-0}"
# half (default) | braille (half the width AND height, font-dependent) | off.
# See the comment block at the top of kit/files/home/.local/bin/orca-pair.
QR_STYLE="${QR_STYLE:-${ORCA_QR_STYLE:-half}}"
case "$QR_STYLE" in
  half|braille|off) ;;
  *) echo "pair-sandbox: unknown QR style '$QR_STYLE' (half, braille, off)" >&2; exit 1 ;;
esac

die() { echo "pair-sandbox: $*" >&2; exit 1; }
step() { printf '\n== %s ==\n' "$1"; }

[ -n "$SANDBOX" ] || die "usage: scripts/pair-sandbox.sh <sandbox> [host-port]"
command -v sbx >/dev/null || die "sbx is not on PATH (this script runs on the HOST)"

in_box() { sbx exec "$SANDBOX" -- bash -lc "$1"; }

# --- preconditions ----------------------------------------------------------
step "sandbox ${SANDBOX}"
sbx ls 2>/dev/null | grep -qw "$SANDBOX" || die "no sandbox named '${SANDBOX}'"
sbx start "$SANDBOX" >/dev/null 2>&1 || true

in_box 'command -v orca-serve >/dev/null' \
  || die "orca-serve is not installed in ${SANDBOX}.
  This sandbox has not been set up yet. One command does all of it:
      make setup SANDBOX=${SANDBOX}"
echo "  helpers present"

# Why check this here: sbx stops a sandbox when nothing is using it (Makefile
# `up`: no idle setting, and neither --detached nor a background exec holds it).
# A woken box comes back as a fresh container, and a box without the kit has no
# startup command to restart the runtime -- so it is simply gone, with a
# perfectly healthy serve.log ending at its last ready block. Pairing would then
# publish, issue links, and hand you a dead endpoint.
if ! in_box 'orca-serve status' >/dev/null 2>&1; then
  echo "  runtime is down -- starting it"
  in_box 'orca-serve' || die "orca-serve would not start -- see: make logs SANDBOX=${SANDBOX}"
fi
# `make up` is idempotent -- it returns immediately when a session already
# exists -- so holding the box here costs nothing and removes the one step
# everybody forgets.
if command -v tmux >/dev/null; then
  if ! tmux has-session -t "$SANDBOX" 2>/dev/null; then
    echo "  nothing is holding ${SANDBOX} up -- starting a session"
  fi
  make -C "$HERE_REPO" --no-print-directory up SANDBOX="$SANDBOX" 2>/dev/null \
    || echo "  note: could not hold it up; it may stop while you pair"
else
  echo "  note: tmux not installed, so nothing holds ${SANDBOX} up. It will stop"
  echo "        when idle and take the runtime with it."
fi

# --- pick a host port -------------------------------------------------------
# Why scan from 6769: 6768 belongs to the desktop Orca, and a second sandbox
# must not reuse the first one's port either.
MINE="$(sbx ports "$SANDBOX" 2>/dev/null || true)"
if [ -z "$PORT" ]; then
  for candidate in $(seq 6769 6799); do
    # Why "or already mine": on a re-run this sandbox's own published port is in
    # use, and skipping it would hand the sandbox a second, pointless port.
    # Substring-matching the number keeps this independent of `sbx ports`
    # output formatting.
    if ! ss -ltn 2>/dev/null | grep -q ":${candidate} " \
       || printf '%s' "$MINE" | grep -q ":${candidate}\b"; then
      PORT="$candidate"; break
    fi
  done
  [ -n "$PORT" ] || die "no free host port in 6769-6799"
  if printf '%s' "$MINE" | grep -q ":${PORT}\b"; then
    echo "  reusing host port ${PORT} (already published to ${SANDBOX})"
  else
    echo "  chose free host port ${PORT}"
  fi
else
  if ss -ltn 2>/dev/null | grep -q ":${PORT} "; then
    echo "  note: something already listens on ${PORT} -- continuing because you asked for it"
  fi
  [ "$PORT" = "6768" ] && die "6768 is the desktop Orca's own port; pick another"
fi

TSIP="$(tailscale ip -4 2>/dev/null | head -1 || true)"
if [ -n "$TSIP" ]; then echo "  tailnet address: ${TSIP}"
else echo "  note: no tailnet address -- the phone step will be skipped"; fi

# --- publish -----------------------------------------------------------------
# Published twice on purpose: loopback for the desktop, tailnet for the phone.
# Re-publishing an existing mapping is not an error worth stopping for.
step "publishing sandbox ${CPORT} on the host"
publish() {
  if sbx ports "$SANDBOX" --publish "$1:${PORT}:${CPORT}/tcp" 2>/dev/null; then
    echo "  published $1:${PORT} -> ${CPORT}"
  else
    echo "  $1:${PORT} already published (or refused) -- continuing"
  fi
}
publish 127.0.0.1
[ -n "$TSIP" ] && publish "$TSIP"

# Why verify instead of trusting the publish: `sbx ports` can report success
# while the mapping does not actually serve -- most often because the host port
# already belonged to something else, which is exactly what the port check
# above only warned about. The runtime answers plain HTTP on its port (measured
# in MOBILE.md), so one request settles it. Without this the failure surfaces
# much later, as a desktop error that blames the network.
step "verifying 127.0.0.1:${PORT} actually reaches the runtime"
probe="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
if [ "$probe" = "000" ] || [ -z "$probe" ]; then
  # Why split the diagnosis: a dead host port and a dead runtime both come back
  # as 000 from curl, and they are fixed in opposite places. If the host port is
  # being LISTENED on, the forward exists and the connection was reset from the
  # far end -- nothing is serving 6768 inside the box. If nothing listens, the
  # publish never took.
  if ss -ltn 2>/dev/null | grep -q "127.0.0.1:${PORT} "; then
    die "127.0.0.1:${PORT} is published but the connection is refused from inside.
  The forward is fine; the runtime in ${SANDBOX} is not listening on ${CPORT}.
    inside:  $(in_box "grep -qi ':$(printf '%04X' ${CPORT}) ' /proc/net/tcp && echo 'listening on ${CPORT}' || echo 'nothing on ${CPORT}'" 2>/dev/null | head -1)
    status:  $(in_box 'orca-serve status' 2>/dev/null | head -1)
  Look at why it stopped, then start it again:
      sbx exec ${SANDBOX} -- bash -lc 'tail -40 ~/.local/state/orca/serve.log'
      sbx exec ${SANDBOX} -- orca-serve"
  fi
  die "nothing is listening on 127.0.0.1:${PORT}; the publish did not take effect.
    mapping: $(sbx ports "$SANDBOX" 2>/dev/null | grep ":${PORT}" | head -1 || echo 'not listed for this sandbox')
  Free the port, or re-run without PORT= and let this script pick an unused one:
      sbx ports ${SANDBOX} --unpublish 127.0.0.1:${PORT}:${CPORT}/tcp
      make pair-all SANDBOX=${SANDBOX}"
fi
echo "  HTTP ${probe} -- the runtime is reachable on loopback"

# --- phase 1: desktop --------------------------------------------------------
# The runtime-scope link stays valid after the mobile flip below: the flip
# creates a pending MOBILE device and leaves the pending RUNTIME entry alone.
step "phase 1/2 -- desktop link (loopback)"
echo "  restarting the runtime in runtime scope ..."
in_box "mkdir -p ~/.config/orca-kit
  echo '127.0.0.1:${PORT}' > ~/.config/orca-kit/pairing-address
  echo runtime           > ~/.config/orca-kit/pairing-mode
  orca-serve restart >/dev/null && orca-pair" || die "failed to produce the desktop link"

# Why the checkbox matters enough to print every time: Orca refuses a loopback
# access link BEFORE it ever tries to connect --
#   if (endpointKind === 'loopback' && !allowLoopback)
#     return { kind: 'host-unreachable', ... }
# (src/main/ipc/runtime-environment-pairing-verification.ts). The error it then
# shows talks about the network and the SSH tunnel, which sends you hunting for
# a routing problem that does not exist. The opt-in lives behind the form's
# collapsed "Advanced" section, so it is easy to never see it.
cat <<EOF

  Paste the pairing code above into the desktop app:

      Settings -> Advanced -> add a Server
        1. paste the code
        2. expand "Advanced" IN THAT FORM
        3. tick "I am using an SSH tunnel to this local address"
        4. submit

  Step 3 is not optional and not about SSH. Orca rejects any loopback link
  until it is ticked, and the error it shows instead ("...can reach
  127.0.0.1:${PORT}") reads like a network fault. Here the thing that must stay
  up is the published port, not a tunnel.

  The code is a CREDENTIAL. Paste it there and nowhere else.
  It stays valid, so you can do this after the phone step too.
EOF

if [ "$ASSUME_YES" != "1" ] && [ -n "$TSIP" ]; then
  printf '\n  Press Enter for the phone QR (the desktop link scrolls off) ... '
  read -r _ || true
fi

# --- phase 2: phone ----------------------------------------------------------
if [ -z "$TSIP" ]; then
  echo
  echo "Skipped the phone: no tailnet address on this host."
  echo "Run 'tailscale up', then re-run this script to get the QR."
  exit 0
fi

step "phase 2/2 -- phone QR (tailnet)"
echo "  restarting the runtime in mobile scope ..."
# Why -it: the QR is block-drawing characters; `make pair-mobile` has always
# taken a TTY for it, and a pipe can mangle the render on some terminals.
sbx exec -it "$SANDBOX" -- bash -lc "echo '${TSIP}:${PORT}' > ~/.config/orca-kit/pairing-address
  echo mobile            > ~/.config/orca-kit/pairing-mode
  orca-serve restart >/dev/null && ORCA_QR_STYLE='${QR_STYLE}' orca-pair" \
  || die "failed to produce the mobile QR"

cat <<EOF

== done ==
  sandbox      ${SANDBOX}
  host port    ${PORT}  (loopback + ${TSIP})
  desktop      dials 127.0.0.1:${PORT}
  phone        dials ${TSIP}:${PORT}

The runtime is left in mobile scope, so pairing another phone needs no flip.
For another desktop client, re-run this script -- both existing clients keep
working through it.
EOF
