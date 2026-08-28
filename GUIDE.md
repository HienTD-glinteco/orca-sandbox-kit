# Guide

Setup, everyday use, and every pitfall already hit running Orca on the host
against a pool of `sbx` sandboxes. Quick start: [README.md](README.md).

## 1. Prerequisites

- `sbx` on the host, with SSH support (`sbx setup ssh`, `sbx create shell`,
  `--cpus`/`-m`/`-t`). **This is young and the command surface has moved
  before** — check `sbx version` and re-check the exact flags below against
  it before following this guide literally.
- Orca installed on the host (or a dedicated always-on machine — §7).
- `jq` on the host (`bin/sbx-up` needs it to read `sbx ls --json`).
- `git`, obviously — each box gets its own clone (§4).

## 2. The problem and root cause

**Symptom:** running several sessions inside *one* shared sandbox; when a few
of them ran a full test suite at once, Orca hung hard — no status, no stop,
the host `sbx` daemon itself needed a restart.

**Root cause:**

- `sbx create` defaults to **`--cpus 0` = every host core**, and `--memory`
  defaults to 50% of host RAM (32 GiB cap).
- At the memory limit, a process in the microVM is **OOM-killed outright — no
  soft landing.**
- Putting every session in one VM means they share **one cgroup and one
  control channel.** A thrashing or OOM'd VM takes its guest agent down with
  it — and Orca's control connection along with it.

A sandbox-per-session setup doesn't die this way: each VM absorbs its own
damage, and the control plane (wherever it lives) keeps a channel open.

> **Principle:** the control plane must not share a fate with the workload.

**30-second check if something hangs** — run on the host:

```bash
sbx ls
sbx daemon status
```

- `sbx` answers, Orca doesn't → stuck in Orca/IPC, not this pool
- `sbx` also hangs → the host itself is CPU/memory-starved — check `make
  doctor`'s sizing section; it flags the exact misconfiguration (§9)

## 3. Architecture

| Layer | Runs where | If it dies |
| --- | --- | --- |
| Control plane (Orca) | Host, or `orca serve` on an always-on machine | Never, because nothing test-related runs here |
| Provisioner (`sandboxd`) | Host | Creates/starts/stops sandboxes |
| Workload (1 sandbox per session) | Its own microVM, capped CPU/RAM | That box dies; the rest live |

**Never put Orca inside a sandbox.** Doing so recreates exactly the problem
in §2.

Running `orca serve --pairing-address <tailscale-ip>` on an always-on machine
(a Mac mini, a VPS, an old laptop) and pairing your laptop and phone to it
over Tailscale isolates the control plane completely, and gets you
phone-from-anywhere access as a side effect — no sandbox-side tunnel
workaround needed, because Orca is a normal host process now.

## 4. First-time setup

```bash
make secrets                                # once: push ANTHROPIC_API_KEY
make pool-create REPO=~/work/myproject      # clone + provision the pool
```

`make secrets` runs `sbx secret set ANTHROPIC_API_KEY` into the **global**
secret store every box inherits. Skip it and every new box hits Claude Code's
own OAuth login flow instead.

`make pool-create` (Makefile §11) loops `BOXES`, and for each one:

1. Clones `REPO` into its own directory under `POOL_DIR` (`~/work/<name>` by
   default). **Never point two boxes at the same host directory** — concurrent
   `git worktree add` calls from different boxes write into a shared `.git`
   and corrupt it, unpredictably and hard to debug.
2. `sbx create shell <clone> --name <name> --cpus $(CPUS) -m $(MEMORY)
   [-t $(BOX_TEMPLATE)]` — the `shell` agent variant, not `claude`: Orca
   launches the agent itself over SSH inside the worktree, so there's no need
   for `sbx`'s own agent entrypoint, and a shell sandbox boots headless more
   reliably.
3. `sbx stop <name>` — left stopped; the SSH lazy-wake hook (§5) boots it on
   first connection.

**Cap CPU/memory explicitly, every time — this is the fix.** Total cap across
all boxes needs headroom left for the host and Orca: 3 boxes × 4 vCPUs on a
16-core host is fine; boxes summing to the host's full core count is the
exact misconfiguration that caused the original incident. `make doctor`
checks this for you (§9).

