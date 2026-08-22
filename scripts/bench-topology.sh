#!/usr/bin/env bash
# BENCH -- N sandboxes (one session each) vs one sandbox with N Orca worktrees.
#
# Both phases run the SAME image and the SAME agent binary, so the only thing
# that differs is the topology. Everything is measured from the host's point of
# view: cgroup memory (what the host actually spends), container writable
# layers, and wall-clock to a usable session.
#
#   N=4 ./scripts/bench-topology.sh
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE="${IMAGE:-orca-sandbox-template:v1.4.187}"
N="${N:-4}"
AGENT="${AGENT:-opencode}"
TIMEOUT="${TIMEOUT:-180}"
TAG="bench-$$"

cleanup() { docker rm -f $(docker ps -aq --filter "name=$TAG") >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Sum of docker stats MemUsage (cgroup memory.current less inactive file cache)
# over every container whose name matches $1, in MiB.
mem_of() {
  docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}' \
    $(docker ps -q --filter "name=$1") 2>/dev/null |
    awk -F'\t' '{split($2,a," "); v=a[1];
      if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else {sub(/MiB/,"",v)}
      s+=v } END {printf "%.0f", s}'
}
# Sum of writable-layer sizes, in MiB.
disk_of() {
  docker ps -s --format '{{.Names}}\t{{.Size}}' --filter "name=$1" |
    awk -F'\t' '{split($2,a," "); v=a[1];
      if (v ~ /GB$/) {sub(/GB/,"",v); v*=1024} else if (v ~ /kB$/) {sub(/kB/,"",v); v/=1024} else {sub(/MB/,"",v)}
      s+=v } END {printf "%.0f", s}'
}
row() { printf '  %-34s %s\n' "$1" "$2"; }

# Agent TUIs keep loading for a minute or more after their process appears, and
# they do not all load at the same rate. Measuring at a fixed delay compares
# different points on three different curves -- an early version of this script
# reported the no-Orca control as *more* expensive than N containers for exactly
# that reason. Sample until two consecutive readings are within 2%, so every
# phase is measured at the same place on its own curve.
settled_mem() {
  local filter="$1" prev=0 cur=0 i
  for i in $(seq 1 20); do
    sleep 15
    cur=$(mem_of "$filter")
    if [ "$prev" -gt 0 ] && [ "$cur" -gt 0 ]; then
      local d=$(( (cur - prev) * 100 / prev ))
      [ "${d#-}" -le 2 ] && { echo "$cur"; return; }
    fi
    prev=$cur
  done
  echo "$cur"
}

seed_repo='
set -e
git config --global user.email bench@example.com
git config --global user.name bench
git config --global init.defaultBranch main
mkdir -p /home/agent/proj/.orca && cd /home/agent/proj
git init -q . && printf "PORT=3000\n" > .env.example && echo x > README.md
git add -A && git commit -qm init
'

echo "BENCH: $N sessions, image=$IMAGE, agent=$AGENT"
echo

# ---------------------------------------------------------------- phase A ---
echo "A. one sandbox per session ($N containers)"
t0=$(date +%s.%N)
for i in $(seq 1 "$N"); do
  docker run -d --name "$TAG-a$i" --entrypoint bash "$IMAGE" -lc 'sleep 1800' >/dev/null
done
t1=$(date +%s.%N)
row "docker run x$N" "$(echo "$t1 - $t0" | bc | cut -c1-5)s"
row "idle memory, all $N" "$(mem_of "$TAG-a") MiB"
row "  per container" "$(( $(mem_of "$TAG-a") / N )) MiB"

for i in $(seq 1 "$N"); do
  docker exec "$TAG-a$i" bash -lc "$seed_repo" >/dev/null
done
t2=$(date +%s.%N)
for i in $(seq 1 "$N"); do
  docker exec -d "$TAG-a$i" bash -lc \
    "cd /home/agent/proj && setsid script -qfc '$AGENT' /dev/null >/tmp/agent.log 2>&1 </dev/null"
done
# wait for every agent to be up
for _ in $(seq 1 60); do
  up=0
  for i in $(seq 1 "$N"); do
    docker exec "$TAG-a$i" bash -lc "pgrep -x $AGENT >/dev/null" 2>/dev/null && up=$((up+1))
  done
  [ "$up" -ge "$N" ] && break
  sleep 2
done
t3=$(date +%s.%N)
row "$N agents launched + up" "$(echo "$t3 - $t2" | bc | cut -c1-5)s"
A_TOTAL=$(settled_mem "$TAG-a"); A_DISK=$(disk_of "$TAG-a")
row "memory with $N agents" "$A_TOTAL MiB"
row "writable layers, all $N" "$A_DISK MiB"
docker rm -f $(docker ps -aq --filter "name=$TAG-a") >/dev/null
echo

