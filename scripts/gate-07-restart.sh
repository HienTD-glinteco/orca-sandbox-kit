#!/usr/bin/env bash
# GATE 7 -- the runtime comes back after the sandbox is stopped and started.
#
# `sbx stop` / `sbx run` restarts the container. Orca runs its own Xvfb and
# leaves /tmp/.X<n>-lock behind; that file is in the container filesystem, so it
# survives the restart while the Xvfb process does not. Orca then sees the lock,
# does not spawn a display, and Electron exits with "Missing X server or
# $DISPLAY" -- a runtime that came up perfectly the first time never comes back.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.187}"
NAME="orca-gate7-$$"
TIMEOUT="${TIMEOUT:-180}"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 7: the runtime survives a restart  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

docker run -d --name "$NAME" --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null
for b in orca-serve orca-pair; do
  docker cp "kit/files/home/.local/bin/$b" "$NAME:/home/agent/.local/bin/$b"
done
docker exec -u 0 "$NAME" bash -lc 'chmod 0755 /home/agent/.local/bin/orca-* &&
                                   chown agent:agent /home/agent/.local/bin/orca-*'

docker exec "$NAME" bash -lc 'orca-serve' >/dev/null
docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' >/dev/null || {
  echo "  FAIL: did not come up the first time" >&2; exit 1; }
echo "  first start: ready"

lock="$(docker exec "$NAME" bash -lc 'ls /tmp/.X*-lock 2>/dev/null | head -1' || true)"
[ -n "$lock" ] || echo "  note: this build left no X lock; the gate still checks the restart"
[ -n "$lock" ] && echo "  Orca left ${lock} behind"

docker restart -t 30 "$NAME" >/dev/null
echo "  container restarted"

if [ -n "$lock" ]; then
  docker exec "$NAME" bash -lc "test -f '$lock'" \
    && echo "  ${lock} survived the restart, with no Xvfb behind it" \
    || echo "  note: the lock did not survive; the restart is still the test"
fi

docker exec "$NAME" bash -lc 'rm -f ~/.local/state/orca/serve.pid; orca-serve' | sed 's/^/    /'
if ! docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' >/dev/null 2>&1; then
  echo "  FAIL: the runtime did not come back after a restart" >&2
  docker exec "$NAME" bash -lc 'head -5 ~/.local/state/orca/serve.log' >&2 || true
  exit 1
fi
echo "  second start: ready"
echo "GATE 7: PASS"
