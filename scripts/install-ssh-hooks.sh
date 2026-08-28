#!/usr/bin/env bash
# Wire up lazy-wake SSH so `ssh box1.sbx` boots a stopped sandbox before
# dialing it. Run on the HOST, after `sbx setup ssh` (make ssh-setup does
# both, in order -- see GUIDE.md §5).
#
# `sbx setup ssh` owns and REWRITES a `Host *.sbx` block in ~/.ssh/config on
# every run. Our `Match host *.sbx exec "~/bin/sbx-up %h"` block has to sit
# ABOVE that block (ssh_config uses first-match-wins) and has to survive sbx
# rewriting its own block below it. So: idempotent, marker-delimited, and
# inserted right before the first `Host *.sbx` line.
#
# sbx's SSH support is young and the doc this is built from calls out that its
# command surface has moved before -- if `sbx setup ssh` no longer produces a
# `Host *.sbx` line, this script still installs the helper scripts and appends
# the Match block at the top of the file, but says so loudly. Check the
# printed section by hand.
set -euo pipefail

SSH_CONFIG="${HOME}/.ssh/config"
BIN_DIR="${HOME}/bin"
BEGIN_MARK="# BEGIN orca-pool sbx-up hook (managed by scripts/install-ssh-hooks.sh -- edit that script, not this block)"
END_MARK="# END orca-pool sbx-up hook"

mkdir -p "$(dirname "$SSH_CONFIG")" "$BIN_DIR"
[ -f "$SSH_CONFIG" ] || : > "$SSH_CONFIG"

# --- helper script ------------------------------------------------------------
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cp "${here}/bin/sbx-up" "${BIN_DIR}/sbx-up"
chmod 0755 "${BIN_DIR}/sbx-up"
echo "installed ${BIN_DIR}/sbx-up"

# --- ssh config block ---------------------------------------------------------
if grep -qF "$BEGIN_MARK" "$SSH_CONFIG" 2>/dev/null; then
  echo "install-ssh-hooks: ~/.ssh/config already has the hook -- leaving it alone"
else
  block="$(cat <<EOF
${BEGIN_MARK}
Match host *.sbx exec "~/bin/sbx-up %h"
    ConnectTimeout 90
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 12h
    ServerAliveInterval 60
${END_MARK}
EOF
)"

  if grep -qE '^[[:space:]]*Host[[:space:]]+\*\.sbx([[:space:]]|$)' "$SSH_CONFIG"; then
    tmp="$(mktemp)"
    awk -v block="$block" '
      !inserted && /^[[:space:]]*Host[[:space:]]+\*\.sbx([[:space:]]|$)/ {
        print block; print ""; inserted = 1
      }
      { print }
    ' "$SSH_CONFIG" > "$tmp"
    mv "$tmp" "$SSH_CONFIG"
    echo "install-ssh-hooks: inserted the hook above sbx's \"Host *.sbx\" block"
  else
    echo "install-ssh-hooks: WARNING -- no \"Host *.sbx\" line found in ${SSH_CONFIG}." >&2
    echo "  Either 'sbx setup ssh' has not run yet, or this sbx version writes a" >&2
    echo "  different block shape. Appending the hook at the top of the file --" >&2
    echo "  check by hand that it still ends up ABOVE whatever sbx owns." >&2
    printf '%s\n\n%s' "$block" "$(cat "$SSH_CONFIG")" > "$SSH_CONFIG"
  fi
fi

chmod 600 "$SSH_CONFIG"

echo
echo "--- relevant section of ${SSH_CONFIG} (check this by hand) ---"
awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
  $0==b { p=1 }
  p { print }
  $0==e { print ""; exit }
' "$SSH_CONFIG"
