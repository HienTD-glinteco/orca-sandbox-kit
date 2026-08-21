#!/usr/bin/env bash
# Create N agent sessions in one call. Runs on the HOST (uses `sbx exec`).
#
#   scripts/fanout.sh fix-login "fix the login redirect" \
#                     tidy-tests "split the slow integration tests"
#
# Each pair is <worktree-name> <prompt>. Names become branch names, so prefix
# them if several people share one runtime: leave a name blank and Orca picks a
# sea-creature name, and two people generating names independently will collide
# on push eventually.
set -euo pipefail

SANDBOX="${SANDBOX:-orca}"
AGENT="${AGENT:-claude}"
# Orca resolves the repo from the working directory. `sbx exec` starts in the
# sandbox workspace, which is usually right; set REPO to cd somewhere else.
REPO="${REPO:-}"

[ $(( $# % 2 )) -eq 0 ] && [ $# -gt 0 ] || {
  echo "usage: [SANDBOX=name] [REPO=/path] $0 <name> <prompt> [<name> <prompt> ...]" >&2; exit 1; }

command -v sbx >/dev/null || { echo "sbx not found -- run this on the host, not inside the sandbox" >&2; exit 1; }

while [ $# -gt 0 ]; do
  name="$1"; prompt="$2"; shift 2
  echo "==> $name"
  cmd="orca worktree create --name \"$name\" --agent \"$AGENT\" --setup run --prompt \"$prompt\" --json"
  [ -n "$REPO" ] && cmd="cd \"$REPO\" && $cmd"
  sbx exec "$SANDBOX" -- bash -lc "$cmd" \
    | jq -r '.result.worktree.path // "(created)"' || echo "  failed: $name"
done

echo
sbx exec "$SANDBOX" -- orca worktree ps 2>/dev/null || true