# ---------------------------------------------------------------- phase B ---
echo "B. one sandbox, $N Orca worktrees"
t0=$(date +%s.%N)
docker run -d --name "$TAG-b" --entrypoint bash "$IMAGE" -lc 'sleep 1800' >/dev/null
for b in orca-serve orca-pair orca-projects; do
  docker cp "kit/files/home/.local/bin/$b" "$TAG-b:/home/agent/.local/bin/$b"
done
docker exec -u 0 "$TAG-b" bash -lc 'chmod 0755 /home/agent/.local/bin/orca-* && chown agent:agent /home/agent/.local/bin/orca-*'
t1=$(date +%s.%N)
row "docker run x1" "$(echo "$t1 - $t0" | bc | cut -c1-5)s"
row "idle memory, no runtime" "$(mem_of "$TAG-b") MiB"

t1=$(date +%s.%N)
docker exec "$TAG-b" bash -lc 'orca-serve' >/dev/null
docker exec -e TIMEOUT="$TIMEOUT" "$TAG-b" bash -lc 'orca-pair --status' >/dev/null || {
  echo "  FAIL: runtime never became ready" >&2; exit 1; }
t2=$(date +%s.%N)
row "orca serve -> ready" "$(echo "$t2 - $t1" | bc | cut -c1-5)s"
B_RUNTIME=$(settled_mem "$TAG-b")
row "memory, runtime idle" "$B_RUNTIME MiB"

docker exec "$TAG-b" bash -lc "$seed_repo" >/dev/null
docker cp orca/orca.yaml        "$TAG-b:/home/agent/proj/orca.yaml"
docker cp orca/hooks/setup.sh   "$TAG-b:/home/agent/proj/.orca/setup.sh"
docker cp orca/hooks/archive.sh "$TAG-b:/home/agent/proj/.orca/archive.sh"
docker exec -u 0 "$TAG-b" bash -lc 'chown -R agent:agent /home/agent/proj'
docker exec "$TAG-b" bash -lc 'orca-projects add /home/agent/proj' >/dev/null

t2=$(date +%s.%N)
for i in $(seq 1 "$N"); do
  docker exec "$TAG-b" bash -lc \
    "cd /home/agent/proj && timeout 150 orca worktree create --name wt$i --agent $AGENT --setup run --json" >/dev/null
done
for _ in $(seq 1 60); do
  up="$(docker exec "$TAG-b" bash -lc "pgrep -xc $AGENT || true" | tr -d ' ')"
  [ "${up:-0}" -ge "$N" ] && break
  sleep 2
done
t3=$(date +%s.%N)
row "$N worktrees + agents up" "$(echo "$t3 - $t2" | bc | cut -c1-5)s"
B_TOTAL=$(settled_mem "$TAG-b"); B_DISK=$(disk_of "$TAG-b")
row "memory with $N agents" "$B_TOTAL MiB"
row "writable layer" "$B_DISK MiB"
row "agent processes" "$(docker exec "$TAG-b" bash -lc "pgrep -xc $AGENT || echo 0" | tr -d ' ')"
echo

docker rm -f "$TAG-b" >/dev/null
echo

# ---------------------------------------------------------------- phase C ---
# Control: the same agents in one container with no Orca at all. Separates
# "consolidating N cgroups into 1" from "what Orca itself costs".
echo "C. control -- one sandbox, $N agents, no Orca"
docker run -d --name "$TAG-c" --entrypoint bash "$IMAGE" -lc 'sleep 1800' >/dev/null
for i in $(seq 1 "$N"); do
  docker exec -d "$TAG-c" bash -lc \
    "mkdir -p /home/agent/w$i && cd /home/agent/w$i && setsid script -qfc '$AGENT' /dev/null >/tmp/a$i.log 2>&1 </dev/null"
done
for _ in $(seq 1 60); do
  up="$(docker exec "$TAG-c" bash -lc "pgrep -xc $AGENT || true" | tr -d ' ')"
  [ "${up:-0}" -ge "$N" ] && break
  sleep 2
done
C_TOTAL=$(settled_mem "$TAG-c")
row "memory with $N agents" "$C_TOTAL MiB"
row "writable layer" "$(disk_of "$TAG-c") MiB"
echo

echo "SUMMARY  (N=$N)"
row "memory A / B" "${A_TOTAL} MiB / ${B_TOTAL} MiB"
row "writable layer A / B" "${A_DISK} MiB / ${B_DISK} MiB"
row "control (no orca)" "${C_TOTAL} MiB"
row "saved by sharing a container" "$(( A_TOTAL - C_TOTAL )) MiB"
row "cost of Orca on top" "$(( B_TOTAL - C_TOTAL )) MiB (${B_RUNTIME} MiB of it the idle runtime)"
row "net" "$(( A_TOTAL - B_TOTAL )) MiB"
