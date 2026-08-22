# Setup

`sbx` is a **host** CLI. Everything in this file that starts with `sbx` runs on
your machine, not inside the sandbox.

## 1. Reachability — the part that actually goes wrong

```
your client (Orca desktop / mobile)
      |  dials whatever --pairing-address advertises
      v
host machine
      |  sbx ports <sandbox> --publish 6768:6768/tcp
      v
sandbox  ......... the boundary; Orca runs here, bound to 0.0.0.0:6768
```

`--pairing-address` does **not** change what Orca binds. It is only the address
written into the pairing offer. If that address does not route to the bound
port, the offer still looks valid and simply never connects — so when pairing
fails, check routing before you suspect Orca.

The kit declares port 6768, which `sbx` publishes on an **ephemeral** host port.
Pin it so the advertised address stays true across restarts:

```bash
sbx ports orca --publish 6768:6768/tcp
sbx ports orca                      # verify
```

Then set what clients should dial:

```bash
# client on this same machine
sbx exec orca -- orca-pair --set 127.0.0.1:6768

# client elsewhere on the LAN
sbx exec orca -- orca-pair --set 192.168.1.50:6768

# tailscale on the host (upstream's recommendation for private servers)
sbx exec orca -- orca-pair --set 100.64.1.20:6768

# behind a TLS reverse proxy that supports WebSocket upgrade
sbx exec orca -- orca-pair --set https://orca.example.com/runtime
```

`orca-pair --set` restarts the runtime and reprints the URL. Wildcards (`*`,
`0.0.0.0`, `::`) are refused — by Orca, and by the script before that.

To skip the `--set` step, edit `ORCA_PAIRING_ADDRESS` in `kit/spec.yaml` before
creating the sandbox.

## 2. Network policy

The kit declares what it needs in `permissions.network`, but note the ordering
rule: **when organization governance is active, kit-defined `allow` rules are
ignored** — only org allow rules grant access. Kit `deny` rules always apply.
So on a governed setup you also need the host-side allow:

```bash
sbx policy allow network github.com,objects.githubusercontent.com,registry.npmjs.org,api.anthropic.com
```

| Domain | Needed for | If blocked |
| --- | --- | --- |
| `github.com`, `objects.githubusercontent.com` | Orca release download | kit-only install fails (a template already has it) |
| `registry.npmjs.org` | `orca skills install`, npx | skills unavailable |
| `api.anthropic.com` | the agents Orca launches | agents cannot run |
| `us.i.posthog.com` | Orca telemetry | **nothing** — the kit denies it on purpose |

`sbx policy log` names the rule that refused a request.

One trap: release assets must be fetched with **GET**. A `curl -I` against the
redirected asset URL returns 401 through the credential-injecting proxy and
looks like a firewall block. The installer only ever does GET.

## 3. Credentials

Never bake secrets into the template — `sbx template save` captures the whole
filesystem, secrets included, and ships them to anyone you hand the image to.
Use the secret store; the host-side proxy injects at request time and the value
never enters the VM.

```bash
sbx secret set github --sandbox orca -t "$(gh auth token)"     # git push from worktrees
gh auth token | sbx secret set --registry ghcr.io --password-stdin   # private template/kit pulls
```

## 4. Create once, re-attach by name

Every flag that matters is **create-time**: `--kit`, `--template`, the workspace
list and `--publish` are baked into the sandbox when it is created and cannot be
changed later. Give it a name once, and afterwards the name is the whole command:

```bash
# once
sbx run claude --name orca --template orca-sandbox-template:v1.4.187 \
  --kit ./kit/ --publish 6768:6768 ~/work/project-a ~/work/project-b ~/reference:ro

# every time after that, from any directory
sbx run --name orca            # or: make attach
```

Sandboxes persist after the agent exits, so this reconnects to the same box with
its worktrees, Orca profile and pairing keys intact. Without `--name`, `sbx run`
keys the sandbox by workspace path — running the same path again reconnects, a
different path creates another sandbox.

To create it in the background instead of attaching, `sbx create` takes the same
flags but requires an explicit workspace path.

Things that are **not** create-time, so you can still change them later:

