#!/usr/bin/env bash
# GATE 1 -- does the Orca runtime come up inside the sandbox image?
#
# Runs the template image directly with docker, as the same non-root `agent`
# user the sandbox uses, and exercises the kit's real startup script. It proves
# the image and the scripts, without needing `sbx` or a live sandbox.
#
# What it answers, with evidence: does `orca serve` reach serve mode, bind a
# listener, and mint a pairing offer -- no D-Bus session, no manual Xvfb,
# not root?
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.185}"
NAME="orca-gate1-$$"
TIMEOUT="${TIMEOUT:-180}"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 1: headless serve  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

docker run -d --name "$NAME" --entrypoint bash "$IMAGE" -lc 'sleep 600' >/dev/null

# Install the kit's helper scripts the way the kit does: static files, then chmod.
docker cp kit/files/home/.local/bin/orca-serve "$NAME:/home/agent/.local/bin/orca-serve"
docker cp kit/files/home/.local/bin/orca-pair  "$NAME:/home/agent/.local/bin/orca-pair"
docker exec -u 0 "$NAME" chmod 0755 /home/agent/.local/bin/orca-serve /home/agent/.local/bin/orca-pair
docker exec -u 0 "$NAME" chown agent:agent /home/agent/.local/bin/orca-serve /home/agent/.local/bin/orca-pair

user="$(docker exec "$NAME" id -un)"
echo "  default user:        $user"
[ "$user" != "root" ] || { echo "  FAIL: base image runs as root" >&2; exit 1; }

docker exec -e LIBGL_ALWAYS_SOFTWARE=1 "$NAME" bash -lc 'orca-serve' | sed 's/^/  /'

if ! ready="$(docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' 2>/dev/null)"; then
  echo "  FAIL: runtime never published a readiness block" >&2
  docker exec "$NAME" bash -lc 'tail -30 ~/.local/state/orca/serve.log' >&2 || true
  exit 1
fi

echo "  bound endpoint:      $(echo "$ready" | jq -r .boundEndpoint)"
echo "  advertised endpoint: $(echo "$ready" | jq -r .advertisedEndpoint)"
echo "  pairing available:   $(echo "$ready" | jq -r .pairing.available)"
[ "$(echo "$ready" | jq -r .pairing.available)" = "true" ] || {
  echo "  FAIL: pairing unavailable -- $(echo "$ready" | jq -r '.pairing.reason // "?"')" >&2; exit 1; }

# Idempotence matters: this script is a kit startup command and reruns on every
# container restart.
second="$(docker exec "$NAME" bash -lc 'orca-serve')"
echo "  rerun:               $second"
echo "$second" | grep -q 'already running' || {
  echo "  FAIL: orca-serve is not idempotent -- it would start a second runtime" >&2; exit 1; }

runuser="$(docker exec "$NAME" bash -lc "ps -o user= -C orca-ide | head -1" | tr -d ' ')"
echo "  runtime user:        $runuser"
[ "$runuser" != "root" ] || { echo "  FAIL: runtime is running as root" >&2; exit 1; }

echo "  memory:              $(docker stats --no-stream --format '{{.MemUsage}}' "$NAME")"
echo "GATE 1: PASS"