**Bake a template if boxes need real setup.** If every box has to `pip
install -r requirements.txt`, start Postgres, or build `node_modules` before
it's useful, that's minutes added to every box's first boot. Provision one
box by hand (or from `template/Dockerfile.example`), then:

```bash
make template-save SANDBOX=proto IMAGE=myorg/proto:latest
```

and pass `BOX_TEMPLATE=myorg/proto:latest` to `make pool-create` from then on.

## 5. SSH

`make pool-create` ends by calling `make ssh-setup`, which does two things:

```bash
sbx setup ssh
./scripts/install-ssh-hooks.sh
```

`sbx setup ssh` writes and **owns** a `Host *.sbx` block in `~/.ssh/config` —
from then on every sandbox is `ssh <name>.sbx`, no port, no private key (that
block sets `IdentityFile /dev/null`), authenticated through the local
`sandboxd` socket plus your Docker login.

`sbx setup ssh` only makes *existing* sandboxes reachable — it says nothing
about *stopped* ones, because `sbx` has no concept of "wake on connect." So
`scripts/install-ssh-hooks.sh` adds a second block, **above** the one `sbx`
manages (ssh_config is first-match-wins), that runs `bin/sbx-up` before every
connection to `*.sbx`:

```sshconfig
Match host *.sbx exec "~/bin/sbx-up %h"
    ConnectTimeout 90
    # OFF on purpose -- see §9. sbx silently drops an exec channel carrying
    # stdin payload unless it is the first channel on the connection, so a
    # shared master breaks `tar | ssh <box>.sbx ...`.
    ControlMaster no
    ServerAliveInterval 60
```

It also installs `~/bin/orca-ssh-no-mux` (from `scripts/ssh-no-mux.sh`), the
shim Orca needs for the same bug — Orca sets `ControlMaster=auto` in its own
argv, which beats anything in this file, so the config block above cannot
protect it (§9 has the details and the one-line launch command).