| Change | How |
| --- | --- |
| publish another port | `sbx ports orca --publish 3100:3100/tcp` (one port per flag; ranges are rejected) |
| register another project | `sbx exec orca -- orca-projects add /path` |
| the advertised pairing address | `sbx exec orca -- orca-pair --set <addr>` |
| add a simple mixin kit | `sbx kit add orca ./kit/` — restarts the sandbox; only `environment.variables`, `setup.install` and `permissions.network.allow` are supported, and it is rejected for kits with static files, `setup.startup` or `setup.files` (this kit has all three, so recreate instead) |

`sbx run` also takes `-e/--env` and `--env-file` (sbx 0.39.0+), which is the
tidier way to set `ORCA_PAIRING_ADDRESS` or `ORCA_PROJECTS` per sandbox instead
of editing `kit/spec.yaml`.

## 5. Surviving a recreate

`sbx rm` deletes everything inside the sandbox — upstream is blunt about it:
*"When you remove a sandbox, everything inside is deleted."* Only host workspace
files survive. So by default a recreate costs you the Orca profile: paired
devices, project list, worktree metadata, terminal history, the preview-port
ledger.

Both fixes below put that state on a **host-mounted** directory. Mount it at
create time, exactly like a project — it keeps its host path inside the sandbox:

```bash
sbx run claude --name orca --template orca-sandbox-template:v1.4.187 --kit ./kit/ \
  --publish 6768:6768 ~/work/project-a ~/orca-profile
```

### 5a. Mount the profile (preferred)

Keep the live profile on the mount. Nothing to snapshot, nothing to restore, and
nothing to forget to run: the sandbox becomes disposable.

```bash
# ORCA_PROFILE_DIR=/home/you/orca-profile   (kit/spec.yaml, or -e at create time)
sbx exec orca -- orca-profile bind        # or let the kit's startup command do it
sbx exec orca -- orca-profile status
```

`orca-profile` moves `~/.config/orca` and `~/.config/orca-kit` onto the mount and
symlinks them back. The kit runs `orca-profile auto` as its **first** startup
command, before the runtime opens the profile, and it is idempotent — a restart
prints `already bound` and changes nothing.

Verified end to end (gate 5): sandbox A binds, pairs and registers a project;
A is **destroyed**; a fresh sandbox B mounts the same directory and comes up with
a byte-identical E2EE public key and the same project list, with no restore step
anywhere.

Two things to get right:

- **Ownership.** The mount arrives owned by your host user. The sandbox runs as
  `agent`, uid 1000. If your host uid is not 1000, chown it on the host or
  nothing below the symlink is writable — and it surfaces as a confusing
  Chromium crash, not a permission error. `orca-profile` checks and says so.
- **Where the host directory lives.** Orca creates a unix socket inside its
  profile (`daemon/daemon-v36.sock`). That works on a Linux bind mount —
  verified — but host file sharing on macOS/Windows does not always support
  unix sockets. On those hosts prefer the snapshot route below.

Add `--with-creds` to put `~/.claude`, opencode and pi credentials on the mount
too, so a recreated sandbox does not need re-authenticating. That is live API
credentials on your host disk; `sbx secret set` is the better answer for tokens.

### 5b. Snapshot the profile (fallback)

If you cannot mount a directory the profile can live on, snapshot into one:

```bash
# ORCA_STATE_DIR=/home/you/orca-state
sbx exec orca -- orca-state save            # before a risky change, or on a schedule
sbx exec orca -- orca-state list
```

On a **fresh** sandbox the kit runs `orca-state auto-restore` before the runtime
starts, so a recreate comes back as it was. It is a no-op when a profile already
exists — including one the bind in 5a just put there — so the two mechanisms do
not fight, and ordinary restarts never clobber live state.

What is verified to survive (gate 4): the runtime's **E2EE keypair**, so an
already-paired phone reconnects without re-pairing; the paired-device registry;
the project list; the port ledger. Note `runtimeId` is minted per process and
changes on every start — restored or not — so do not use it as a health signal.

Not in a snapshot by default: the worktrees themselves. Add `--with-worktrees`
if you want them, but a worktree is reproducible from its branch, and the branch
is the thing worth pushing before you remove a sandbox.

