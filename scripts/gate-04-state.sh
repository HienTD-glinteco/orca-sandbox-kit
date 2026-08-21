#!/usr/bin/env bash
# GATE 4 -- does a recreated sandbox come back with its Orca state?
#
# `sbx rm` deletes everything inside a sandbox, so the only way to survive a
# recreate is to put a snapshot on a host-mounted directory. This simulates
# exactly that: container A pairs and registers a project, snapshots to a shared
# volume, is destroyed; container B restores from the volume and must come back
# with the SAME runtime identity, projects and port ledger.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.185}"
A="orca-gate4a-$$"; B="orca-gate4b-$$"
VOL="orca-gate4-state-$$"
TIMEOUT="${TIMEOUT:-180}"

cleanup() { docker rm -f "$A" "$B" >/dev/null 2>&1 || true; docker volume rm "$VOL" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 4: state survives a recreate  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "  image not built -- 'make template'" >&2; exit 1; }
docker volume create "$VOL" >/dev/null

install_kit() {   # $1 = container
  for b in orca-serve orca-pair orca-projects orca-state; do
    docker cp "kit/files/home/.local/bin/$b" "$1:/home/agent/.local/bin/$b"
  done
  docker exec -u 0 "$1" bash -lc 'chmod 0755 /home/agent/.local/bin/orca-* && chown agent:agent /home/agent/.local/bin/orca-* && mkdir -p /state && chown agent:agent /state'
}

start_runtime() { # $1 = container
  docker exec "$1" bash -lc 'orca-serve' >/dev/null
  docker exec -e TIMEOUT="$TIMEOUT" "$1" bash -lc 'orca-pair --status' >/dev/null
}

# ---- A: set something up worth keeping -------------------------------------
docker run -d --name "$A" -v "$VOL:/state" --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null
install_kit "$A"
start_runtime "$A"
docker exec "$A" bash -lc '
set -e
git config --global user.email t@e.com; git config --global user.name t; git config --global init.defaultBranch main
mkdir -p ~/keepme && cd ~/keepme && git init -q . && echo x > README.md && git add -A && git commit -qm init
orca-projects add ~/keepme >/dev/null' >/dev/null
# The invariant that matters is the runtime's E2EE identity, not runtimeId --
# runtimeId is minted per process and changes on every restart, restore or not.
# The keypair lives in the profile (~/.config/orca/orca-e2ee-keypair.json), and
# it is what lets an already-paired phone reconnect.
pubkey() {
  docker exec "$1" bash -lc 'orca-pair --status' | jq -r .pairing.url | sed 's/.*code=//' | python3 -c "
import sys,base64,json
c=sys.stdin.read().strip(); c += '=' * (-len(c) % 4)
print(json.loads(base64.urlsafe_b64decode(c))['publicKeyB64'])"
}
key_a="$(pubkey "$A")"
echo "  A runtime key: ${key_a:0:16}..."

docker exec "$A" bash -lc 'orca-state save /state' | sed 's/^/  /'
docker rm -f "$A" >/dev/null
echo "  sandbox A destroyed"

# ---- B: fresh sandbox, same host directory ---------------------------------
docker run -d --name "$B" -v "$VOL:/state" --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null
install_kit "$B"

fresh="$(docker exec "$B" bash -lc 'ls ~/.config/orca 2>/dev/null | wc -l')"
[ "$fresh" = "0" ] || { echo "  FAIL: container B was not actually fresh" >&2; exit 1; }
echo "  B starts with no profile"

docker exec "$B" bash -lc 'orca-state auto-restore /state' | sed 's/^/  /'
start_runtime "$B"

key_b="$(pubkey "$B")"
echo "  B runtime key: ${key_b:0:16}..."

[ -n "$key_a" ] && [ "$key_a" = "$key_b" ] \
  && echo "  E2EE identity preserved -- an already-paired client reconnects" \
  || { echo "  FAIL: runtime keypair changed; every client would have to re-pair" >&2; exit 1; }

docker exec "$B" bash -lc 'test -f ~/.config/orca/orca-devices.json' \
  && echo "  paired-device registry restored" \
  || echo "  WARN: no orca-devices.json (nothing had paired yet, which is fine)"

projects="$(docker exec "$B" bash -lc 'orca-projects list' | tr -d ' ')"
echo "$projects" | grep -q '/home/agent/keepme' \
  && echo "  projects restored: $(echo "$projects" | tr '\n' ' ')" \
  || { echo "  FAIL: project list lost" >&2; echo "$projects" >&2; exit 1; }

# auto-restore must be a no-op the second time, or every restart clobbers state.
second="$(docker exec "$B" bash -lc 'orca-state auto-restore /state')"
echo "$second" | grep -q 'already exists' \
  && echo "  auto-restore is idempotent" \
  || { echo "  FAIL: auto-restore would overwrite a live profile" >&2; echo "$second" >&2; exit 1; }

echo "GATE 4: PASS"