`bin/sbx-up` is idempotent and safe under concurrent connections (flocked):
if the box isn't `running`, it clears any stale `ControlMaster` socket from
the box's last (stopped) life — a stale socket makes the *next* connection
**hang**, not fail, which is a much worse failure mode — then runs `sbx exec
<name> true`, which is the only documented way to boot a stopped sandbox
(`sbx` has no `start`; `exec` boots the VM as a side effect and blocks until
it's up).

The stale socket is cleared with `rm -f` on the socket file directly, **not**
`ssh -O exit ...`. That distinction matters: `ssh -O exit` against a `*.sbx`
host is itself an ssh invocation, so run *from inside* `bin/sbx-up` it would
re-trigger this very `Match ... exec` hook — a second `sbx-up` process
blocking on the `flock` the first one is still holding, i.e. a self-deadlock
(hit in practice: every `ssh <stopped-box>.sbx` call hung until this was
fixed). Deleting the file is safe here specifically because `bin/sbx-up` only
takes this branch when it has already confirmed the box is stopped, so
whatever master was using that socket is already dead.

The install script is idempotent and marker-delimited, so re-running
`make ssh-setup` after a newer `sbx` rewrites its own block leaves your hook
alone. It prints the relevant section of `~/.ssh/config` back at you —
**check it by hand once**, since `sbx`'s own block shape has changed before
and the install script can only pattern-match what it's seen.

## 6. Idle handling

No separate keepalive process. Confirmed by hand, two results together:

- `sbx exec <name> sleep 120` keeps the box **running for the full 120s** —
  a live process is enough on its own, even though `sleep` produces zero
  output the whole time. Liveness tracking is process/connection-based, not
  "has there been recent output."
- Only once a `sbx exec`/connection genuinely ends does the countdown start:
  roughly **30 seconds** of nothing running before `sbx` stops the box.

Put together: a real test/build command — `npm install` waiting on the
network, a quiet compile step, a DB migration — is safe for its whole
duration, silent stretches included, because the process is still running,
which is exactly what keeps the box up. The ~30s reaper only ever fires
*after* everything genuinely finishes and the connection closes, which is
the behavior you want. Orca's actual connection to a box for a session
naturally keeps a live session open the whole time it's doing anything, on
top of that. (An earlier version of this section credited the `ControlPersist
12h` that used to sit in the §5 block; multiplexing is off now — see §9 —
so nothing is holding a master open between commands any more.)

**Working assumption, not independently re-tested:** an open Orca SSH
connection to a box counts as an active session on its own, the same way the
running `sleep` process did above — this is also what the design doc this
repo is built from claims outright (`sbx` treats any open SSH connection as
an active session). If a box disappears out from under an agent despite
Orca still holding a live connection to it, that assumption is the first
thing to suspect, and the fix is a lightweight keepalive re-touching that
box on a timer — this repo shipped one earlier (`bin/sbx-keepalive` +
`scripts/install-keepalive-timer.sh`, since removed for being unneeded) and
it's a small, mechanical thing to bring back if this assumption turns out to
be wrong.

> **Don't disable auto-stop outright.** It's the reaper that keeps the
> pool's CPU/RAM budget from creeping up — the thing that caused the
> original incident in the first place (§2). Nothing above needs it
> disabled: a genuinely idle box (no process, no connection) is supposed to
> stop.

**If a box dies despite recent activity:** on **Docker Desktop**, its own
"Resource Saver" stops idle VMs on a ~25–35 minute schedule, independent of
`sbx`'s idle logic entirely. Turn `useResourceSaver` off before debugging
anything else. There's no confirmed `sbx settings` knob for idle timeout as
of this writing — check `sbx settings ls` yourself; it may have been added.

## 7. Wiring Orca

1. **Settings → SSH** → add `box1.sbx`, `box2.sbx`, … → **Test** each one.
   Test is what actually exercises the lazy-wake hook end to end — the best
   single check that the whole chain works.
2. Create a worktree → pick a box in the **Run on** picker.
3. If a box shows as *setup-needed*, use **Set project location** in the
   create form to point it at `~/work/<name>` (§4) directly.
4. **Verify Orca sees `claude` on the remote box**, not just `codex`/
   `opencode` — there are reports of Orca's remote-agent picker missing
   `claude` on some SSH hosts. Check early: `ssh <name>.sbx which claude`. If
   it's missing, make sure it's on PATH in whatever you baked into the box
   (§4).

Disconnecting does **not** kill a running agent — Orca reconnects and
re-attaches on its own.

If Orca itself runs on a separate always-on machine rather than your laptop
(§3), pair your laptop and phone to it the normal Orca way — its own pairing
URL is the access control, treat it like a password, never paste it into a
commit or a chat.

## 8. Cutting load at the source

A capped box only limits the *damage* a heavy run does. To avoid the pain
rather than just contain it, don't run a full suite in an interactive
session at all:

- Have the agent run **targeted** tests: `pytest path::test`, `--last-failed`
  — not the whole suite.
- Push full-suite runs to CI, or to one dedicated "test runner" box. Orca
  integrates with CI + notifications, so results still show up on your phone.
- Serialize test runs inside a box so two suites never overlap:
  ```bash
  flock /tmp/suite.lock pytest ...
  ```
  and put "agent runs tests only through `make test`" in the project's
  `CLAUDE.md`.
- Speed the suite up: `--reuse-db`, `--no-migrations`, `-n 2` — **not**
  `-n auto`, which sees the box's entire vCPU count and defeats the cap.
- Deprioritize test runs so the guest agent always has a slot to answer:
  `nice -n 19 ionice -c3 pytest ...`
- Throttle instead of hard-kill on memory pressure:
  ```bash
  systemd-run --scope -p MemoryHigh=4G -p CPUQuota=200% pytest ...
  ```
  `MemoryHigh` backs off allocations rather than OOM-killing the process.

## 9. Troubleshooting

```bash
make doctor
```

| Symptom | Cause / fix |
| --- | --- |
| Orca hangs, `sbx ls`/`sbx daemon status` also hang | the host itself is CPU-starved — check `make doctor`'s sizing line: total `CPUS × box count` must stay under the host's core count (§2, §4) |
| Orca stuck "connecting" forever to one box | historically a stale `ControlMaster` socket; `bin/sbx-up` clears those automatically on the box's next wake (§5), and since §9's relay bug forced `ControlMaster no` into the kit's config block there is usually no master left to go stale. If you re-enabled multiplexing yourself and it hangs, `rm -f ~/.ssh/cm-*@<name>.sbx:*` by hand, then retry |
| `ssh <name>.sbx` hangs instead of erroring | same stale-socket cause as above |
| a box stops mid-session despite Orca holding a live connection to it | the "open connection = active session" assumption in §6 didn't hold — bring back a keepalive (§6 says how); on Docker Desktop, check Resource Saver first |
| new box has no `claude` in Orca's agent picker | verify with `ssh <name>.sbx which claude`; if missing, it's not on PATH in what you baked into the box (§4, §7) |
| two boxes' git history is corrupted / weird conflicts | they were pointed at the same host directory — each box needs its own clone (§4) |
| `sbx exec <name> true` doesn't seem to start anything | `sbx` has no `start` command; `exec ... true` booting the VM as a side effect *is* the documented mechanism (§5) |
| Orca's SSH "Connect" fails deploying its relay — `Error invoking remote method 'ssh:connect': Error: system ssh relay upload failed (exit 255): Connecting to sandbox "<name>"…` | **CONFIRMED root cause, not "box busy" (an earlier guess in this row, disproved):** an exec channel that carries payload over stdin (e.g. `tar -xzf -`) silently dies — no `exit-status`, no data transferred — whenever it is **not the first channel on a `ControlMaster` connection**. The first channel on a *fresh* master handles a large payload fine; any channel after it that reuses the same master hangs, even a lone second channel. Reproduced with plain `ssh` — nothing Orca- or kit-specific:<br>`ssh -MNf -S /tmp/cm -o ControlPersist=300 <name>.sbx`<br>`ssh -S /tmp/cm <name>.sbx 'echo one'`   # channel 1, fine<br>`tar -czf - -C /some/dir . \| ssh -v -S /tmp/cm <name>.sbx 'tar -xzf - -C /tmp/x'`   # channel 2, hangs<br>Orca's relay-deploy always uploads as the 2nd+ channel of one multiplexed connection (stage-cleanup → stage-claim → upload) and always hits this — nothing on the Orca or kit side can avoid it, since Orca sets `-o ControlMaster=auto` on its own command line (highest precedence, overrides anything in `~/.ssh/config`). This is a bug in `sbx`'s SSH multiplexing/proxy layer; file it upstream with the repro above. **Workaround that unblocks you now:** run Orca with `ORCA_SYSTEM_SSH_PATH=$(pwd)/scripts/ssh-no-mux.sh`, which prepends `-o ControlMaster=no -o ControlPath=none` so every command gets a fresh connection and is therefore always channel 1. Prepending is what makes it stick: ssh keeps the *first* value it obtains for a parameter and reads command-line options before any config file, so the wrapper's value beats the `ControlMaster=auto` Orca passes in its own argv (`ssh -G` with Orca's real argv confirms: `controlmaster false`, no `controlpath`, Orca's other options untouched). Costs one handshake per command; a restart of the laptop does **not** help, since nothing here is stale state. `make ssh-setup` installs the shim to `~/bin/orca-ssh-no-mux`, so make it permanent by exporting the **absolute** path once — `echo 'export ORCA_SYSTEM_SSH_PATH="$HOME/bin/orca-ssh-no-mux"' >> ~/.zshrc` — rather than passing the in-repo relative path, which silently stops applying the moment Orca is launched from another directory. A shell rc only reaches Orca when it is started from a terminal: if you launch it from the desktop/app menu, put the same variable in that `.desktop` entry's `Exec=` line (`Exec=env ORCA_SYSTEM_SSH_PATH=%h/bin/orca-ssh-no-mux /path/to/orca.AppImage`) instead. `make doctor` checks both the shim and the variable. `ORCA_SYSTEM_SSH_PATH=$(pwd)/scripts/ssh-trace.sh ~/Applications/orca-*.AppImage` (reads `/tmp/ssh-wrapper.log` after) is how this was traced — reuse it if the symptom looks different next time |
| first `Connect` to a box is slow (uploads a relay bundle, then `npm install` compiles native deps like `node-pty`) | expected, one-time per box — check the log line `Already installed at <version>: true` on the *next* connect; once true, Orca just probes/reconnects to the already-running relay socket, which is fast |
| Orca's `ssh:connect` fails with `exit 255` and the message names a **missing file** — e.g. `zsh:1: no such file or directory: /home/dev/bin/sbx-up` | the lazy-wake helper was deleted from `~/bin` (the repo's `bin/sbx-up` is only the source copy). Re-run `make ssh-setup`, which reinstalls it. `make doctor` checks for it |
| Orca fails instantly with `Error: spawn /path/to/wrapper ENOENT` | `ORCA_SYSTEM_SSH_PATH` points at a file that does not exist or is not executable. Create it (`make ssh-setup` installs `~/bin/orca-ssh-no-mux`) and `chmod +x`. Note Orca resolves this per-launch, so a **relative** path silently breaks whenever Orca is started from another directory — always export an absolute one |
| the **phone** shows the session list and preview text fine, but opening a session sits on a loading spinner forever | **OPEN — unsolved as of 2026-08-27.** Two plausible-looking explanations were tested and both DISPROVED, so do not re-spend time on them: (a) it is *not* the relay-upload bug in the row above — fixing that restored desktop→sandbox connections completely while the phone stayed stuck; (b) it is *not* desktop/mobile version skew — upgrading both to the newest builds changed nothing. What the symptom does tell us: the phone↔desktop channel is alive at some level, since the list and preview arrive; only the per-session detail view never resolves. Known-good vs broken, narrowed 2026-08-27: the desktop opens *the same session* and works normally; on the phone that session — and a freshly created one — shows an empty chat pane with a spinner. Pairing is over Tailscale. So the agent, the box and the session state are all fine; only the phone's chat/transcript stream fails, while smaller payloads (list, preview) arrive. Next step is evidence, not another guess — run the desktop from a terminal, open a session on the phone, and read what the desktop logs in that window |
| `make ssh-setup` looks like it didn't insert the hook correctly | `sbx`'s SSH support is young and its `Host *.sbx` block shape has moved before — read the printed section of `~/.ssh/config` the script prints at the end; the insertion logic is defensive but pattern-based |
| `sbx template save` step fails or the box isn't what you expected | confirm you're saving the box you actually finished provisioning (`SANDBOX=`), and that its deps installed before you ran `make template-save` |

