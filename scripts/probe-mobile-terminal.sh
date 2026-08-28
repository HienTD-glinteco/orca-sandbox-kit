#!/usr/bin/env bash
# Probe the runtime tail buffer that Orca's mobile app reads from.
#
# Why: the mobile chat pane IS a terminal, fed by `terminal.subscribe`, which is
# fed by `runtime.onPtyData` -- the SAME source as `terminal.read`. The desktop
# renderer is fed by a DIFFERENT path. So a session that renders on the desktop
# but stays blank on the phone is explained by an empty runtime tail, and this
# script reads that tail directly. No phone involved.
#
# Prior art for the exact failure shape: stablyai/orca
# `mobile/terminal-output-streaming-findings.md` (2026-04-28).
#
#   bash scripts/probe-mobile-terminal.sh
#
# Writes everything under diagnostics/ (gitignored). Run it while a
# sandbox-backed session IS showing output in the desktop UI.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${here}/diagnostics"
mkdir -p "$out"

# --- locate the AppImage -----------------------------------------------------
APPIMAGE="${ORCA_APPIMAGE:-}"
if [ -z "$APPIMAGE" ]; then
  pid="$(pgrep -f '/orca-ide' | head -1 || true)"
  if [ -n "$pid" ] && [ -r "/proc/$pid/environ" ]; then
    APPIMAGE="$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^APPIMAGE=//p' | head -1)"
  fi
fi
if [ -z "$APPIMAGE" ]; then
  APPIMAGE="$(ls -1 "$HOME"/Applications/orca*.AppImage "$HOME"/orca*.AppImage \
                     "$HOME"/Downloads/orca*.AppImage 2>/dev/null | head -1)"
fi
if [ -z "$APPIMAGE" ] || [ ! -f "$APPIMAGE" ]; then
  echo "Could not find the Orca AppImage." >&2
  echo "Re-run as: ORCA_APPIMAGE=/path/to/orca.AppImage bash $0" >&2
  exit 1
fi
echo "AppImage: $APPIMAGE"

# Why: in CLI mode the AppImage runs as plain node (ELECTRON_RUN_AS_NODE=1), so
# any Electron-only flag reaching it (--no-sandbox) is a "bad option" to node and
# the CLI exits 9 before running. That flag is injected by the AppImage's own
# AppRun / the environment, not by this script -- so strategy B below bypasses
# AppRun entirely by extracting the image and exec'ing the inner binary with an
# APPDIR we control.
CLI_BOOT='(async()=>{try{const path=require("path");const appDir=process.env.APPDIR;if(!appDir){console.error("Orca AppImage runtime did not set APPDIR.");process.exit(1);}const cli=path.join(appDir,"resources","app.asar.unpacked","out","cli","index.js");await Promise.resolve(require(cli).main(process.argv.slice(1)));}catch(e){console.error(e&&e.stack?e.stack:String(e));process.exit(1);}})();'

env | grep -iE 'electron|appimage|^QT_|no.sandbox' | sed 's/=.*/=<redacted>/' > "${out}/env-suspects.txt" 2>/dev/null || true

EXTRACT_DIR=""
STRATEGY=""

orca_cli() {
  if [ "$STRATEGY" = "extracted" ]; then
    env -u ELECTRON_EXTRA_LAUNCH_ARGS -u NODE_OPTIONS -u NODE_REPL_EXTERNAL_MODULE \
      ELECTRON_RUN_AS_NODE=1 APPDIR="$EXTRACT_DIR" \
      "$EXTRACT_DIR/orca-ide" -e "$CLI_BOOT" -- "$@"
  else
    env -u ELECTRON_EXTRA_LAUNCH_ARGS -u NODE_OPTIONS -u NODE_REPL_EXTERNAL_MODULE \
      ELECTRON_RUN_AS_NODE=1 \
      "$APPIMAGE" -e "$CLI_BOOT" -- "$@"
  fi
}

