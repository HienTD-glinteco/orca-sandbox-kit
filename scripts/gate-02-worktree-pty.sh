#!/usr/bin/env bash
# GATE 2 -- can the runtime do the work headlessly?
#
# Gate 1 only proves the process starts. This drives the automation surface the
# whole topology depends on:
#   repo add -> worktree create (with setup hook) -> terminal create -> send -> read
#
# It also prints the ORCA_* variables the setup hook receives on THIS version,
# which beats trusting an issue thread.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.185}"
NAME="orca-gate2-$$"
TIMEOUT="${TIMEOUT:-180}"
MARKER="ORCA_PTY_OK_$$"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 2: worktree + PTY  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

docker run -d --name "$NAME" --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null
docker cp kit/files/home/.local/bin/orca-serve "$NAME:/home/agent/.local/bin/orca-serve"
docker cp kit/files/home/.local/bin/orca-pair  "$NAME:/home/agent/.local/bin/orca-pair"
docker exec -u 0 "$NAME" chmod 0755 /home/agent/.local/bin/orca-serve /home/agent/.local/bin/orca-pair
docker exec -u 0 "$NAME" chown agent:agent /home/agent/.local/bin/orca-serve /home/agent/.local/bin/orca-pair

docker exec "$NAME" bash -lc 'orca-serve' >/dev/null
docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' >/dev/null || {
  echo "  FAIL: runtime never became ready" >&2
  docker exec "$NAME" bash -lc 'tail -30 ~/.local/state/orca/serve.log' >&2 || true
  exit 1; }
echo "  runtime ready"

docker exec "$NAME" bash -lc '
set -e
git config --global user.email kit@example.com
git config --global user.name orca-kit
git config --global init.defaultBranch main
mkdir -p ~/proj && cd ~/proj
git init -q .
mkdir -p .orca
cat > .orca/setup.sh <<"HOOK"
#!/usr/bin/env bash
env | grep "^ORCA_" | sort > "$HOME/hookenv.txt"
HOOK
cat > orca.yaml <<"YAML"
scripts:
  setup: |
    bash .orca/setup.sh
YAML
echo hello > README.md
git add -A && git commit -qm init
orca repo add --path ~/proj --json >/dev/null
' >/dev/null
echo "  repo registered"

docker exec "$NAME" bash -lc \
  'cd ~/proj && timeout 150 orca worktree create --name gate2 --setup run --json' >/dev/null
echo "  worktree created"

# The setup hook runs in its own pane and outlives `worktree create`, so poll.
hookenv=""
for _ in $(seq 1 15); do
  hookenv="$(docker exec "$NAME" bash -lc 'cat ~/hookenv.txt 2>/dev/null' || true)"
  [ -n "$hookenv" ] && break
  sleep 2
done
if [ -z "$hookenv" ]; then
  echo "  WARN: setup hook produced no environment dump"
else
  echo "  setup hook env (what your hook can rely on):"
  echo "$hookenv" | grep -E '^ORCA_(ROOT_PATH|WORKTREE_PATH|WORKSPACE_NAME|USER_DATA_PATH|APP_VERSION)=' | sed 's/^/    /'
fi

docker exec "$NAME" bash -lc \
  'cd ~/orca/workspaces/proj/gate2 && timeout 90 orca terminal create --json' >/dev/null
handle="$(docker exec "$NAME" bash -lc 'orca terminal list --json' | jq -r '.result.terminals[0].handle')"
[ -n "$handle" ] && [ "$handle" != "null" ] || { echo "  FAIL: no PTY handle" >&2; exit 1; }
echo "  terminal: $handle"

docker exec "$NAME" bash -lc \
  "orca terminal send --terminal '$handle' --text 'echo ${MARKER}' --enter" >/dev/null
sleep 5
out="$(docker exec "$NAME" bash -lc "orca terminal read --terminal '$handle'" || true)"
if echo "$out" | grep -q "$MARKER"; then
  echo "  PTY echoed the marker"
else
  echo "  FAIL: marker '$MARKER' not found" >&2
  echo "$out" | tail -20 >&2
  exit 1
fi

echo "  memory (1 worktree + 1 PTY): $(docker stats --no-stream --format '{{.MemUsage}}' "$NAME")"
echo "GATE 2: PASS"
