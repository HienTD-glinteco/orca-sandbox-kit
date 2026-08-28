# orca-sandbox-kit

Run [Orca](https://github.com/stablyai/orca) on your **host**, with every
session in its own [Docker Sandbox](https://docs.docker.com/reference/cli/sbx/)
(`sbx`), reached over SSH — a pool of boxes, each capped, each disposable, each
somebody else's problem if it hangs.

## The problem this fixes

An earlier version of this kit ran Orca *inside* a shared `sbx` sandbox, with
every session as an Orca worktree in that one VM. It worked, until 2–3 worktrees
ran a full test suite at once: `sbx create` defaults to **unbudgeted CPU**
(every host core) and up to 50% of host RAM with **no swap** — hit the memory
limit and a process is OOM-killed outright, no soft landing. Cramming every
session into one VM meant they shared one cgroup and, worse, **one control
channel** — a thrashing or OOM'd VM took Orca's own connection down with it,
badly enough that the *host* `sbx` daemon needed a restart to recover.

The fix is structural, not a bigger budget: **Orca never runs inside a
sandbox.** The control plane (Orca) and the provisioner (`sandboxd`) both stay
on the host, where nothing a test suite does can touch them. Each session gets
its own sandbox, sized on purpose, so the worst a bad test run can do is take
down *that one box*.

## Architecture

| Layer | Runs where | If it dies |
| --- | --- | --- |
| Control plane (Orca) | Host, or a dedicated always-on machine | Never — nothing test-related runs here |
| Provisioner (`sandboxd`) | Host | Creates/starts/stops sandboxes |
| Workload (1 sandbox per session) | Its own microVM, explicit `--cpus`/`-m` | That box dies; every other box and Orca itself are unaffected |

Sessions reach their box over SSH — `sbx setup ssh` makes every sandbox a
valid SSH target (`ssh box1.sbx`) with no port, no private key, auth through
the local `sandboxd` socket. A `Match ... exec` hook wakes a stopped box on
first connection, so the pool can sit fully stopped between sessions and cost
nothing.

## Quick start

```bash
make secrets                                  # push Claude Code's API key once
make pool-create REPO=~/work/myproject         # clone + provision N boxes, capped
```

Then in Orca: **Settings → SSH** → add `box1.sbx`, `box2.sbx`, … → **Test**
each one (this also exercises the lazy-wake hook end to end). Create a
worktree, pick a box in **Run on**. Full walkthrough, every command, every
pitfall already hit: **[GUIDE.md](GUIDE.md)**.

```bash
make doctor    # is the pool sized safely, is SSH wired up, is every box reachable?
```

## What's in it

| | |
| --- | --- |
| `Makefile` | pool provisioning, SSH wiring, template baking, the doctor |
| `bin/sbx-up` | lazy-wake hook — boots a stopped box before ssh dials it |
| `scripts/install-ssh-hooks.sh` | wires `~/.ssh/config` + installs `bin/sbx-up`, idempotently |
| `scripts/doctor.sh` | host-side health check — sizing, SSH wiring, per-box reachability |
| `scripts/ssh-no-mux.sh` | `ORCA_SYSTEM_SSH_PATH` wrapper that disables SSH multiplexing — works around the `sbx` channel-reuse bug that breaks Orca's relay upload (GUIDE.md §9) |
| `scripts/ssh-trace.sh` | `ORCA_SYSTEM_SSH_PATH` wrapper — traces argv + a `-v` transcript to `/tmp/ssh-wrapper.log` when Orca's `ssh:connect` fails opaquely (GUIDE.md §9) |
| `UPSTREAM-BUG-sbx-ssh-multiplex.md` | ready-to-file report for the `sbx` bug the two wrappers above work around — send it, then drop the workaround once it's fixed |
| `template/Dockerfile.example` | starting point for baking a project's own box template |
| `orca/` | optional, experimental: Orca's per-workspace "Cloud VM" lifecycle scripts |

## The trade-off you are still making

This isn't free of trade-offs, just different ones than "one shared VM":

- **SSH is a moving part.** A stale `ControlMaster` socket, or (on Docker
  Desktop) its own idle-VM Resource Saver, can each strand a box mid-session
  (GUIDE.md §6). `make doctor` and GUIDE.md's troubleshooting table exist
  because of this.
- **Orca now depends on the host (or always-on machine) it runs on being up.**
  There's no sandbox wrapping it anymore to restart independently.
- **Template-baking is manual and per-project.** Nothing here is a generic
  "kit" installed into a sandbox anymore — the pool tooling is generic, but
  what each box actually needs installed is yours to define.
- **`sbx`'s SSH support is young.** The command surface has moved before;
  check `sbx version` against GUIDE.md before assuming a given flag exists.

The old, single-VM audit (kept for history, not as current guidance):
[AUDIT.md](AUDIT.md).
