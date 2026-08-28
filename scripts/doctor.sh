#!/usr/bin/env bash
# Sandbox-side health check. Runs INSIDE the sandbox:
#   sbx exec <sandbox> -- bash -s < scripts/doctor.sh
# (or `make doctor`). Everything it checks is a failure mode this kit has hit.
set -uo pipefail

ok()   { printf '  \033[32mok\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILED=1; }
FAILED=0

PREFIX="${ORCA_PREFIX:-/opt/orca}"
PORT="${ORCA_PORT:-6768}"
LOG="${HOME}/.local/state/orca/serve.log"

echo "install"
if [ -x "${PREFIX}/squashfs-root/AppRun" ]; then
  ok "orca $(cat "${PREFIX}/VERSION" 2>/dev/null || echo '(no VERSION file)') at ${PREFIX}"
else
  bad "no Orca at ${PREFIX} -- the template did not bake it and setup.install did not run"
fi

if [ -d "${PREFIX}/squashfs-root" ]; then
  mode="$(stat -c %a "${PREFIX}/squashfs-root")"
  owner="$(stat -c %U "${PREFIX}/squashfs-root")"
  [ "$owner" = "root" ] && ok "install is root-owned (service user cannot replace it)" \
                        || warn "install owned by ${owner}; upstream wants it root-owned"
  case "$mode" in
    7[0-7][0-7]) [ "${mode:1:1}" = "0" ] && bad "squashfs-root is ${mode}: unreadable by this user (--appimage-extract default)" \
                                        || ok "squashfs-root mode ${mode}" ;;
    *) warn "squashfs-root mode ${mode}" ;;
  esac
  missing="$(ldd "${PREFIX}/squashfs-root/orca-ide" 2>/dev/null | grep -c 'not found')"
  [ "${missing:-0}" = "0" ] && ok "no missing shared libraries" || bad "${missing} shared libraries missing"
  cs="${PREFIX}/squashfs-root/chrome-sandbox"
  if [ -f "$cs" ]; then
    [ -u "$cs" ] && ok "chrome-sandbox is setuid (embedded browser works non-root)" \
                 || warn "chrome-sandbox is not setuid -- the embedded browser may fail"
  fi
fi

for b in orca-serve orca-pair; do
  if [ -x "${HOME}/.local/bin/${b}" ]; then ok "${b} installed"
  elif [ -f "${HOME}/.local/bin/${b}" ]; then bad "${b} exists but is not executable (kit chmod step did not run)"
  else bad "${b} missing"; fi
done

echo
echo "agents"
for b in claude opencode pi omp codex; do
  path="$(command -v "$b" 2>/dev/null || true)"
  [ -n "$path" ] && ok "${b} -> ${path}"
done
command -v claude >/dev/null || bad "claude not on PATH -- Orca finds agents by binary name"

echo
echo "projects"
if [ -s "${HOME}/.config/orca-kit/projects.txt" ]; then
  while read -r p; do
    [ -n "$p" ] || continue
    [ -d "$p/.git" ] && ok "${p}" || bad "${p} listed but not a git repo (mounted?)"
  done < "${HOME}/.config/orca-kit/projects.txt"
else
  warn "no projects registered -- 'orca-projects add <path>'"
fi
ledger="${HOME}/.config/orca-kit/ports.tsv"
if [ -s "$ledger" ]; then
  rows=$(grep -c . "$ledger"); uniq_ports=$(cut -f2 "$ledger" | sort -u | grep -c .)
  [ "$rows" = "$uniq_ports" ] && ok "${rows} preview port reservation(s), all distinct" \
                              || bad "port ledger has duplicates -- two worktrees share a port"
fi

echo
echo "profile"
# `sbx exec` does not inherit the sandbox's kit environment -- ORCA_STATE_DIR and
# ORCA_PROFILE_DIR are set for the agent session and the startup commands, not
# for an exec. So report what is true on disk and treat the variables as a hint,
# not as the answer.
[ -n "${ORCA_PROFILE_DIR:-}${ORCA_STATE_DIR:-}" ] || \
  echo "  note: run under 'sbx exec', which does not see the kit's environment;"
[ -n "${ORCA_PROFILE_DIR:-}${ORCA_STATE_DIR:-}" ] || \
  echo "        the checks below read the filesystem instead of ORCA_*_DIR."
if [ -L "${HOME}/.config/orca" ]; then
  target="$(readlink "${HOME}/.config/orca")"
  if [ -d "$target" ] && [ -w "$target" ]; then
    ok "profile is on a mount: ${target} -- this sandbox is disposable"
  else
    bad "profile points at ${target}, which is missing or not writable"
  fi
elif [ -n "${ORCA_PROFILE_DIR:-}" ]; then
  bad "ORCA_PROFILE_DIR=${ORCA_PROFILE_DIR} is set but the profile is not bound -- run 'orca-profile bind'"
else
  warn "profile is inside the sandbox -- 'sbx rm' takes it"
  echo "        If you did set ORCA_PROFILE_DIR at create time, the bind did not"
  echo "        happen: check 'orca-profile status' in an agent session, where the"
  echo "        variable is actually visible."