A snapshot includes agent credentials (`~/.claude` and friends) unless you set
`ORCA_STATE_SKIP_CREDS=1`. That makes the file secrets-at-rest on your host —
`chmod 600` is applied, but prefer `sbx secret set` for tokens.

One direction-of-travel caveat, and it applies to both routes: moving state into
a **newer** Orca is fine (new builds migrate old state on load). Moving it into
an **older** one is not — a newer build rewrites `orca-data.json` and the older
build can silently drop fields. `orca-state` records the version next to each
snapshot and warns; `orca-upgrade` refuses a downgrade without `--force`.

## 6. Several projects in one sandbox

Mount them when you create the sandbox. The first path is the primary workspace;
extras are always mounted directly and keep their **absolute host paths**:

```bash
sbx run claude ~/work/project-a ~/work/project-b ~/reference:ro
```

Then register each with the runtime (idempotent, so rerunning is free):

```bash
sbx exec orca -- orca-projects add /home/you/work/project-a /home/you/work/project-b
sbx exec orca -- orca-projects list
```

Or set `ORCA_PROJECTS` in `kit/spec.yaml` to a colon-separated list and the
startup command registers them on every start.

For a repo you have not mounted, clone it inside the sandbox instead:

```bash
sbx exec orca -- orca-projects clone https://github.com/you/thing.git
```

Two things to know:

- **`--clone` only covers the primary workspace.** Extra workspaces are direct
  mounts, so in clone mode project A is isolated from your host tree and B is
  not. If that matters, mount B read-only (`~/work/project-b:ro`) or clone it
  inside the sandbox.
- `orca worktree create` resolves the project from the current directory, so
  `cd` into the right one first — `make session` and `fanout.sh` take a `REPO`
  for exactly this.

## 7. Several agents in one sandbox

`claude`, `opencode` and `pi` are installed in the template. Pick one per
worktree:

```bash
sbx exec orca -- bash -lc 'cd /home/you/work/project-a && orca worktree create --name fix-login --agent opencode --setup run'
```

Orca finds an agent by its binary name, so adding another is just installing its
CLI (`EXTRA_AGENT_PACKAGES` in `template/Dockerfile`) and allowing its API
domain. Each agent has its own credentials — install gets you the binary, not a
session. Log in interactively once per sandbox:

```bash
sbx exec -it orca -- opencode auth login
```

Note Orca strips `--dangerously-skip-permissions` for agents that never had it
(opencode among them), so those launch in their normal permission mode rather
than full-auto.

## 8. Where your code lives

- **direct mode** — the host working tree is mounted in. Orca's worktrees are
  created under `~/orca/workspaces` **inside the sandbox**, not on the host
  tree. Only what you push leaves.
- **clone mode (`--clone`)** — commits live in the sandbox until the host runs
  `git fetch sandbox-<name>`, and they are lost when the sandbox is removed.
  With N agent worktrees running, push the branches you care about the same day.

Register the repo once per sandbox:

```bash
sbx exec orca -- orca repo add --path /workspace/myrepo --json
```

Keep exactly one clone as the base and let Orca make the worktrees from it.
Don't have the sandbox's own clone logic and Orca's worktree logic both managing
the same tree.

## 9. Per-worktree dev servers

Every worktree shares the sandbox's network namespace, so N dev servers want the
same port. Copy the hooks into **your repo** (not this kit) and commit them:

```bash
cp orca/orca.yaml   /path/to/repo/orca.yaml
mkdir -p            /path/to/repo/.orca
cp orca/hooks/*.sh  /path/to/repo/.orca/
```

`setup.sh` hashes the workspace name for a stable starting port, probes for a
free one, records the reservation, and writes `PORT=` into the worktree's
`.env` — appending the key when it is missing, which a bare
`sed -i 's/^PORT=.*/'` silently fails to do. `archive.sh` releases it.

To reach those servers from the host:

```bash
# `sbx ports` takes one port per --publish and rejects a range, so expand it:
#   invalid sandbox port: "3100-3119" is not a valid port number
make preview-ports          # loops 3100..3119
# or by hand:
for p in $(seq 3100 3119); do sbx ports orca --publish $p:$p/tcp; done
```

Keep the range small — each published port costs a userland proxy process, and
`make preview-ports` now makes one `sbx ports` call per port. Narrow it on both
sides so the hook and the publishing agree:

