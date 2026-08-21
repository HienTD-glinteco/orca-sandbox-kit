#!/usr/bin/env bash
# Per-worktree archive hook. Copy to <your-repo>/.orca/archive.sh and commit.
# Runs just before the worktree is destroyed -- release the port it owned,
# otherwise the ledger fills up and new worktrees start failing to get one.
set -euo pipefail

NAME="${ORCA_WORKSPACE_NAME:-$(basename "$PWD")}"
KEY="$(basename "${ORCA_ROOT_PATH:-unknown}")/${NAME}"
LEDGER="${HOME}/.config/orca-kit/ports.tsv"

[ -f "$LEDGER" ] || exit 0

tmp="$(mktemp)"
awk -F'\t' -v n="$KEY" '$1 != n' "$LEDGER" > "$tmp"
mv "$tmp" "$LEDGER"
echo "orca-kit: released port reservation for '${KEY}'"
