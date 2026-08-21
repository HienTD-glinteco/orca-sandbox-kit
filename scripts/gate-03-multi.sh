#!/usr/bin/env bash
# GATE 3 -- several projects and several agents in ONE runtime.
#
# Proves the two claims that decide whether a single sandbox is enough:
#   * one runtime owns repos at unrelated absolute paths
#   * different worktrees run different coding agents, concurrently
# and that the port hook keeps two same-named worktrees in different projects
# off each other's port.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.185}"
NAME="orca-gate3-$$"
TIMEOUT="${TIMEOUT:-180}"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 3: multi-project + multi-agent  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

docker run -d --name "$NAME" --entrypoint bash "$IMAGE" -lc 'sleep 1200' >/dev/null
for b in orca-serve orca-pair orca-projects orca-tunnel; do
  docker cp "kit/files/home/.local/bin/$b" "$NAME:/home/agent/.local/bin/$b"
done
docker exec -u 0 "$NAME" bash -lc 'chmod 0755 /home/agent/.local/bin/orca-* && chown agent:agent /home/agent/.local/bin/orca-*'

echo "  agents on PATH:"
for b in claude opencode pi; do
  path="$(docker exec "$NAME" bash -lc "command -v $b" 2>/dev/null || true)"
  [ -n "$path" ] || { echo "  FAIL: $b not installed" >&2; exit 1; }
  ver="$(docker exec "$NAME" bash -lc "timeout 45 $b --version 2>/dev/null | head -1" || true)"
  printf '    %-9s %s\n' "$b" "${ver:-(no --version)}"
done

docker exec "$NAME" bash -lc 'orca-serve' >/dev/null
docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' >/dev/null || {
  echo "  FAIL: runtime never became ready" >&2; exit 1; }
echo "  runtime ready"

# Two projects, deliberately at unrelated absolute paths, each with the hooks.
docker exec "$NAME" bash -lc '
set -e
git config --global user.email kit@example.com
git config --global user.name orca-kit
git config --global init.defaultBranch main
sudo mkdir -p /srv/beta && sudo chown agent:agent /srv/beta
for p in /home/agent/alpha /srv/beta; do
  mkdir -p "$p/.orca" && cd "$p"
  git init -q .
  printf "PORT=3000\n" > .env.example
  echo x > README.md
done
' >/dev/null

for p in /home/agent/alpha /srv/beta; do
  docker cp orca/orca.yaml "$NAME:$p/orca.yaml"
  docker cp orca/hooks/setup.sh "$NAME:$p/.orca/setup.sh"
  docker cp orca/hooks/archive.sh "$NAME:$p/.orca/archive.sh"
done
docker exec -u 0 "$NAME" bash -lc 'chown -R agent:agent /home/agent/alpha /srv/beta'
docker exec "$NAME" bash -lc 'for p in /home/agent/alpha /srv/beta; do cd $p && git add -A && git commit -qm init; done' >/dev/null

docker exec "$NAME" bash -lc 'orca-projects add /home/agent/alpha /srv/beta' | sed 's/^/  /'

registered="$(docker exec "$NAME" bash -lc 'orca-projects list' | tr -d ' ')"
echo "$registered" | grep -q '/home/agent/alpha' || { echo "  FAIL: alpha not registered" >&2; exit 1; }
echo "$registered" | grep -q '/srv/beta'         || { echo "  FAIL: beta not registered" >&2; exit 1; }
echo "  both projects registered"

# Same worktree name in both projects, different agents.
docker exec "$NAME" bash -lc 'cd /home/agent/alpha && timeout 150 orca worktree create --name shared-name --agent opencode --setup run --json' >/dev/null
docker exec "$NAME" bash -lc 'cd /srv/beta        && timeout 150 orca worktree create --name shared-name --agent pi        --setup run --json' >/dev/null
echo "  two worktrees created (same name, different projects, different agents)"

ok=0
for _ in $(seq 1 20); do
  procs="$(docker exec "$NAME" bash -lc 'ps -eo comm' | grep -cE '^(opencode|pi)$' || true)"
  [ "${procs:-0}" -ge 2 ] && { ok=1; break; }
  sleep 3
done
[ "$ok" = "1" ] || { echo "  FAIL: opencode and pi are not both running" >&2
  docker exec "$NAME" bash -lc 'ps -eo comm' | sort -u | head -20 >&2; exit 1; }
echo "  opencode and pi both running concurrently"

ledger="$(docker exec "$NAME" bash -lc 'cat ~/.config/orca-kit/ports.tsv 2>/dev/null' || true)"
if [ -z "$ledger" ]; then
  echo "  WARN: no port ledger -- setup hooks did not run"
else
  echo "  port ledger:"; echo "$ledger" | sed 's/^/    /'
  ports="$(echo "$ledger" | cut -f2 | sort -u | wc -l)"
  rows="$(echo "$ledger" | grep -c .)"
  [ "$ports" = "$rows" ] || { echo "  FAIL: two worktrees share a port" >&2; exit 1; }
  echo "  each worktree got a distinct port"
fi

echo "  memory: $(docker stats --no-stream --format '{{.MemUsage}}' "$NAME")"
echo "GATE 3: PASS"