# Why: "Unknown command" is the CLI *answering*, so it proves the invocation
# strategy works. Only a non-JSON (or empty) stdout means we never booted it.
booted() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null; }

# --- pick a working strategy -------------------------------------------------
echo "== probing CLI invocation =="
STRATEGY="appimage"
orca_cli worktree list --json > "${out}/_probe.json" 2> "${out}/_probe.err"
if booted "${out}/_probe.json"; then
  echo "  strategy: AppImage direct (AppRun did not inject flags)"
else
  echo "  AppImage direct failed:"; sed -n '$p' "${out}/_probe.err" | sed 's/^/    /'
  echo "  extracting the AppImage to bypass AppRun (this takes a moment)..."
  EXTRACT_DIR="${out}/.appimage-root"
  # Why: the extraction is ~400MB; reuse it across runs instead of paying it
  # again every probe. Delete the dir by hand to force a re-extract.
  if [ -x "$EXTRACT_DIR/orca-ide" ]; then
    echo "  reusing existing extraction at $EXTRACT_DIR"
  else
    rm -rf "$EXTRACT_DIR" "${out}/squashfs-root"
    ( cd "$out" && "$APPIMAGE" --appimage-extract > /dev/null 2>&1 ) || true
    if [ -d "${out}/squashfs-root" ]; then mv "${out}/squashfs-root" "$EXTRACT_DIR"; fi
  fi
  if [ ! -x "$EXTRACT_DIR/orca-ide" ]; then
    echo "  extraction failed -- no $EXTRACT_DIR/orca-ide" >&2
    echo "  (is 'orca-ide' the inner binary name? contents:)" >&2
    ls "$EXTRACT_DIR" 2>/dev/null | head -20 >&2
    exit 1
  fi
  STRATEGY="extracted"
  orca_cli worktree list --json > "${out}/_probe.json" 2> "${out}/_probe.err"
  if booted "${out}/_probe.json"; then
    echo "  strategy: extracted binary (AppRun bypassed)"
  else
    echo "  extracted binary also failed:" >&2
    sed -n '1,10p' "${out}/_probe.err" | sed 's/^/    /' >&2
    exit 1
  fi
fi

run() { # run <name> <args...>
  local name="$1"; shift
  echo "--- $name: orca $*"
  orca_cli "$@" > "${out}/${name}.json" 2> "${out}/${name}.err"
  local rc=$?
  echo "    exit=$rc  bytes=$(wc -c < "${out}/${name}.json" 2>/dev/null || echo 0)"
  if [ $rc -ne 0 ]; then sed -n '1,5p' "${out}/${name}.err" | sed 's/^/    /'; fi
  return 0
}

echo "== inventory =="
run worktree-list  worktree list --json
run terminal-list  terminal list --json

# --- per-terminal tails ------------------------------------------------------
mapfile -t handles < <(python3 - "${out}/terminal-list.json" <<'PY' 2>/dev/null || true
import json,sys
def walk(node):
    if isinstance(node,dict):
        h=node.get("handle") or node.get("terminal")
        if isinstance(h,str) and h:
            yield h
        for v in node.values():
            yield from walk(v)
    elif isinstance(node,list):
        for v in node:
            yield from walk(v)
try:
    data=json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
seen=set()
for h in walk(data):
    if h not in seen:
        seen.add(h); print(h)
PY
)

echo "== ${#handles[@]} terminal handle(s) =="
i=0
for h in "${handles[@]}"; do
  i=$((i+1))
  safe="$(printf '%s' "$h" | tr -c 'A-Za-z0-9_.-' '_')"
  run "term-${i}-${safe}-show" terminal show --terminal "$h" --json
  run "term-${i}-${safe}-read" terminal read --terminal "$h" --limit 200 --json
done

echo
echo "Wrote ${#handles[@]} terminal(s) + inventory to: $out"
echo "NOTE: terminal tails can contain whatever was on screen. Review before sharing."
