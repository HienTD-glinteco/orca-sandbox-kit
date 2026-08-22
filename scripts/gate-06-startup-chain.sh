#!/usr/bin/env bash
# GATE 6 -- the kit's OWN install/startup chain, exactly as spec.yaml declares it.
#
# Gates 1-5 call orca-serve directly, which is why none of them noticed that
# `orca-state auto-restore` exited 1 with the shipped default (ORCA_STATE_DIR
# empty) and took the rest of the startup chain down with it: no runtime, and
# no log to explain why. This gate runs what sbx runs.
#
# It reads spec.yaml rather than restating it, so a command added to the kit is
# covered here without anyone remembering to update this file.
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.187}"
NAME="orca-gate6-$$"
TIMEOUT="${TIMEOUT:-180}"

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "GATE 6: the kit's declared startup chain  (image=$IMAGE)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "  image not built -- run 'make template'" >&2; exit 1; }

# --- read the spec, do not paraphrase it ------------------------------------
plan="$(python3 - <<'PY'
import json, yaml
spec = yaml.safe_load(open('kit/spec.yaml'))
env = {k: str(v) for k, v in (spec.get('environment', {}).get('variables') or {}).items()}
setup = spec.get('setup', {}) or {}
def norm(c):
    cmd = c['command']
    return {'desc': c.get('description', ''), 'user': str(c.get('user', '1000')),
            'bg': bool(c.get('background', False)),
            'argv': cmd if isinstance(cmd, list) else ['/bin/bash', '-lc', cmd]}
print(json.dumps({'env': env,
                  'install': [norm(c) for c in (setup.get('install') or [])],
                  'startup': [norm(c) for c in (setup.get('startup') or [])]}))
PY
)"

echo "  spec declares $(echo "$plan" | jq '.install|length') install and $(echo "$plan" | jq '.startup|length') startup commands"

docker run -d --name "$NAME" --entrypoint bash "$IMAGE" -lc 'sleep 900' >/dev/null

# Static kit files land under $HOME with their mode NOT carried -- the spec says
# so, and one of its install commands exists to fix exactly that. Reproduce both
# halves, or the gate tests a permission state the real kit never has.
docker exec "$NAME" mkdir -p /home/agent/.local/bin /home/agent/.local/libexec
docker cp kit/files/home/.local/bin/.      "$NAME:/home/agent/.local/bin/"
docker cp kit/files/home/.local/libexec/.  "$NAME:/home/agent/.local/libexec/"
docker exec -u 0 "$NAME" bash -lc 'chmod 0644 /home/agent/.local/bin/orca-* &&
                                   chown -R agent:agent /home/agent/.local'

envargs=()
while IFS=$'\t' read -r k v; do envargs+=(-e "${k}=${v}"); done \
  < <(echo "$plan" | jq -r '.env | to_entries[] | "\(.key)\t\(.value)"')
echo "  env from the spec: $(echo "$plan" | jq -r '.env | keys | join(", ")')"

run_phase() {                       # $1 = install|startup
  local n i desc user bg
  n="$(echo "$plan" | jq ".${1} | length")"
  for i in $(seq 0 $((n - 1))); do
    desc="$(echo "$plan" | jq -r ".${1}[$i].desc")"
    user="$(echo "$plan" | jq -r ".${1}[$i].user")"
    bg="$(echo "$plan"   | jq -r ".${1}[$i].bg")"
    mapfile -t argv < <(echo "$plan" | jq -r ".${1}[$i].argv[]")

    if [ "$bg" = "true" ]; then
      docker exec -d -u "$user" "${envargs[@]}" "$NAME" "${argv[@]}"
      printf '    %-58s %s\n' "$desc" "(background)"
      continue
    fi

    # A blocking startup command that fails takes the rest of the chain with
    # it. That is the whole point of this gate.
    if out="$(docker exec -u "$user" "${envargs[@]}" "$NAME" "${argv[@]}" 2>&1)"; then
      printf '    %-58s %s\n' "$desc" "ok"
      # Not `[ -n "$out" ] && echo ...`: as the last statement in the loop it
      # returns 1 when the output is empty, and `set -e` then kills the gate
      # after the phase that happened to end quietly. Which it did.
      if [ -n "$out" ]; then echo "$out" | sed 's/^/        /'; fi
    else
      printf '    %-58s %s\n' "$desc" "FAILED"
      echo "$out" | sed 's/^/        /' >&2
      echo "  FAIL: blocking ${1} command exited non-zero on the kit's own defaults." >&2
      echo "        sbx stops here, so nothing after it runs." >&2
      exit 1
    fi
  done
}

echo "  install:"; run_phase install
echo "  startup:"; run_phase startup

# --- and the thing the chain exists to produce ------------------------------
if ! ready="$(docker exec -e TIMEOUT="$TIMEOUT" "$NAME" bash -lc 'orca-pair --status' 2>&1)"; then
  echo "  FAIL: the chain completed but no runtime came up" >&2
  echo "$ready" | sed 's/^/    /' >&2
  docker exec "$NAME" bash -lc 'tail -30 ~/.local/state/orca/serve.log 2>/dev/null || echo "(no log)"' >&2
  exit 1
fi
echo "  runtime ready: $(echo "$ready" | jq -r .boundEndpoint), pairing $(echo "$ready" | jq -r .pairing.available)"

# Startup commands rerun on every container restart. Rerun the blocking ones.
echo "  rerunning the chain (container restart):"
run_phase startup
docker exec "$NAME" bash -lc 'orca-pair --status' >/dev/null || {
  echo "  FAIL: the runtime did not survive a second pass of the startup chain" >&2; exit 1; }
echo "  runtime survived a second pass"

echo "GATE 6: PASS"
