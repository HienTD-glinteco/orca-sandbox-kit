#!/usr/bin/env bash
# Per-worktree setup hook. Copy to <your-repo>/.orca/setup.sh and commit.
#
# Job: give this worktree a dev-server port nobody else in the container is using,
# and leave it in .env where the app will read it.
#
# Runs with CWD = the new worktree. Orca exports ORCA_ROOT_PATH (primary checkout)
# and ORCA_WORKSPACE_NAME (this workspace/branch).
set -euo pipefail

WORKTREE="$PWD"                       # do not rely on ORCA_WORKTREE_PATH; see below
ROOT="${ORCA_ROOT_PATH:-}"
NAME="${ORCA_WORKSPACE_NAME:-$(basename "$WORKTREE")}"
# One runtime can own several projects, and two projects can each have a
# worktree called "fix-login". Key the reservation by project as well, or the
# second one silently inherits the first one's port.
KEY="$(basename "${ROOT:-unknown}")/${NAME}"

PORT_BASE="${PREVIEW_PORT_BASE:-3100}"
PORT_END="${PREVIEW_PORT_END:-3119}"
LEDGER="${HOME}/.config/orca-kit/ports.tsv"

mkdir -p "$(dirname "$LEDGER")"
touch "$LEDGER"

port_free() {
  local p="$1"
  # Taken if some process listens on it, or another worktree already owns it.
  if command -v ss >/dev/null 2>&1 && ss -lnt "sport = :${p}" 2>/dev/null | grep -q LISTEN; then
    return 1
  fi
  awk -F'\t' -v p="$p" -v n="$KEY" '$2 == p && $1 != n { found = 1 } END { exit !found }' "$LEDGER" && return 1
  return 0
}

# Stable across re-runs: if this workspace already has a port, keep it.
PORT="$(awk -F'\t' -v n="$KEY" '$1 == n { print $2; exit }' "$LEDGER")"

if [ -z "$PORT" ]; then
  span=$(( PORT_END - PORT_BASE + 1 ))
  [ "$span" -gt 0 ] || { echo "setup: bad preview port range ${PORT_BASE}-${PORT_END}" >&2; exit 1; }
  # Hash the name for a stable starting point, then linear-probe. cksum collides;
  # probing is what actually guarantees uniqueness.
  h=$(printf '%s' "$KEY" | cksum | cut -d' ' -f1)
  for i in $(seq 0 $(( span - 1 ))); do
    cand=$(( PORT_BASE + ( (h + i) % span ) ))
    if port_free "$cand"; then PORT="$cand"; break; fi
  done
  [ -n "$PORT" ] && printf '%s\t%s\t%s\n' "$KEY" "$PORT" "$WORKTREE" >> "$LEDGER"
fi

if [ -z "$PORT" ]; then
  echo "setup: no free port in ${PORT_BASE}-${PORT_END} (${span} slots, all taken)." >&2
  echo "setup: widen the range in .env and republish it, or archive an idle worktree." >&2
  exit 1
fi

# --- .env ------------------------------------------------------------------
# Seed from the primary checkout when it has one, else the example.
if [ ! -f .env ]; then
  if [ -n "$ROOT" ] && [ -f "$ROOT/.env" ]; then cp "$ROOT/.env" .env
  elif [ -f .env.example ]; then cp .env.example .env
  else : > .env
  fi
fi

# Replace an existing PORT= line, or append one. A bare `sed -i s/^PORT=.*/` is
# a silent no-op when the key is absent -- the app then binds its default port
# and collides with every other worktree.
if grep -qE '^PORT=' .env; then
  sed -i -E "s|^PORT=.*|PORT=${PORT}|" .env
else
  printf 'PORT=%s\n' "$PORT" >> .env
fi

echo "orca-kit: workspace '${KEY}' -> PORT=${PORT}"

# --- your project setup goes below ----------------------------------------
# npm ci
# uv sync