```bash
make preview-ports PREVIEW_PORT_BASE=3100 PREVIEW_PORT_END=3103
# and in the sandbox, for the hook:
#   PREVIEW_PORT_BASE=3100  PREVIEW_PORT_END=3103
```

`make preview-ports-off` unpublishes the same range.

## 10. Health

```bash
make doctor        # or: sbx exec orca -- bash -s < scripts/doctor.sh
sbx exec orca -- tail -f ~/.local/state/orca/serve.log
```

Common outcomes:

| Symptom | Cause |
| --- | --- |
| runtime exits `3` | another process owns the profile. `orca-serve` guards against this; if it happens anyway, find it with `pgrep -af orca-ide` |
| `Permission denied` launching AppRun | `squashfs-root` left at mode 0700 by `--appimage-extract`; the installer fixes it with `go+rX` |
| pairing offer never connects | the advertised address does not route to the published port |
| `pairing.available: false` | read `.pairing.reason` — one of `disabled_by_operator`, `websocket_unavailable`, `device_registry_unavailable`, `e2ee_key_unavailable`, `invalid_advertised_endpoint` |
| GPU / DRI warnings | expected; `LIBGL_ALWAYS_SOFTWARE=1` is already set by the kit |
| `getaddrinfo ENOTFOUND us.i.posthog.com` | expected; telemetry is denied on purpose |

Install and startup output is only shown during `sbx run` / `sbx create` and is
not retained. To see it again: `sbx rm orca && sbx run claude --kit ./kit/`.

## 11. Upgrading Orca in a live sandbox

Orca's built-in updater only runs in the desktop GUI, so a headless runtime
never updates itself. `orca-upgrade` is the headless equivalent:

```bash
make upgrade-check                 # exit 10 when a newer release exists
make upgrade                       # download, verify, swap, restart
make upgrade TO=v1.4.187           # pin a tag
make upgrade-watch APPLY=1         # daily check, in the background
sbx exec orca -- orca-upgrade rollback
```

Verified: v1.4.187 → v1.4.187 in a live sandbox — tag and asset digest resolved
from the GitHub release API, sha256 checked, previous build kept for rollback,
runtime stopped and restarted.

Four things it deliberately refuses or warns about:

- **Live terminals.** Replacing the binary stops every agent terminal in the
  sandbox. `apply` refuses while any worktree has one, unless you pass `--force`.
  This is also why the daily watcher only *reports* by default: with
  `ORCA_UPGRADE_APPLY=1` it will still decline rather than kill an agent at 3am,
  and the refusal lands in `~/.local/state/orca/upgrade.log`.
- **Downgrades.** A newer build rewrites `orca-data.json` in the current schema
  and an older one can silently drop fields. `apply --to` an older tag exits
  unless forced, and tells you to snapshot first.
- **What the digest proves.** The bytes and the digest both come from the GitHub
  API, so it catches a corrupted or truncated download, not a compromised
  publisher. Pass `--sha256 <hex>` to pin a value you obtained independently.
- **New sandboxes still start on the old version.** The upgrade changes this
  sandbox only. It prints the `ORCA_VERSION`/`ORCA_SHA256` pair to paste into
  `template/Dockerfile` and `install-orca.sh`, then `make template template-load`.

Rollback keeps the previous build under `/opt/orca/squashfs-root.prev` (~600 MB).
Set `ORCA_UPGRADE_KEEP_PREVIOUS=0` if you would rather have the disk.

## 12. Stopping

Always stop the runtime before removing a sandbox:

```bash
make down          # sbx exec orca -- orca-serve stop
sbx rm orca
```

Orca flushes its project registry, worktree metadata and terminal history on
shutdown; `sbx rm` is a kill, and whatever has not been flushed is gone — a
mounted profile does not save you from this. The first run of gate 5 failed for
exactly this reason: the E2EE keypair survived (it is written on creation) and
the project list did not.

A clean stop is slow — measured at **62 s** on a runtime that had been working,
2–3 s on a freshly started one. `orca-serve stop` waits up to 120 s
(`ORCA_STOP_GRACE`) before escalating to SIGKILL, and says so if it has to.
