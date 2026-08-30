# Guide

Setting up, running and configuring the sandbox. Every step here uses `make`;
[§11](#11-what-make-actually-runs) shows the `sbx` command behind each one, and
[§12](#12-configuration) lists everything you can configure.

**Where commands run.** `sbx` is a **host** CLI — it is not installed inside the
sandbox. So every `make` target that wraps `sbx` must be run **on your machine**,
from this repo. `make verify` is the exception: it only needs `docker`.

---

## 1. Prerequisites

| | |
| --- | --- |
| Docker Sandboxes (`sbx`) | on the host |
| Docker | for `make template` and `make verify` |
| `make`, `jq`, `python3` | the targets and gates use them |

Check the kit is well-formed before anything else:

```bash
make kit-validate
```

## 2. First-time setup

There are two entry points, and the choice has one lasting consequence: **only a
sandbox created with `--kit ./kit/` starts its own runtime** when its container
comes back.

**Adopt a sandbox you already have.** Nothing to build; the path for a box
someone else created, or one from an older kit:

```bash
make up SANDBOX=box1        # hold the box up -- first, always
make setup SANDBOX=box1     # install Orca, start the runtime, pair both clients
```

`make setup` is idempotent end to end and finishes by handing off to `pair-all`,
so re-running it is how you repair a box rather than a thing to avoid. It cannot
give the sandbox the kit's startup command ([§4](#4-create-once-attach-by-name)),
and it does not install an agent binary — pick one and install it yourself.

**Create one from this repo.** Costs an image build, and the box then restarts
its runtime by itself:

```bash
make template          # build the image with Orca baked in (~5 min, once)
make template-load     # hand it to the sandbox runtime (no registry needed)
make policy            # allow the domains the kit needs
make run PROJECTS="~/work/project-a ~/work/project-b ~/reference:ro"
make up                # hold the sandbox up -- see below, this is not optional
make pair-all          # desktop + phone, one command
```

That is the whole setup.

**`make up` first, always.** It does two separate things, and the difference
matters: it holds the sandbox up, *and* it makes sure the runtime is actually
running inside it (`make serve` on its own does only the second).

The kit's startup command is what restarts the runtime, and it runs on every
container start. A sandbox adopted with `make setup` has none — so after `sbx
stop`, or after `sbx` reaps it and an ssh connection wakes it, the box comes back
with **the ports still published and nothing listening behind them**. Waking the
box is not the same as bringing Orca back.

`sbx` reaps a sandbox once no agent session is attached, and the headless runtime
is not one. An open SSH session does not hold it either. Everything downstream —
installing, pairing, a paired client — dies with the box, and the evidence is
deliberately misleading: `sbx ls` reports "running" about the *replacement*
container, `serve.log` still ends at a healthy `orca_server_ready`, and the
published port answers with a connection reset. The tell is a `serve.log` mtime
older than the sandbox's own boot time.

`make run` is a **create-time** command and runs **once** — see
[§4](#4-create-once-attach-by-name).

**Skip the template** if you would rather not build an image: `make
run-notemplate` lets the kit install Orca when the sandbox is created. Costs
~200 MB of download per sandbox instead of a one-off image build.

**Verify it works** without creating anything, using plain docker:

```bash
make verify            # seven gates, ~18 min
```

## 3. Everyday use

**The sandbox must be running, and `sbx` will stop it when nothing is using it.**
A stopped sandbox publishes no ports, so a client dialling the pairing address
gets `ERR_CONNECTION_REFUSED` — the URL is still well-formed, it just points at
nothing.

`sbx` 0.39.0 exposes no idle setting (`sbx daemon` has none, `sbx diagnose`
reports none, there is no `sbx settings`). What was tried:

| Attempt | Result |
| --- | --- |
| `sbx run --detached` | sandbox still stopped |
| a background `sbx exec … sleep infinity` | sandbox still stopped |
| an attached **agent** session (`sbx run`) | stays up |

So `make up` runs a real agent session and parks it in a detached `tmux`, which
keeps the sandbox alive without tying up a terminal:

```bash
make up                       # tmux new-session -d -s orca 'sbx run --name orca'
tmux attach -t orca           # look at the agent when you want to
make stop                     # runtime, then the tmux session, then the sandbox
```

Without `tmux`, keep `make attach` open in a terminal — there is no headless
answer in this version of `sbx`.

```bash
make attach                                   # reconnect + open the agent TUI
make logs                                     # tail the runtime log
make doctor                                   # health check
make status                                   # is the runtime up, and what does it advertise
make down                                     # stop the runtime cleanly
```

`make` stops at the sandbox and the runtime. **Worktrees and the agents in them
belong to Orca** — open them from a paired client, or call the CLI that is
already inside the sandbox:

```bash
sbx exec orca -- orca worktree create --name fix-login --agent claude --setup run
sbx exec orca -- orca worktree create --name perf --agent opencode --setup run \
  --prompt "split the slow integration tests"
sbx exec orca -- orca worktree ps
```

Drop `--agent` to create the worktree without launching one. Names become branch
names, and an unnamed worktree gets a sea-creature name from Orca — fine alone, a
collision waiting to happen if several people share one runtime. `orca worktree
create` resolves the project from the working directory, so `cd` into the right
one first when the runtime owns more than one ([§6](#6-several-projects-in-one-sandbox)).

**Always `make down` before `sbx rm`.** Orca flushes its project registry,
worktree metadata and terminal history on shutdown; `sbx rm` is a kill, and
whatever has not been flushed is gone. A mounted profile does not save you from
this — the first run of gate 5 failed for exactly this reason.

A clean stop is slow: measured at **62 s** on a runtime that had been working,
2–3 s on a freshly started one. `orca-serve stop` signals the main process,
widens to its process group halfway through `ORCA_STOP_GRACE` (120 s), and only
then escalates to SIGKILL. It **verifies** afterwards and exits non-zero if
anything is still alive — so if `make down` fails, do not go on to `sbx rm`.

`orca-serve status` reports the main pid and a process count. A healthy runtime
is 7–9 processes: Electron runs a main process, two zygotes, a GPU process, a
network service, a crashpad handler and Orca's own daemon. That is one runtime,
not several.

## 4. Create once, attach by name

Every flag that matters is create-time: `--kit`, `--template`, the workspace list
and `--publish` are baked in when the sandbox is created and cannot be changed
later. `make run` sets `--name orca` for you, so afterwards the name is the whole
command:

```bash
make run PROJECTS="~/work/a ~/work/b"    # once
make attach                              # every time after that
```

Sandboxes persist after the agent exits, so this reconnects to the same box with
its worktrees, Orca profile and pairing keys intact.

Still changeable afterwards:

| Change | Target |
| --- | --- |
| publish another port | `make ports`, `make preview-ports` |
| register another project | `make projects PATHS="/path/a /path/b"` |
| the advertised pairing address | `make address ADDR=192.168.1.50:6769` |
| the Orca version | `make upgrade` |

Not changeable: adding this kit to an existing sandbox. `sbx kit add` supports
only `environment.variables`, `setup.install` and `permissions.network.allow`,
and is rejected for kits with static files or `setup.startup` — this kit has
both. `make setup SANDBOX=<name>` covers the case another way: it copies the
installer and the helpers in with `sbx cp`, installs Orca and starts the
runtime. What it cannot give you is the kit's **startup command**, so an adopted
sandbox does not restart its own runtime — see [§2](#2-first-time-setup).

## 5. Reachability — the part that actually goes wrong

```
your client (Orca desktop / browser / phone)
      |  dials whatever the pairing address advertises
      v
host machine
      |  make ports        -> publishes 6769 -> 6768 on the host
      v
sandbox  ......... the boundary; Orca runs here, bound to 0.0.0.0:6768
```

The pairing address does **not** change what Orca binds. It is only the address
written into the pairing offer. If it does not route to the published port, the
offer still looks valid and simply never connects — so when pairing fails, check
routing before you suspect Orca.

For a sandbox on this machine, do not assemble this by hand — `make pair-all`
picks a free port, publishes it for both clients and issues both links
([§5a](#5a-desktop-and-phone-on-the-same-sandbox)). The pieces below are for the
cases it does not cover: a LAN client, or a TLS proxy in front.

```bash
make up                                      # first, always
make ports HOST_IP=192.168.1.50              # publish where the client can reach it
make address ADDR=192.168.1.50:6769          # what that client dials (HOST_PORT)
make address ADDR=https://orca.example.com   # behind a TLS proxy -> wss://
make pair                                    # read the current offer
```

**Never advertise 6768 for a sandbox on a machine that also runs the Orca
desktop app.** The desktop's own runtime owns that port, so the client reaches
*it* instead and fails at authentication with a token the desktop has never
seen — an `Authentication rejected` that says nothing about ports. Use 6769+.

`make address` writes `~/.config/orca-kit/pairing-address`, which **wins over**
`ORCA_PAIRING_ADDRESS`. The env var is a create-time default; the file is a
deliberate override. (It used to be the other way round, which made every
`--set` a silent no-op whenever the kit's default was present.)

Wildcards (`*`, `0.0.0.0`, `::`) are refused — by Orca, and by the script before
it gets there. To skip this step entirely, set `ORCA_PAIRING_ADDRESS` before
creating the sandbox.

**The pairing URL is a credential.** It carries a device token and E2EE key
material. Never paste it into chat, a ticket, a commit, or anywhere it lands in
a log.

Switching pairing scope restarts the runtime (up to two minutes); asking for the
scope already in use does not, and `make pair` never does.

The phone app pairs from a **QR**, which only exists in mobile scope —
`make pair-mobile` restarts the runtime with `--mobile-pairing` and prints it.
The default scope has a web-client URL and no QR, which is why the web UI says
scanning is unsupported.

**If the QR does not fit the window.** A pairing URL is ~200 characters of
device token and key material, which is a 55x28-cell code — and that is already
Orca's compact rendering, one text row per two module rows. There is no smaller
*solid* drawing of it. `QR=braille` repacks the same modules into braille cells,
which hold 2 module columns by 4 module rows each: **28x14, half in both
directions**, aspect preserved. Whether a phone can read it depends on the
terminal font, because braille dots are drawn with gaps that can break up the
finder patterns — so `half` stays the default, and `braille` is worth one try:

```bash
make pair-all SANDBOX=box1 QR=braille     # or: make pair-mobile SANDBOX=box1 QR=braille
```

`QR=off` skips the code and prints only the URL. Either way the QR now starts at
the top of a cleared screen, so it is not already scrolled away when it appears.

### 5a. Desktop *and* phone on the same sandbox

`make pair-all SANDBOX=<name>` does this in one command — after `make up`,
which it also runs for you. It exists because the naive version — issue a link, hand it to both clients — fails on three counts,
each measured rather than guessed:

**They cannot share a port with the desktop Orca.** The desktop's own runtime
listens on **6768** (`DEFAULT_WS_PORT`, `src/main/runtime/runtime-rpc.ts`), and
it binds every interface as soon as it has offered a LAN or QR pairing. Advertise
a sandbox on 6768 and the client reaches the *desktop* instead — the transport
connects, `e2ee_ready` arrives, and it dies at authentication with a token the
desktop's registry has never seen. `Authentication rejected` says nothing about
ports, which is what makes this one expensive. Use 6769+.

**They cannot share an endpoint.** The desktop runs on this host and cannot dial
the host's own tailnet address — Orca reports `host-unreachable` and refuses the
link. It needs `127.0.0.1:<port>`. The phone is off-host and needs the tailnet
address. So the sandbox port is published **twice** and each client gets a link
issued against its own address.

**They cannot share a scope.** `--mobile-pairing` is a serve-time flag, so one
link costs one runtime restart, and there is no CLI to mint an offer on a running
runtime.

What makes it safe to flip back and forth: a paired client stores the endpoint
from its own link and keeps using it, `orca-serve` binds `0.0.0.0` whatever it
advertises, and the device registry holds one entry per device with its own
scope — `getOrCreatePendingDevice` only ever touches never-scanned entries of the
scope being served. So neither flip disturbs a client that is already paired,
and a link stays valid across the other client's flip.

**The desktop step has a checkbox you have to find.** Paste the code into
Settings → Advanced → *add a Server*, then expand **"Advanced" inside that same
form** and tick *"I am using an SSH tunnel to this local address"* before
submitting. It is not optional and it is not about SSH: Orca rejects a loopback
link *before it tries to connect* —

```
if (endpointKind === 'loopback' && !allowLoopback)
  return { kind: 'host-unreachable', ... }
```

— and the error it shows instead names the address and reads like a routing
fault, which sends you hunting for a network problem that does not exist. Here
the thing that has to stay up is the published port, not a tunnel. `pair-all`
prints these four steps every run for this reason.

For a phone that is **not** on the tailnet, see [MOBILE.md](MOBILE.md) — a
cloudflared tunnel on the host, and what Cloudflare Access does and does not
solve.

## 6. Several projects in one sandbox

Mount them when you create the sandbox. The first path is the primary workspace;
extras are always mounted directly and keep their **absolute host paths**:

```bash
make run PROJECTS="~/work/project-a ~/work/project-b ~/reference:ro"
make projects PATHS="/home/you/work/project-a /home/you/work/project-b"
make projects-list
```

Or set `ORCA_PROJECTS` to a colon-separated list and the kit registers them on
every start. For a repo you have not mounted:

```bash
make clone URL=https://github.com/you/thing.git
```

Two things to know:

- **`--clone` only covers the primary workspace.** Extras are direct mounts, so
  in clone mode project A is isolated from your host tree and B is not. Mount B
  read-only (`~/work/project-b:ro`) or clone it inside the sandbox.
- `orca worktree create` resolves the project from the current directory, so
  `cd` into the right one first.

## 7. Several agents in one sandbox

`claude`, `opencode` and `pi` are installed in the template. Pick one per
worktree:

```bash
sbx exec orca -- orca worktree create --name fix-login --agent opencode --setup run
```

Orca finds an agent by its binary name on PATH, so adding another is just
installing its CLI (`EXTRA_AGENT_PACKAGES` in `template/orca/Dockerfile`) and allowing
its API domain in `kit/spec.yaml`.

**Each agent authenticates separately.** Installing gets you the binary, not a
session — an unauthenticated agent starts and sits at its own login prompt:

```bash
sbx exec -it orca -- opencode auth login
```

Note Orca strips `--dangerously-skip-permissions` for agents that never had it
(opencode among them), so those launch in their normal permission mode rather
than full-auto.

## 8. Surviving a recreate

`sbx rm` deletes everything inside the sandbox — upstream is blunt: *"When you
remove a sandbox, everything inside is deleted."* Only host workspace files
survive. So by default a recreate costs you the Orca profile: paired devices,
project list, worktree metadata, terminal history, the port ledger.

Both routes below put that state on a **host-mounted** directory. Mount it at
create time, exactly like a project:

```bash
make run PROJECTS="~/work/project-a ~/orca-profile"
```

### 8a. Mount the profile (preferred)

Keep the live profile on the mount: nothing to snapshot, nothing to restore, and
nothing to forget to run.

```bash
# set ORCA_PROFILE_DIR=/home/you/orca-profile
make profile-bind PROFILE_DIR=/home/you/orca-profile
make profile-status
```

The kit runs `orca-profile auto` as its **first** startup command, before the
runtime opens the profile, and it is idempotent — a restart prints
`already bound` and changes nothing.

Verified (gate 5): sandbox A binds, pairs and registers a project; A is
**destroyed**; a fresh sandbox B mounts the same directory and comes up with a
byte-identical E2EE public key and the same project list, with no restore step.

Two things to get right:

- **Ownership.** The mount arrives owned by your host user; the sandbox runs as
  `agent`, uid 1000. If your host uid is not 1000, chown it on the host — it
  otherwise surfaces as a confusing Chromium crash, not a permission error.
  `orca-profile` checks and says so.
- **Where the host directory lives.** Orca creates a unix socket inside its
  profile. That works on a Linux bind mount (verified), but host file sharing on
  macOS/Windows does not always support unix sockets. There, use 8b.

`WITH_CREDS=1` puts agent credentials on the mount too, so a recreated sandbox
needs no re-authenticating. That is live API credentials on your host disk;
`sbx secret set` is the better answer for tokens.

### 8b. Snapshot the profile (fallback)

```bash
# set ORCA_STATE_DIR=/home/you/orca-state
make state-save STATE_DIR=/home/you/orca-state
make state-list STATE_DIR=/home/you/orca-state
```

On a **fresh** sandbox the kit runs `orca-state auto-restore` before the runtime
starts, so a recreate comes back as it was — `make state-restore
STATE_DIR=…` does the same by hand, for a sandbox the kit did not create. It is a no-op when a profile already
exists — including one 8a just put there — so the two do not fight.

Verified to survive (gate 4): the **E2EE keypair**, so an already-paired phone
reconnects without re-pairing; the paired-device registry; the project list; the
port ledger. `runtimeId` is minted per process and changes on every start —
restored or not — so never use it as a health signal.

Not in a snapshot by default: the worktrees. `WITH_WORKTREES=1` includes them,
but a worktree is reproducible from its branch, and the branch is the thing worth
pushing before you remove a sandbox.

A snapshot includes agent credentials unless `ORCA_STATE_SKIP_CREDS=1`. It is
`chmod 600`, but it is still secrets at rest on your host.

**Direction of travel**, for both routes: moving state into a **newer** Orca is
fine — new builds migrate old state on load. Into an **older** one is not: a
newer build rewrites `orca-data.json` and the older build can silently drop
fields. `orca-state` records the version next to each snapshot and warns;
`orca-upgrade` refuses a downgrade without `--force`.

## 9. Upgrading Orca

Orca's built-in updater only runs in the desktop GUI, so a headless runtime never
updates itself.

```bash
make upgrade-check              # exit 10 when a newer release exists
make upgrade                    # download, verify, swap, restart
make upgrade TO=v1.4.185        # pin a tag
make upgrade-watch APPLY=1      # daily check in the background
sbx exec orca -- orca-upgrade rollback
```

Verified: **v1.4.185 → v1.4.187** in a live sandbox — tag and asset digest
resolved from the GitHub release API, sha256 checked, previous build kept for
rollback, runtime stopped and restarted.

What it deliberately refuses:

- **Live terminals.** Replacing the binary stops every agent terminal in the
  sandbox, so `apply` refuses while any worktree has one unless you pass
  `--force`. The daily watcher only *reports* by default; even with
  `ORCA_UPGRADE_APPLY=1` it declines rather than kill an agent at 3am, and the
  refusal lands in `~/.local/state/orca/upgrade.log`.
- **Downgrades**, unless forced — see the schema note in §8b.

Two caveats. The digest and the bytes both come from the GitHub API, so it
catches a corrupted download, **not** a compromised publisher; pass
`--sha256 <hex>` to pin a value you obtained independently. And the upgrade
changes *this sandbox only* — it prints the `ORCA_VERSION`/`ORCA_SHA256` pair to
paste into `template/orca/Dockerfile` and `install-orca.sh`, then rebuild with
`make template template-load`.

Rollback keeps the previous build under `/opt/orca/squashfs-root.prev` (~600 MB);
`ORCA_UPGRADE_KEEP_PREVIOUS=0` if you would rather have the disk.

## 10. Per-worktree dev servers

Every worktree shares the sandbox's network namespace, so N dev servers want the
same port. Copy the hooks into **your repo** (not this kit) and commit them:

```bash
cp orca/orca.yaml   /path/to/repo/orca.yaml
mkdir -p            /path/to/repo/.orca
cp orca/hooks/*.sh  /path/to/repo/.orca/
```

`setup.sh` hashes the workspace name for a stable starting port, probes for a
free one, records the reservation keyed by *project and* worktree name, and
writes `PORT=` into the worktree's `.env` — appending the key when it is missing,
which a bare `sed -i 's/^PORT=.*/'` silently fails to do. `archive.sh` releases
it.

To reach those servers from the host:

```bash
make preview-ports                                        # 3100..3119
make preview-ports PREVIEW_PORT_BASE=3100 PREVIEW_PORT_END=3103
make preview-ports-off
```

Keep the range small: each published port costs a userland proxy process and one
`sbx ports` call. Narrow it on **both** sides — the target and the hook read the
same two variable names, so publishing a different range than the hook assigns
from is the mistake this invites.

## 11. What `make` actually runs

The Makefile is a thin wrapper. Nothing is hidden — `make -n <target>` prints the
command without running it, and `make help` lists every target.

| Target | Runs | Where |
| --- | --- | --- |
| `template` | `docker build -f template/orca/Dockerfile .` | host |
| `template-load` | `docker image save … \| sbx template load` | host |
| `run` | `sbx run claude --name orca --template … --kit ./kit/ $(PROJECTS)` — no `--publish`; see §5a | host |
| `up` | `tmux new-session -d -s orca 'sbx run --name orca'`, then `serve` | host |
| `serve` | `sbx exec orca -- orca-serve` — the runtime only, not the box | host → sandbox |
| `setup` | `scripts/setup-sandbox.sh` — adopt an existing sandbox, then `pair-all` | host |
| `pair-all` | `scripts/pair-sandbox.sh` — publish twice, issue one link per client | host |
| `attach` | `sbx run --name orca` (opens the agent TUI) | host |
| `status` | `orca-serve status` + `orca-pair --status` | host → sandbox |
| `stop` | `orca-serve stop`, `tmux kill-session`, then `sbx stop orca` | host |
| `sync-scripts` | `sbx cp` the orca-* helpers into a sandbox built from an older kit | host |
| `ports` | `sbx ports orca --publish [HOST_IP:]6769:6768/tcp` (`HOST_PORT:ORCA_PORT`) | host |
| `preview-ports` | `sbx ports orca --publish $p:$p/tcp`, once per port | host |
| `pair` | `sbx exec orca -- orca-pair` | host → sandbox |
| `address` | `sbx exec orca -- orca-pair --set $(ADDR)` | host → sandbox |
| `projects` | `sbx exec orca -- orca-projects add $(PATHS)` | host → sandbox |
| `down` | `sbx exec orca -- orca-serve stop` | host → sandbox |
| `state-save` | `sbx exec orca -- orca-state save $(STATE_DIR)` | host → sandbox |
| `profile-bind` | `sbx exec orca -- orca-profile bind --dir $(PROFILE_DIR)` | host → sandbox |
| `upgrade` | `sbx exec orca -- orca-upgrade apply` | host → sandbox |
| `doctor` | `sbx exec orca -- bash -s < scripts/doctor.sh` | host → sandbox |
| `tunnel` | `scripts/host-tunnel.sh` — cloudflared on the **host** | host |
| `verify` | `scripts/gate-0*.sh` — plain docker, no sbx | anywhere |

Two rules follow from the table:

- Targets in the `sbx exec` rows just call a script that already lives in the
  sandbox. You can always run them directly:
  `sbx exec orca -- orca-projects list`.
- `verify` never touches `sbx`, so it works on any machine with docker —
  including CI.

## 12. Configuration

### 12a. Sandbox environment variables

Declared in `kit/spec.yaml` under `environment.variables`. Set them there before
creating the sandbox, or pass `-e NAME=value` to `sbx run` (sbx 0.39.0+). They
are read by the kit's scripts inside the sandbox.

**`sbx exec` does not inherit them.** They apply to the agent session and to the
kit's startup commands, so a command you run with `sbx exec` — which is most
`make` targets — sees them unset. That is why `make doctor` reports
`ORCA_STATE_DIR` missing even when you set it at create time; the checks read
the filesystem instead. To see the real values:

```bash
sbx exec -it orca -- printenv ORCA_STATE_DIR ORCA_PROFILE_DIR
sbx exec orca -- orca-profile status      # what is actually bound
```

| Variable | Default | What it does |
| --- | --- | --- |
| `ORCA_PORT` | `6768` | port the runtime binds **inside** the sandbox. The host side is `HOST_PORT` |
| `ORCA_PAIRING_ADDRESS` | `127.0.0.1:6769` | what clients dial. Does **not** change the bind address. `https://host` is normalised to `wss://host` |
| `ORCA_PROJECTS` | *(empty)* | colon-separated absolute paths registered at every start |
| `ORCA_PROFILE_DIR` | *(empty)* | host-mounted directory the live profile is bound to (§8a). Empty = profile stays in the sandbox |
| `ORCA_STATE_DIR` | *(empty)* | host-mounted directory for profile snapshots (§8b). Empty = save/restore disabled |
| `ORCA_UPGRADE_WATCH` | `0` | `1` starts the daily release check |
| `ORCA_UPGRADE_APPLY` | *(empty)* | with the watcher on, `1` installs instead of only reporting |
| `ORCA_PREFIX` | `/opt/orca` | where the runtime is installed |
| `LIBGL_ALWAYS_SOFTWARE` | `1` | no GPU in a sandbox; suppresses DRI warnings |

Not declared in the spec, but read by the scripts if you set them:

| Variable | Default | What it does |
| --- | --- | --- |
| `ORCA_STOP_GRACE` | `120` | seconds to wait for a clean shutdown before SIGKILL |
| `ORCA_PROFILE_WITH_CREDS` | `0` | `1` binds agent credentials to the profile mount too |
| `ORCA_STATE_SKIP_CREDS` | `0` | `1` leaves agent credentials out of snapshots |
| `ORCA_UPGRADE_INTERVAL` | `86400` | seconds between watcher checks |
| `ORCA_UPGRADE_KEEP_PREVIOUS` | `1` | `0` skips the ~600 MB rollback copy |
| `ORCA_REPO` | `stablyai/orca` | release repo the upgrader queries |
| `ORCA_LIBEXEC` | `/usr/local/libexec/orca` | where `install-orca.sh` lives |
| `ORCA_CLONE_ROOT` | `~/projects` | where `orca-projects clone` puts repos |
| `PREVIEW_PORT_BASE` | `3100` | first port `.orca/setup.sh` assigns to a worktree |
| `PREVIEW_PORT_END` | `3119` | last one — `make preview-ports` must publish the same range |

`ORCA_ROOT_PATH`, `ORCA_WORKSPACE_NAME`, `ORCA_WORKTREE_PATH` and
`ORCA_TERMINAL_HANDLE` are exported **by Orca** into worktree hooks and managed
terminals. Read them; do not set them.

### 12b. Make variables

Override on the command line: `make run SANDBOX=orca2`.

| Variable | Default | Used by |
| --- | --- | --- |
| `SANDBOX` | `orca` | every `sbx` target |
| `TEMPLATE` | `orca-sandbox-template:v1.4.187` | `template`, `run` |
| `BASE` | `docker/sandbox-templates:claude-code` | `template`, `libs` |
| `ORCA_VERSION` | `v1.4.187` | `template` |
| `ORCA_PORT` | `6768` | `ports`, `tunnel` — the port INSIDE the sandbox; never change it |
| `HOST_PORT` | `6769` | `ports`, `tunnel` — the host side. Never 6768: that is the desktop app's own port |
| `QR` | `half` | `pair-all`, `pair-mobile` — `braille` halves the QR, `off` drops it |
| `PORT` | *(scanned)* | `setup`, `pair-all` — pin the host port instead of letting the script pick a free one in 6769–6799. Reused across runs once published |
| `HOST_IP` | *(loopback)* | `ports` — the address to publish on. Without it the mapping is loopback-only, which no phone can reach |
| `AGENT` | `claude` | `run` — must match the template's base variant |
| `PREVIEW_PORT_BASE` / `_END` | `3100` / `3119` | `preview-ports` — must match `orca/hooks/setup.sh` |
| `PROJECTS` | — | `run` — quoted list of host paths |
| `PATHS` | — | `projects` |
| `ADDR` | — | `address` |
| `URL` | — | `clone`, `tunnel` |
| `STATE_DIR`, `WITH_WORKTREES` | — | `state-*` |
| `PROFILE_DIR`, `WITH_CREDS` | — | `profile-bind` |
| `TO`, `APPLY` | — | `upgrade`, `upgrade-watch` |
| `REF` | — | `kit-push` |
| `REPO` | — | `template-push` |

### 12c. Network policy

The kit declares what it needs in `permissions.network`. One ordering rule
matters: **when organization governance is active, kit `allow` rules are ignored**
— only org allow rules grant access. Kit `deny` rules always apply. On a governed
setup you also need the host-side allow, which is what `make policy` does.

| Domain | Needed for | If blocked |
| --- | --- | --- |
| `github.com`, `objects.githubusercontent.com` | Orca release download | kit-only install fails; a template already has it |
| `registry.npmjs.org` | `orca skills install`, npx | skills unavailable |
| `api.anthropic.com` | the agents Orca launches | agents cannot run |
| `us.i.posthog.com` | Orca telemetry | **nothing** — the kit denies it on purpose |

`sbx policy log` names the rule that refused a request.

One trap: release assets must be fetched with **GET**. A `curl -I` against the
redirected asset URL returns 401 through the credential-injecting proxy and looks
exactly like a firewall block. The installer only ever does GET.

### 12d. Credentials

Never bake secrets into the template — `sbx template save` captures the whole
filesystem, secrets included, and ships them to anyone you hand the image to. Use
the secret store; the host proxy injects at request time and the value never
enters the VM.

```bash
sbx secret set github --sandbox orca -t "$(gh auth token)"
sbx secret set anthropic --sandbox orca -t "$ANTHROPIC_API_KEY"
gh auth token | sbx secret set --registry ghcr.io --password-stdin
```

Do the agent's own key before you go hunting for a bug: without it the agent in
a worktree still starts, and then sits at its own login screen — which looks
from a client exactly like a session that never produced output.

## 13. Troubleshooting

```bash
make doctor
make logs
```

| Symptom | Cause |
| --- | --- |
| `Missing X server or $DISPLAY` in the log, only after a restart | a stale `/tmp/.X<n>-lock` outlived its Xvfb. Fixed in `orca-serve`; on an older kit, `sbx exec orca -- rm -f /tmp/.X99-lock` then `orca-serve` |
| `make down` exits 1 with no output | fixed: `runtime_pids` ended in a `grep` that exits 1 when nothing matches, and `set -e` killed the script before it could say "not running" |
| `doctor` says `ORCA_STATE_DIR unset` when you set it | `sbx exec` does not inherit the kit environment (§12a). Check with `orca-profile status`, not the variable |
| pairing code still says `127.0.0.1` after setting a tunnel address | the runtime is advertising the old address — `orca-pair --status` shows the truth. Fixed; on an older kit the env default was beating the file |
| `ERR_CONNECTION_REFUSED` on the pairing address | the sandbox is stopped — `sbx ls`, then `make up`. Nothing is published while it is down |
| `sbx ports` lists the mapping, `sbx ls` shows the port, yet nothing connects — and `--publish` answers `409 ... already published` | the sandbox was **restarted**: the reservation survived, the forward did not. The 409 is the trap — nothing re-publishes over a record that already says yes, and `make up` only touches the runtime *inside* the box. `ss -ltn \| grep <port>` shows no listener. `--unpublish` **both** addresses, then `--publish` both. `pair-all` now detects and repairs this itself; re-pairing is unnecessary while the port is unchanged, since the client stores the endpoint, not the forward |
| the sandbox stops on its own after a few minutes | `sbx` reaps it when no agent session is attached; the headless runtime is not one. `make up` (tmux) or keep `make attach` open |
| `no orca_server_ready block` **and no log at all** | a blocking startup command failed, so `orca-serve` never ran. `sbx` stops the chain at the first failure. Start it by hand with `sbx exec orca -- orca-serve`, then `make verify` to find which one |
| runtime exits `3` | another process owns the profile. `orca-serve` guards against this; find the owner with `pgrep -af orca-ide` |
| `orca-serve` says "already running" but nothing is | a **zombie** pid — fixed, but if you see it on an old kit, `rm ~/.local/state/orca/serve.pid` |
| `Permission denied` launching AppRun | `squashfs-root` left at 0700 by `--appimage-extract`; the installer fixes it with `go+rX` |
| pairing offer never connects | the advertised address does not route to the published port (§5) |
| the desktop refuses the link with `host-unreachable` | a loopback link needs the *"I am using an SSH tunnel to this local address"* tick, hidden under **Advanced inside the add-a-Server form** ([§5a](#5a-desktop-and-phone-on-the-same-sandbox)). Nothing is wrong with the network, and no tunnel is involved |
| `pairing.available: false` | read `.pairing.reason`: `disabled_by_operator`, `websocket_unavailable`, `device_registry_unavailable`, `e2ee_key_unavailable`, `invalid_advertised_endpoint` |
| two worktrees fight over a port | the hooks are not in your repo (§10), or the published range does not match `PREVIEW_PORT_*` |
| GPU / DRI warnings | expected; `LIBGL_ALWAYS_SOFTWARE=1` is already set |
| `getaddrinfo ENOTFOUND us.i.posthog.com` | expected; telemetry is denied on purpose |

Install and startup output is shown only during `sbx run` / `sbx create` and is
not retained. `make verify` reproduces the same chain in a throwaway container,
which is the fastest way to see what a startup command actually printed.
