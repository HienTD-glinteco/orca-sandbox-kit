#!/usr/bin/env bash
# Workaround for the sbx multiplexing bug (GUIDE.md §9): an exec channel that
# carries stdin payload dies silently unless it is the FIRST channel on a
# ControlMaster connection -- which Orca's relay upload never is, so every
# "Connect" fails with `system ssh relay upload failed (exit 255)`.
#
# Point Orca at this instead of the real ssh, and every command gets its own
# fresh connection (always channel 1), sidestepping the bug entirely:
#
#   ORCA_SYSTEM_SSH_PATH=$(pwd)/scripts/ssh-no-mux.sh ~/Applications/orca-*.AppImage
#
# Why prepending works: ssh takes the FIRST value it obtains for each
# parameter, and command-line options are read before any config file. Orca
# passes `-o ControlMaster=auto -o ControlPath=...` in its own argv, but ours
# lands ahead of it, so ours wins. Verified with `ssh -G`: with these two
# prepended, ControlMaster reports `false` and ControlPath drops out entirely.
#
# Cost: one SSH handshake per command instead of a shared master. Measured
# cheap against a local sandbox (a 5 MB payload transferred in ~0.2s), and it
# is what `sbx` can actually deliver correctly today. Drop this wrapper once
# sbx fixes channel reuse.
#
# Set ORCA_SSH_TRACE=1 to also log argv + a -v transcript to
# ${ORCA_SSH_TRACE_LOG:-/tmp/ssh-wrapper.log} (see also scripts/ssh-trace.sh).
set -uo pipefail

REAL_SSH="$(command -v ssh || true)"
if [ -z "$REAL_SSH" ]; then
  echo "ssh-no-mux.sh: no 'ssh' on PATH to wrap" >&2
  exit 127
fi

if [ "${ORCA_SSH_TRACE:-0}" = "1" ]; then
  log="${ORCA_SSH_TRACE_LOG:-/tmp/ssh-wrapper.log}"
  {
    echo "=== $(date -Is) ==="
    printf 'argv:'
    printf ' %q' "$@"
    echo
  } >> "$log"
  # -v goes to stderr only; stdout/stdin stay clean for the relay payload.
  exec "$REAL_SSH" -o ControlMaster=no -o ControlPath=none -v "$@" 2>> "$log"
fi

exec "$REAL_SSH" -o ControlMaster=no -o ControlPath=none "$@"
