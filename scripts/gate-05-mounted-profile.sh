#!/usr/bin/env bash
# GATE 5 -- the profile lives on a host directory, so the sandbox is disposable.
#
# Stronger claim than gate 4: no snapshot, no restore step. Sandbox A binds
# ~/.config/orca to a mounted host directory and pairs; A is destroyed; a fresh
# sandbox B mounts the same directory and must come up as the SAME runtime
# identity, with the same projects, without anything being copied anywhere.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.185}"
A="orca-gate5a-$$"; B="orca-gate5b-$$"
TIMEOUT="${TIMEOUT:-180}"
HOSTDIR="$(mktemp -d)"

cleanup() { docker rm -f "$A" "$B" >/dev/null 2>&1 || true; rm -rf "$HOSTDIR"; }
trap cleanup EXIT

echo "GATE 5: host-mounted profile  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

boot() {                      # $1 = container name
  docker run -d --name "$1" -v "$HOSTDIR:/mnt/profile" \
    -e ORCA_PROFILE_DIR=/mnt/profile --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null
  for b in orca-serve orca-pair orca-projects orca-profile orca-state; do
    docker cp "kit/files/home/.local/bin/$b" "$1:/home/agent/.local/bin/$b"
  done
  docker exec -u 0 "$1" bash -lc 'chmod 0755 /home/agent/.local/bin/orca-* &&
                                  chown agent:agent /home/agent/.local/bin/orca-*'
  # The mount arrives owned by whoever created it on the host. Same fix the
  # docs tell a user to apply, applied here so the gate tests the interesting
  # part rather than re-discovering chown.
  docker exec -u 0 "$1" chown agent:agent /mnt/profile
  docker exec "$1" bash -lc 'orca-profile auto' | sed 's/^/    /'
  docker exec "$1" bash -lc 'orca-serve' >/dev/null
  docker exec -e TIMEOUT="$TIMEOUT" "$1" bash -lc 'orca-pair --status' >/dev/null || {
    echo "  FAIL: $1 never became ready" >&2
    docker exec "$1" bash -lc 'tail -30 ~/.local/state/orca/serve.log' >&2 || true; exit 1; }
}

pubkey() {
  docker exec "$1" bash -lc 'orca-pair --status' | jq -r .pairing.url | sed 's/.*code=//' | python3 -c "
import sys,base64,json
c=sys.stdin.read().strip(); c += '=' * (-len(c) % 4)
print(json.loads(base64.urlsafe_b64decode(c))['publicKeyB64'])"
}

# ---- A ---------------------------------------------------------------------
echo "  sandbox A:"
boot "$A"
echo "  A ready"

linked="$(docker exec "$A" bash -lc 'readlink ~/.config/orca')"
[ "$linked" = "/mnt/profile/orca" ] || {
  echo "  FAIL: ~/.config/orca is not bound to the mount (got '${linked}')" >&2; exit 1; }
echo "  ~/.config/orca -> ${linked}"

docker exec "$A" bash -lc '
set -e
git config --global user.email kit@example.com
git config --global user.name orca-kit
git config --global init.defaultBranch main
mkdir -p /home/agent/keepme && cd /home/agent/keepme
git init -q . && echo x > README.md && git add -A && git commit -qm init
' >/dev/null
docker exec "$A" bash -lc 'orca-projects add /home/agent/keepme' >/dev/null

key_a="$(pubkey "$A")"
echo "  A runtime key: ${key_a:0:16}..."

# Everything Orca wrote must be on the host side, not in the container layer.
docker exec "$A" bash -lc 'test -f /mnt/profile/orca/orca-e2ee-keypair.json' || {
  echo "  FAIL: the keypair is not in the mount" >&2; exit 1; }
echo "  keypair is on the mounted directory"

# Orca writes its project registry (profiles/local-default/orca-data.json)
# lazily and flushes on shutdown. `sbx rm` / `docker rm -f` is a SIGKILL, so
# stopping the runtime first is not optional -- see the assertion below.
docker exec "$A" bash -lc 'orca-serve stop' | sed 's/^/    /'
docker exec "$A" bash -lc 'test -s /mnt/profile/orca/profiles/local-default/orca-data.json' || {
  echo "  FAIL: nothing was flushed to the mount even after a clean stop" >&2; exit 1; }
echo "  registry flushed to the mount on clean stop"

docker rm -f "$A" >/dev/null
echo "  sandbox A destroyed -- no snapshot taken"

# ---- B: a different sandbox, same directory --------------------------------
echo "  sandbox B:"
boot "$B"
echo "  B ready"

key_b="$(pubkey "$B")"
echo "  B runtime key: ${key_b:0:16}..."
[ "$key_a" = "$key_b" ] || {
  echo "  FAIL: identity changed -- every paired client would have to re-pair" >&2
  echo "        A=$key_a" >&2; echo "        B=$key_b" >&2; exit 1; }
echo "  E2EE identity preserved with no restore step"

projects="$(docker exec "$B" bash -lc 'orca-projects list' | tr -d ' ')"
echo "$projects" | grep -q '/home/agent/keepme' || {
  echo "  FAIL: project list did not survive (got: ${projects})" >&2; exit 1; }
echo "  projects survived: /home/agent/keepme"

# Binding again must not disturb a live profile.
again="$(docker exec "$B" bash -lc 'orca-profile auto')"
echo "$again" | grep -q 'already bound' || {
  echo "  FAIL: re-binding did not detect the existing bind" >&2
  echo "$again" | sed 's/^/    /' >&2; exit 1; }
echo "  re-binding is idempotent"

echo "GATE 5: PASS"