fi
echo "  reminder: run 'orca-serve stop' before 'sbx rm'. Orca flushes its"
echo "  project registry on shutdown; a kill loses whatever was still buffered."

echo
echo "state"
if [ -n "${ORCA_STATE_DIR:-}" ]; then
  if [ -d "$ORCA_STATE_DIR" ]; then
    n=$(ls -1 "$ORCA_STATE_DIR"/orca-state-*.tgz 2>/dev/null | wc -l)
    [ "$n" -gt 0 ] && ok "ORCA_STATE_DIR=${ORCA_STATE_DIR} (${n} snapshot(s))" \
                   || warn "ORCA_STATE_DIR=${ORCA_STATE_DIR} has no snapshot yet -- 'orca-state save'"
    [ -w "$ORCA_STATE_DIR" ] || bad "${ORCA_STATE_DIR} is not writable by $(id -un)"
  else
    bad "ORCA_STATE_DIR=${ORCA_STATE_DIR} does not exist -- mount it at create time"
  fi
else
  warn "no ORCA_STATE_DIR visible here (an 'sbx exec' does not inherit it)"
  echo "        Snapshots are only configured if you set it at create time; check"
  echo "        with 'sbx exec -it orca -- printenv ORCA_STATE_DIR' or in the agent."
fi

echo
echo "orca version"
if command -v orca-upgrade >/dev/null 2>&1; then
  out="$(orca-upgrade check 2>/dev/null)" && ok "$(echo "$out" | tr '\n' ' ')" \
    || warn "$(echo "$out" | tr '\n' ' ')"
else
  warn "orca-upgrade not installed"
fi

echo
echo "identity"
[ "$(id -u)" != "0" ] && ok "running as $(id -un) (uid $(id -u)) -- Chromium keeps its sandbox" \
                      || bad "running as root; Orca would need --no-sandbox before 'serve'"

echo
echo "runtime"
if pgrep -u "$(id -u)" -f "${PREFIX}/squashfs-root" >/dev/null 2>&1; then
  ok "runtime process is up"
  # Not `jq -R ... fromjson`: with raw input jq turns a multi-byte character
  # that straddles its read buffer into U+FFFD, and the readiness line is ~7 KB
  # of mostly multi-byte block glyphs. Pre-filter with grep, parse real JSON.
  ready="$(grep -a 'orca_server_ready' "$LOG" 2>/dev/null | tail -20 | while IFS= read -r l; do
             printf '%s\n' "$l" | jq -ce 'select(.type=="orca_server_ready" and .schemaVersion==1)' 2>/dev/null || true
           done | tail -1)"
  if [ -n "$ready" ]; then
    adv="$(echo "$ready" | jq -r .advertisedEndpoint)"
    ok "ready: bound $(echo "$ready" | jq -r .boundEndpoint), advertised ${adv}"
    [ "$(echo "$ready" | jq -r .pairing.available)" = "true" ] \
      && ok "pairing available" \
      || bad "pairing unavailable: $(echo "$ready" | jq -r '.pairing.reason // "?"')"
    case "$adv" in
      *127.0.0.1*|*localhost*) warn "advertised ${adv} -- only a client on the host itself can pair; 'orca-pair --set <lan-ip>:${PORT}'" ;;
    esac
  else
    warn "no readiness block in ${LOG} yet"
  fi
  n="$(orca worktree list --json 2>/dev/null | jq -r '.result.worktrees | length' 2>/dev/null)"
  [ -n "${n:-}" ] && [ "$n" != "null" ] && ok "${n} worktree(s)"
else
  warn "runtime not running -- nothing answers on the pairing port until it is"
  echo "        Start it: 'orca-serve'. Expected right after 'make down'."
fi

echo
echo "egress"
probe() {
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$2" 2>/dev/null || echo 000)"
  case "$code" in
    000) warn "$1 unreachable (connection failed)" ;;
    403) warn "$1 -> 403 (check 'sbx policy log' on the host; may be a network-policy block)" ;;
    *)   ok "$1 -> $code" ;;
  esac
}
probe "api.anthropic.com"   "https://api.anthropic.com/v1/models"
probe "registry.npmjs.org"  "https://registry.npmjs.org/"
probe "github.com"          "https://github.com/"
code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 https://us.i.posthog.com/ 2>/dev/null || echo 000)"
[ "$code" = "200" ] && warn "telemetry endpoint reachable -- the kit's deny rule is not in effect" \
                    || ok "telemetry blocked (expected; the log noise is harmless)"

echo
echo "host-side reminders (run these on your machine, not here)"
echo "    sbx ports <sandbox> --publish ${PORT}:${PORT}/tcp"
echo "    sbx run claude ~/proj-a ~/proj-b ~/ref:ro    # mount several projects at create time"
echo "    sbx policy log        # why a request was refused"
echo
[ "$FAILED" = "0" ] && echo "doctor: no blocking problems" || { echo "doctor: blocking problems above"; exit 1; }
