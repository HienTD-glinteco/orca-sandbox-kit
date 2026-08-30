#!/usr/bin/env bash
# Bring an ALREADY-CREATED sandbox up to a paired Orca runtime, in one command.
#
#   scripts/setup-sandbox.sh <sandbox> [host-port]
#   make setup SANDBOX=<sandbox> [PORT=6769]
#
# For a sandbox that was not created with `--kit ./kit/` -- a plain
# `sbx create shell` box, or one from an older kit. `--kit` is create-time and
# `sbx kit add` refuses a kit with static files or startup commands, so the
# documented answer used to be "recreate the sandbox". This does the same work
# with `sbx cp` + `sbx exec` instead, and ends by pairing both clients.
#
# Idempotent end to end: install-orca.sh exits 0 when the version is already
# there, copying the helpers is a copy, and the pairing step reuses the host
# port it published last time.
#
# What this does NOT install: the agent binary. Orca finds an agent by its name
# on PATH, and which one is yours to pick -- see the note it prints at the end.
set -uo pipefail

SANDBOX="${1:-}"
PORT="${2:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die()  { echo "setup-sandbox: $*" >&2; exit 1; }
step() { printf '\n== %s ==\n' "$1"; }

[ -n "$SANDBOX" ] || die "usage: scripts/setup-sandbox.sh <sandbox> [host-port]"
command -v sbx >/dev/null || die "sbx is not on PATH (this script runs on the HOST)"

in_box() { sbx exec "$SANDBOX" -- bash -lc "$1"; }

step "sandbox ${SANDBOX}"
sbx ls 2>/dev/null | grep -qw "$SANDBOX" || die "no sandbox named '${SANDBOX}'"
sbx start "$SANDBOX" >/dev/null 2>&1 || true
base="$(in_box '. /etc/os-release; echo "$ID-$VERSION_ID"' 2>/dev/null | tr -d '\r')"
echo "  base: ${base:-unknown}"

# Why this comes FIRST, before anything is installed: sbx stops a sandbox when
# nothing is using it and exposes no idle setting -- neither `sbx run --detached`
# nor a background `sbx exec` holds it, and neither does an open SSH session.
# Only an attached agent session was observed to. A box that stops mid-install
# comes back as a fresh container, and measuring that from the outside is
# genuinely confusing: `sbx ls` says "running" (of the NEW container), the log
# still ends at a healthy ready block, and the port answers with a reset.
step "holding ${SANDBOX} up"
if command -v tmux >/dev/null; then
  make -C "$HERE" --no-print-directory up SANDBOX="$SANDBOX" || echo "  note: could not hold it up"
else
  echo "  tmux not installed -- ${SANDBOX} will stop when idle and take the"
  echo "  runtime with it. Install tmux, or keep 'sbx run --name ${SANDBOX}'"
  echo "  open in another terminal for as long as you use this sandbox."
fi

# --- network policy ----------------------------------------------------------
# Global, not per-sandbox: a box created without the kit never got the kit's
# allow-list, and install-orca.sh cannot fetch the release without it.
step "network policy"
sbx policy allow network github.com,objects.githubusercontent.com,registry.npmjs.org,api.anthropic.com \
  && echo "  allowed (or already allowed)" \
  || echo "  note: policy command failed -- if the download below 403s, this is why"

# --- base tools --------------------------------------------------------------
# Why explicitly: the kit's package lists omit curl/jq for Ubuntu 26.04 with the
# note "already in the base image" -- true for docker/sandbox-templates:*, not
# for a plain shell sandbox. install-orca.sh downloads with curl, and orca-pair
# parses the readiness contract with jq, so both must exist before either runs.
step "base tools (curl, jq)"
missing="$(in_box 'for c in curl jq; do command -v $c >/dev/null || printf "%s " $c; done' | tr -d '\r')"
if [ -n "${missing// /}" ]; then
  echo "  installing:${missing%% }"
  in_box "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
          sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ${missing}" \
    || die "could not install:${missing}
  If sudo asked for a password, install them by hand and re-run."
else
  echo "  already present"
fi

# --- installer + package lists ----------------------------------------------
step "copying the installer into ${SANDBOX}"
in_box 'mkdir -p ~/.local/bin ~/.local/libexec/packages' || die "could not create ~/.local"
sbx cp "${HERE}/kit/files/home/.local/libexec/install-orca.sh" \
       "${SANDBOX}:/home/agent/.local/libexec/install-orca.sh" || die "sbx cp failed"
for f in "${HERE}"/kit/files/home/.local/libexec/packages/*.txt; do
  sbx cp "$f" "${SANDBOX}:/home/agent/.local/libexec/packages/$(basename "$f")" || die "sbx cp failed"
done
echo "  installer + $(ls "${HERE}"/kit/files/home/.local/libexec/packages/*.txt | wc -l) package list(s)"

# --- Orca --------------------------------------------------------------------
# ~200 MB plus the Electron runtime dependencies; minutes on a cold box, and a
# no-op once the pinned version is in place.
step "installing Orca (this takes a few minutes the first time)"
in_box 'sudo -n bash /home/agent/.local/libexec/install-orca.sh' \
  || die "install-orca.sh failed.
  Read the last line above before re-running:
    curl: (56) / (18) / 'unexpected eof'  the download was cut mid-stream. It
        retries and resumes now, so just re-run this command.
    sha256sum: WARNING                    a truncated or wrong asset; re-run.
    'error while loading shared libraries' a missing library -- run
        scripts/find-missing-libs.sh for ${base} and extend
        kit/files/home/.local/libexec/packages/.
  This script is idempotent; re-running it skips everything already done."

# --- helpers -----------------------------------------------------------------
# Delegated to sync-scripts so the list of helpers lives in exactly one place.
step "syncing the orca-* helpers"
make -C "$HERE" --no-print-directory sync-scripts SANDBOX="$SANDBOX" || die "sync-scripts failed"

# --- runtime -----------------------------------------------------------------
# No kit means no startup command, so nothing starts this for us -- here, and
# again after every `sbx stop`. orca-serve exits 0 when one is already running.
step "starting the runtime"
in_box 'orca-serve' || die "orca-serve failed -- see: make logs SANDBOX=${SANDBOX}"

# --- agent check --------------------------------------------------------------
agents="$(in_box 'for c in claude opencode pi; do command -v $c >/dev/null && printf "%s " $c; done' | tr -d '\r')"
if [ -z "${agents// /}" ]; then
  cat <<EOF

  NOTE: no agent binary on PATH in this sandbox (looked for claude, opencode, pi).
  Orca finds an agent by name, so a worktree created with --agent claude will
  start and then sit at that agent's own login prompt. Either install one, or
  create the first worktree without an agent:
      sbx exec ${SANDBOX} -- orca worktree create --name t1 --setup run
EOF
else
  echo "  agents available:${agents%% }"
fi

# --- pair ---------------------------------------------------------------------
[ "${NO_PAIR:-0}" = "1" ] && { echo; echo "Setup done. Pair with: make pair-all SANDBOX=${SANDBOX}"; exit 0; }
exec bash "${HERE}/scripts/pair-sandbox.sh" "$SANDBOX" "$PORT"
