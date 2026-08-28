#!/usr/bin/env bash
# Host-side pool health check. Run via `make doctor` (BOXES/CPUS come from the
# Makefile) or directly: BOXES="box1 box2" CPUS=4 ./scripts/doctor.sh
#
# Unlike the old kit's doctor (which ran INSIDE the sandbox and checked Orca's
# own install), this one runs on the HOST -- there is no Orca install to check
# inside a sandbox anymore. It checks the one thing that actually caused the
# original incident (GUIDE.md §2): unbudgeted CPU, plus the one moving part
# unique to this topology (lazy-wake SSH).
set -uo pipefail

ok()   { printf '  \033[32mok\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILED=1; }
FAILED=0

BOXES="${BOXES:-box1 box2 box3}"
CPUS="${CPUS:-4}"

echo "tools"
command -v sbx >/dev/null 2>&1 && ok "sbx on PATH ($(sbx version 2>/dev/null | head -1 || echo '?'))" \
                                || bad "sbx not on PATH -- this all runs on the host, not in a sandbox"
command -v jq  >/dev/null 2>&1 && ok "jq on PATH" || bad "jq missing -- bin/sbx-up needs it"
[ -x "${HOME}/bin/sbx-up" ] && ok "~/bin/sbx-up installed" || bad "~/bin/sbx-up missing -- run 'make ssh-setup'"
grep -q "BEGIN orca-pool sbx-up hook" "${HOME}/.ssh/config" 2>/dev/null \
  && ok "lazy-wake hook present in ~/.ssh/config" \
  || bad "no lazy-wake hook in ~/.ssh/config -- run 'make ssh-setup'"

echo
echo "sizing (the original incident's root cause)"
n_boxes="$(echo "$BOXES" | wc -w)"
budget=$(( CPUS * n_boxes ))
host_cpus="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 0)"
if [ "$host_cpus" -gt 0 ]; then
  if [ "$budget" -ge "$host_cpus" ]; then
    bad "${n_boxes} box(es) x ${CPUS} vCPU = ${budget}, >= this host's ${host_cpus} cores -- no headroom for the host or Orca. This is the exact misconfiguration that caused the original hang (GUIDE.md §2)."
  else
    ok "${n_boxes} box(es) x ${CPUS} vCPU = ${budget} of ${host_cpus} host cores -- headroom left"
  fi
else
  warn "could not read host core count"
fi

echo
echo "pool"
if command -v sbx >/dev/null 2>&1; then
  for name in $BOXES; do
    status="$(sbx ls --json 2>/dev/null | jq -r --arg n "$name" '.sandboxes[] | select(.name==$n) | .status' 2>/dev/null)"
    if [ -z "$status" ]; then
      warn "${name}: not found -- 'make pool-create' has not provisioned it (yet)"
      continue
    fi
    ok "${name}: sbx status = ${status}"

    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
         "${name}.sbx" true >/dev/null 2>&1; then
      ok "${name}: ssh ${name}.sbx reachable (exercises the lazy-wake hook)"
    else
      warn "${name}: ssh ${name}.sbx failed or timed out -- see GUIDE.md §9 troubleshooting"
    fi
  done
else
  warn "skipping pool checks -- sbx not on PATH"
fi

echo
echo "known pitfalls"
echo "  Docker Desktop's 'Resource Saver' stops idle VMs on its own schedule"
echo "  (~25-35 min), independent of sbx's own idle timer. If a box dies mid-"
echo "  session and you're on Docker Desktop, turn it off first (GUIDE.md §6)"
echo "  before debugging anything else."
echo
echo "  Orca has been reported to only see codex/opencode on some remote SSH"
echo "  hosts, not claude -- verify claude is on PATH over ssh before relying"
echo "  on it: ssh <name>.sbx which claude"

echo
[ "$FAILED" = "0" ] && echo "doctor: no blocking problems" || { echo "doctor: blocking problems above"; exit 1; }