## 10. Optional: per-workspace environments (experimental)

Everything above pre-provisions a fixed pool. Orca separately supports
**per-workspace environments** — Orca itself calls create/suspend/resume/
destroy scripts to spin an environment up per worktree instead. `sbx` is a
valid provider for it. This repo ships example scripts for it —
`orca/hooks/create.sh`, `suspend.sh`, `resume.sh`, `destroy.sh` — wrapping the
same `sbx create shell` / `sbx stop` / `sbx exec ... true` / `sbx rm -f`
primitives the pool flow uses.

**This is explicitly experimental and unverified here.** The design this repo
is built from flags it as "schema changes fast," and doesn't show the actual
`orca.yaml` `environmentRecipes` syntax — only the four scripts. `orca/orca.yaml`
ships as a commented-out placeholder for that reason; check
[onorca.dev/docs](https://www.onorca.dev/docs/ways-to-run) for the current
schema before relying on it, and reach for the pool flow (§4) first. To try
it anyway: Settings → Experimental → **Cloud VM**, install the
`orca-per-workspace-env` skill, and the `environmentRecipes` entry must live
on the **primary checkout's** `orca.yaml`, not just a feature branch, or Orca
won't offer it when creating a worktree.

## 11. Configuration reference

### Make variables

Override on the command line: `make pool-create REPO=~/work/x CPUS=8`.

| Variable | Default | Used by |
| --- | --- | --- |
| `POOL_DIR` | `~/work` | `pool-create` — where per-box clones live |
| `BOXES` | `box1 box2 box3` | `pool-create`, `pool-list`, `pool-stop`, `pool-rm`, `doctor` |
| `CPUS` | `4` | `pool-create`, `doctor` (sizing check) |
| `MEMORY` | `8g` | `pool-create` |
| `BOX_TEMPLATE` | *(empty)* | `pool-create` — `-t <image>`, empty = plain shell sandbox |
| `REPO` | — | `pool-create` — required, host path to clone |
| `SANDBOX`, `IMAGE` | — | `template-save` — both required |

`ORCA_WORKSPACE_ID` is exported **by Orca** into the optional per-workspace
environment scripts (§10) — read it, don't set it.
