#!/usr/bin/env bash
# Drop-in for Orca's ORCA_SYSTEM_SSH_PATH (src/main/ssh/system-ssh-binary.ts)
# to get a real trace instead of guessing when "ssh:connect" fails opaquely
# (GUIDE.md §9, "system ssh relay upload failed").
#
#   ORCA_SYSTEM_SSH_PATH=$(pwd)/scripts/ssh-trace.sh ~/Applications/orca-*.AppImage
#   # reproduce the failure, then:
#   cat /tmp/ssh-wrapper.log
#
# Logs argv + a -v transcript to /tmp/ssh-wrapper.log and execs the real
# system ssh. Only stderr carries the -v output -- stdout/stdin pass through
# untouched, since Orca's relay upload pipes binary data over them and
# tee-ing that would corrupt it.
set -uo pipefail

REAL_SSH="$(command -v ssh || true)"
if [ -z "$REAL_SSH" ]; then
  echo "ssh-trace.sh: no 'ssh' on PATH to wrap" >&2
  exit 127
fi

{
  echo "=== $(date -Is) ==="
  printf 'argv:'
  printf ' %q' "$@"
  echo
} >> /tmp/ssh-wrapper.log

exec "$REAL_SSH" -v "$@" 2>> /tmp/ssh-wrapper.log
