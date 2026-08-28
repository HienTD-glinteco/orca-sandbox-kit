# Audit of the "Orca in an sbx sandbox" research

> **Superseded.** This audit covers the topology this repo used to ship: Orca
> running *inside* one shared sandbox with N worktrees. That topology is what
> caused the incident described in [README.md](README.md) and
> [GUIDE.md](GUIDE.md) §2 — running a few concurrent full test suites could
> hang Orca badly enough to need a host `sbx` daemon restart. The repo now
> ships a different architecture (Orca on the host, one sandbox per session,
> reached over SSH) that avoids the problem structurally rather than by
> tuning the shared VM. Kept below as a historical record of what was
> verified and why, not as current guidance — `make verify` and the seven
> gate scripts it refers to no longer exist.

Source: a four-turn Claude conversation ending with *"Cấu hình tối ưu: 1 sandbox +
orca serve + N worktree"*.

Everything below was checked against Orca **v1.4.185** (released 2026-08-19) by
running it, not by reading about it. Reproduce any of it with `make verify`.

**Verdict.** The strategy is right and the topology is right. Two of its three
"blocking" findings do not reproduce, the recommended base image is the wrong
one, and the Dockerfile it hands you cannot start a container. The parts that
decide whether this actually ships — Electron's shared libraries, file modes, a
real readiness check, an idempotent start — are absent.

---

## 1. What holds up

| Claim | Status |
| --- | --- |
| Orca is a real MIT, YC-backed ADE, ~49k stars | ✅ 49,882 stars, MIT, `stablyai/orca` |
| No container sandbox of its own; the git worktree *is* the boundary | ✅ |
| Permission prompts are bypassed by default | ✅ `dangerously-skip-permissions` appears in `src/shared/tui-agent-launch-defaults.ts` (18 hits repo-wide) |
| Plan A (1 sandbox → 1 `orca serve` → N worktrees) is the supported shape | ✅ this is exactly what the headless doc describes |
| State lives in `~/.config/`, independent of the binary; upgrade ≠ re-pair | ✅ documented and observed (`ORCA_USER_DATA_PATH=/home/agent/.config/orca`) |
| Non-root is mandatory, not optional, or Chromium loses its sandbox | ✅ |
| One runtime per profile; a second exits `3` | ✅ documented; `orca-serve` guards it |
| Port collision is the real operational problem of this topology | ✅ structural: N worktrees, one network namespace |
| `orca environment add`, `worktree create --agent/--prompt/--setup` exist | ✅ verified in the CLI |
| Sizing must assume 2–4 GB per concurrent agent | ✅ plausible and unchanged |

The strategic advice — keep `sbx` as the boundary, treat Orca as the control
plane inside it, verify before you build — is sound. Follow it.

---

## 2. What does not hold up

### 2.1 "Choose Ubuntu 22.04, not 24" — wrong

The research picked 22.04 because the reporter of one issue used Ubuntu 24. But:

- Upstream's supported matrix is **"Ubuntu 20.04, 22.04, and 24.04 and current
  Debian stable — anything with glibc 2.31 or newer"**.
- The glibc floor is a *minimum*, not a maximum: builds are gated so nothing
  requires more than stock 20.04 provides.
- **Measured:** every gate passes on the sandbox base image
  (`docker/sandbox-templates:claude-code`, Ubuntu **26.04**), and on stock
  `ubuntu:24.04` and `ubuntu:22.04`.

Cost of the error: you would pin an older base for no reason and inherit its
older toolchain.

### 2.2 "#9759 is the number-one blocking risk, still open" — stale, and it does not reproduce

- The issue is **closed** (2026-07-22, `state_reason: completed`).
- The reporter's own screenshots show the failures came from launching under
  `xvfb-run` and `dbus-run-session -- xvfb-run`. Upstream says plainly that
  **"A separate D-Bus session is not required"**, that neither wrapper "should be
  needed when Xvfb is installed", and that missing-ready-block symptoms mean
  *"startup did not reach serve mode; confirm the AppImage version and exact
  argument order, especially `--no-sandbox serve`"*.
- **Measured:** a plain `AppRun serve --port 6768 --pairing-address … --json`, as
  a non-root user, with no D-Bus and no `xvfb-run`, printed a complete
  `orca_server_ready` block with a live pairing URL in under 60 seconds. Orca
  started and owned its own `Xvfb :99`.

This was presented as the gate that decides whether the whole plan is viable.
It is not a gate on v1.4.185. Keep gate 1 anyway — it costs three minutes and it
is how you would find out if this ever regresses — but do not plan around it.

### 2.3 "#9047 means PTYs may not work" — real, but narrower than described

The issue is open, and it is specifically about a **pure browser web client**
operating workspaces owned by the server's own `local` host. It is not a
statement that headless PTYs are broken. Gate 2 drives
`terminal create → send → read` headlessly and passes. If you plan to work
primarily from the **web** client rather than desktop or mobile, read that issue;
otherwise it does not apply.

### 2.4 "#9206: don't use `ORCA_WORKTREE_PATH`, it is empty" — WSL-only, fixed

The issue is closed, root-caused in the maintainer's own comment to a fixed
`WSLENV` passthrough allowlist that dropped the variables crossing the
`wsl.exe` boundary — a Windows/WSL path, not Linux, and shipped fixed well before
v1.4.185. **Measured** in a container on v1.4.185, the setup hook receives:

```
ORCA_ROOT_PATH=/home/agent/proj
ORCA_WORKTREE_PATH=/home/agent/orca/workspaces/proj/gate2
ORCA_WORKSPACE_NAME=gate2
ORCA_USER_DATA_PATH=/home/agent/.config/orca
ORCA_APP_VERSION=1.4.185
```

Using `$PWD` anyway (as this kit does) is fine and costs nothing — but the stated
reason for it was wrong, and "this variable is unreliable" would have sent you
looking for phantom bugs.

### 2.5 "Extracting the AppImage is the key insight and the docs don't mention it" — the advice is right, the attribution is wrong

The extraction advice is correct and this kit follows it. But upstream documents
it, in a section that names Docker directly: *"Docker commonly has no FUSE
device. Use `--appimage-extract` once or `--appimage-extract-and-run`; neither
requires a privileged container."* It even tells you to invoke
`squashfs-root/AppRun`.

That matters because the doc also carries the parts the research then missed —
including the file-mode requirements below.

### 2.6 Memory sizing is 2–4× too high

The 1–2 GB idle figure comes from a third-party VPS blog post. **Measured** in
this kit: **206 MiB** at readiness, **~500 MiB** settled, **223 MiB** with a
worktree and a live PTY. Budget the agents (2–4 GB each, concurrent), not the
runtime. Reserving 5–10 GB for "five runtimes" was a phantom cost — and in this
topology there is only one runtime anyway.

### 2.7 The Dockerfile does not work

Six defects, in the order they would bite you:

1. **Missing Electron libraries.** On a slim base, `ldd squashfs-root/orca-ide`
   reports **20 missing sonames** (`libgtk-3.so.0`, `libnss3.so`, `libatk`,
   `libcups`, `libasound`, `libxkbcommon`, …). Upstream's prerequisite list
   (`curl file jq xvfb zlib1g-dev`) assumes a real desktop-ish host, and the
   official `.deb` does not declare them either — its `Depends:` is only
   `python3, python3-gi, gir1.2-atspi-2.0, at-spi2-core, xdotool, xclip, xvfb`.
   Nothing pulls them in for you. The container cannot start without them.
2. **`ENTRYPOINT ["/entrypoint.sh"]` with no `COPY`.** The file never enters the
   image.
3. **`/opt/orca/squashfs-root/orca` does not exist.** The extracted binary is
   `orca-ide`, and upstream tells you to launch `AppRun` (which sets up the
   bundle environment).
4. **`chown -R orca:orca /opt/orca`** inverts upstream's hardening: *"Keep the
   install directory root-owned: the service needs to read and execute the
   AppImage, but must not be able to replace it."* The real problem it was
   papering over is different and undocumented in the research —
   `--appimage-extract` creates `squashfs-root` with mode **0700**, so the
   service user gets `Permission denied` before Orca ever runs. The fix is
   `chmod -R go+rX` while keeping root ownership.
5. **`releases/latest/download`** makes the image unreproducible. Orca has no
   headless `--version`; upstream's advice is to pin a tag and record it. This
   kit pins the tag *and* verifies a sha256.
6. **No `chrome-sandbox` setuid.** Extraction leaves it `0755`; a non-root user
   on a host without unprivileged user namespaces then loses the embedded
   browser. `chmod 4755` at build time.

### 2.8 The port hook has two bugs and a wrong range

```bash
PORT=$(( 3100 + h % 400 ))            # 3100-3499
sed -i "s/^PORT=.*/PORT=$PORT/" .env  # silent no-op when .env has no PORT line
```

- `sed` only *replaces*. If `.env` has no `PORT=` line, nothing is written, the
  app falls back to its default port, and every worktree collides — the exact
  failure the hook exists to prevent. Append when the key is absent.
- `cksum % 400` **collides**. Two workspaces can hash to one port with no probe
  and no ledger. This kit hashes for a stable starting point, then probes for a
  free slot and records the reservation (releasing it in the archive hook).
- The range is `3100–3499`, but the suggested publish range was `3100-3500`.

### 2.9 `-p 3100-3500:3100-3500` is the wrong mechanism here

401 published ports means 401 userland proxy processes. And in a Docker Sandbox
you do not publish with `docker -p` at all: the kit declares
`ports: [{container: 6768}]`, and the host pins it with
`sbx ports <sandbox> --publish 6768:6768`. Preview ports work the same way. The
kit defaults to a 20-port range and documents it in [GUIDE.md](GUIDE.md).

### 2.10 `make g++ python3` for "compiling node-pty" is not needed

The release ships node-pty prebuilt, with a `.symver` patch pinning
`openpty`/`forkpty`/`pthread_sigmask` to old symbol versions, plus a packaging
gate that fails the release if any bundled binary needs newer glibc than 20.04
provides. No compiler is required at runtime, and none is installed here.

---

## 3. What was missing entirely

Each of these is handled in the kit, and each is a real failure mode:

| Gap | Consequence | Where handled |
| --- | --- | --- |
| Readiness check | "the port is open" is not "pairing is available" | `orca-pair` parses the `orca_server_ready` JSON contract |
| Idempotent start | a kit startup command reruns on every container restart; a second runtime exits `3` | `orca-serve` returns 0 when one is already running |
| Stale `SingletonLock` | after an unclean stop Orca exits `3` forever | cleared by `orca-serve` when no live owner exists |
| Worktree location | worktrees live in `~/orca/workspaces`, **not** in the repo — the research's mount list said "repo + worktree dir" | documented; it is inside the sandbox, so it needs no mount |
| Rollback hazard | a newer build rewrites `orca-data.json`; an older build silently drops fields | documented, with the profile-copy step |
| Telemetry egress | `us.i.posthog.com` fails DNS on a firewalled host and logs a stack trace per flush | denied in `permissions.network.deny` |
| GitHub asset `HEAD` → 401 | through a credential-injecting proxy a `curl -I` on a release asset returns 401 and reads as a firewall block | installer only does GET; documented |
| Pairing offer is a credential | it carries a device token and E2EE key material | `orca-pair` says so before printing it |
| Secrets in saved templates | `sbx template save` captures the whole filesystem, secrets included | documented; use `sbx secret set` |
| Governance precedence | with org governance active, kit `allow` rules are ignored and only org rules grant access | documented in GUIDE.md §12c |

## 4. Corrected decisions

| Decision | Research | Corrected |
| --- | --- | --- |
| Where Orca runs | in the sandbox image | same — as a template and/or kit, using the documented customisation path |
| Base image | Ubuntu 22.04 (avoid 24) | `docker/sandbox-templates:claude-code` (Ubuntu 26.04); 22.04/24.04 also verified |
| Install | extract AppImage | same — plus `AppRun`, `go+rX`, root-owned, setuid `chrome-sandbox` |
| Version | `latest/download` | pinned tag + sha256, recorded in `/opt/orca/VERSION` |
| Deps | `curl libfuse2 xvfb` + `make g++ python3` | upstream prereqs + ~24 Electron libs + the `.deb` Depends; no compiler |
| Non-root user | create one | the sandbox base already provides `agent` at uid 1000 with sudo |
| Zombie reaping | not mentioned | the base image's `tini` entrypoint already handles it |
| Xvfb | manage it yourself | let Orca own it; it starts `:99` itself and stops it cleanly |
| Ready signal | read stdout | parse the `orca_server_ready` JSON contract |
| Port exposure | `docker -p` range | kit `ports:` + `sbx ports --publish` |
| Port range | `3100-3500`, hash only | probe + ledger, 20 ports |
| First gate | "#9759 may kill the plan" | gate 1 passes; keep it as a regression check, not a decision point |

## 5. A correction to this kit's own first design

The first version of this kit ran Orca in a **nested Docker container inside the
sandbox**, with a Compose file, a custom entrypoint, `tini`, `shm_size`, uid
mapping, and named volumes for state.

That was wrong, and worth recording because the reasoning is a common one: it
was built to avoid depending on a sandbox-customisation mechanism I had not
read. Docker Sandboxes documents exactly that mechanism — templates and kits —
and once you use it, the entire nested layer is redundant:

| Nested-container concern | Resolved by |
| --- | --- |
| a non-root user with sudo | the base image ships `agent` at uid 1000 |
| an init to reap Xvfb zombies | the base image's entrypoint is already `tini --` |
| `shm_size` for Chromium | the sandbox VM's own `/dev/shm` |
| uid/gid matching on a bind-mounted repo | there is no bind mount; the repo is already in the sandbox |
| volumes for `~/.config/orca` | the sandbox filesystem persists for its lifetime |
| two port hops (container → sandbox → host) | one: kit `ports:` + `sbx ports --publish` |
| Node and Claude Code in the image | already in the `claude-code` base |

The nested design also cost a second copy of the toolchain, a second
`docker build` cache to keep warm, and a second place for a bug to hide. The
package-list discovery, the file modes, the setuid fix, the readiness contract
and the gates all carried over unchanged — that work was about Orca, not about
where it ran.

## 6. Later additions, and what was verified for them

Three capabilities were added after the first pass. What each rests on:

| Capability | Verified how |
| --- | --- |
| Several projects, one runtime | gate 3: repos at `/home/agent/alpha` and `/srv/beta` registered in one runtime; `orca repo add` on an already-registered path returns ok, so `orca-projects sync` is safe on every start |
| Several agents, one runtime | gate 3: `opencode` 1.18.19 and `pi` 0.84.2 launched in two worktrees and observed running **concurrently**; Orca resolves an agent by binary name (`detectCmd`/`launchCmd` in `src/shared/tui-agent-config.ts`) |
| Same worktree name in two projects | gate 3: the port ledger is keyed by project *and* name, so `alpha/shared-name` got 3112 and `beta/shared-name` 3116 |
| `omp` not installed | its CLI exits with `env: 'bun': No such file or directory` on this base |
| `orca` from inside an Orca terminal | verified: `orca worktree current`, `worktree ps` and the kit's `orca-projects` all run in a worktree pane; Orca exports `ORCA_TERMINAL_HANDLE`/`ORCA_WORKTREE_PATH`/`ORCA_ROOT_PATH` there |
| Create once, re-attach by name | documented and unambiguous: `--kit`, `--template`, workspaces and `--publish` are create-time; `sbx run --name <n>` re-attaches from anywhere |
| Mobile over the internet | **cloudflared inside the sandbox does not work, structurally.** Registration succeeds through the proxy and yields a URL, but the tunnel transport is raw TLS to a Cloudflare edge IP against a CA compiled into cloudflared: measured `TLS handshake with edge error: EOF` on 7844 and 443, with SRV discovery bypassed via `--edge`. Allowing `*.argotunnel.com` cannot fix a pinned CA. Separately the resolver answers A but not SRV records, which breaks edge discovery on its own. The tunnel therefore runs on the **host** (`scripts/host-tunnel.sh`) |
| Profile survives a sandbox recreate | verified (gate 4): upstream states plainly that `sbx rm` deletes everything inside, so the snapshot goes on a host-mounted dir. After destroy+restore the runtime's **E2EE public key** is byte-identical, the paired-device registry and project list come back, and `auto-restore` is a no-op when a profile exists. `runtimeId` is *not* the invariant — it is minted per process and changes on every start |
| Profile on a host mount | verified (gate 5): A binds `~/.config/orca` to a mounted directory, pairs, registers a project, is **destroyed**; a fresh B mounting the same directory comes up with a byte-identical E2EE public key and the same project list, with no snapshot and no restore. The gate also pinned down the precondition: Orca writes its registry to `profiles/local-default/orca-data.json` and flushes on shutdown, so an unstopped `sbx rm` loses the last writes — the first run of this gate failed for exactly that reason |
| Headless upgrade | verified: `orca-upgrade apply` took a live sandbox from v1.4.185 to v1.4.187 — tag and asset digest resolved from the GitHub release API, sha256 verified, the previous build kept for rollback, the runtime stopped and restarted. It refuses while a worktree has a live terminal, and refuses a downgrade without `--force` |
| Clean shutdown time | measured: **62 s** on a runtime that had been up and working, 2–3 s on a freshly started one — it flushes orchestration.db, worktree metadata and terminal history on the way out. `orca-serve stop` waits up to `ORCA_STOP_GRACE` (120 s) before escalating |
| `orca serve --mobile-pairing` | **verified.** With the flag, the readiness block reports `pairing.scope: "mobile"` and carries `pairing.qr` (an ANSI-rendered QR); without it, `scope: "runtime"`, no `qr`, and a `webClientUrl` instead. The two scopes are alternatives. An earlier pass here recorded this as "inconclusive" -- that was a bad test: it checked a `pairing.mode` field that does not exist and read a stale readiness line from an untruncated log. `orca-pair --mobile` now switches scope and prints the QR |
| Orca Relay | **not verified.** The binary carries `https://relay.onorca.dev` (director) and `https://login.onorca.dev/v1/desktop/auth/relay-token`, overridable via `ORCA_RELAY_URL` / `ORCA_CLOUD_API_URL`. A relay token needs an Orca Cloud sign-in and the headless CLI exposes no sign-in command, so this stays plausible-but-unproven. The domains are allowed so the path is not blocked |

Gate 5 caught two more bugs in this kit. `orca-serve` treated a **zombie** pid as
a running runtime — `kill -0` succeeds on a defunct process — so after an
unclean exit the kit's own startup command would have reported "already running"
and never started Orca again. And its stop path allowed 20 s before escalating
to SIGKILL, which is a third of what a busy runtime actually needs; the script
was killing the process it had just asked to flush its state.

That finding also caught a bug in this kit's own `orca-tunnel`: it set the
pairing address the moment a URL appeared, before the tunnel had registered a
connection — leaving the runtime advertising a hostname that resolves and
answers nothing. It now waits for `Registered tunnel connection` and prints the
diagnosis instead.

Gate 4 also corrected an assumption of mine: I first asserted `runtimeId` should
be stable across a restore. It is not, and it never was — the identity that
matters for pairing is the keypair in `~/.config/orca/orca-e2ee-keypair.json`.
Asserting the wrong invariant would have shipped a gate that fails on a
perfectly good restore.

One upstream detail worth repeating because it changes behaviour silently: Orca
strips `--dangerously-skip-permissions` for agents that never supported it —
`opencode` and `kilo`, per `UNSUPPORTED_TUI_AGENT_ARGS` in
`src/shared/tui-agent-launch-defaults.ts`. Those agents launch in their normal
permission mode, not full-auto, whatever the Claude-shaped default suggests.

## 7. What the topology actually costs

The kit replaces *N sandboxes, one session each* with *one sandbox, N Orca
worktrees*. `scripts/bench-topology.sh` measures both on the same image with the
same agent binary, plus a control — the same agents in one container with **no
Orca** — which separates "consolidating N cgroups into one" from "what Orca
itself costs". Memory is cgroup `memory.current` less inactive file cache, i.e.
what the host actually spends; summed RSS would double-count shared pages by
several hundred MiB.

```
make bench N=8
```

| `opencode` live in every session | N=4 | | N=8 | |
| --- | --- | --- | --- | --- |
| | **memory** | **disk** | **memory** | **disk** |
| A — N sandboxes | 2267 MiB | 1092 MiB | 5050 MiB | 2180 MiB |
| B — one sandbox + Orca | 2524 MiB | 400 MiB | 4640 MiB | 477 MiB |
| C — one sandbox, no Orca | 2156 MiB | — | 4732 MiB | 408 MiB |
| Orca runtime, idle | 207 MiB | | 204 MiB | |
| idle container, no agent | 2 MiB each | | 2 MiB each | |

**Memory is close to a wash, and which side wins depends on N.** At N=4 the
Orca sandbox costs **257 MiB more** than four separate ones; at N=8 it costs
**410 MiB less**. Consolidation saves duplicated file-backed pages — the agent
binary and its Electron/Node text are charged once instead of N times — and that
saving grows with N while Orca's ~205 MiB runtime does not. Interpolating the
two points puts the crossover at roughly **five or six concurrent sessions**.
Run-to-run noise is a few percent (the harness samples until two readings are
within 2 %, which is ±50 MiB at N=4 and ±95 MiB at N=8), so at N=8 the B-vs-C
gap is inside the noise: Orca's cost, once you have consolidated, is close to
just the flat runtime.

Do not pick a topology on this. The honest summary is *the memory is about the
same*, and what actually decides it is below.

- **The agents dominate, and no topology shrinks them.** 555–630 MiB per live
  agent TUI is ~90 % of the bill on both sides. Size the host for the agents you
  intend to run *concurrently*; the runtime is a rounding error next to four
  agents.
- **Disk is the one large, reproducible difference: 4.6×.** And it is not the
  image — image layers are already shared between containers. It is `$HOME`:
  launching `opencode` once writes **272 MiB** into `~/.local/share`, and that is
  per container. Eight sandboxes pay it eight times (2180 MiB measured, 8 × 272
  almost exactly); one sandbox pays it once. Checkouts and `node_modules` cost
  the same either way — an Orca worktree is a full checkout, exactly like a
  per-sandbox clone.
- **An idle sandbox is nearly free — 2 MiB.** Keeping sandboxes around for
  isolation costs almost nothing; the cost arrives with the agent, not the
  sandbox. "Too many sandboxes" is not a memory problem.
- **The startup numbers are a floor, not a forecast.** 8 × `docker run` is 1.9 s
  and 8 × `orca worktree create` is 9.2 s, but `docker run` is not `sbx run`:
  creating a real sandbox also runs the kit's install commands and sets up the
  network policy, and without the template it downloads and extracts ~200 MiB of
  Orca — per sandbox. `orca worktree create` needs none of that.
- **The costs that do not appear in any of these numbers are the per-sandbox
  ones you pay by hand**: authenticating every agent, pairing, network policy,
  registering projects, publishing ports. Per sandbox in one topology, once in
  the other. It runs the other way too: what N sandboxes buy, and one sandbox
  cannot, is isolation *between* sessions — see the trade-off table in the
  README.

An earlier version of this benchmark measured each phase at a fixed delay after
the agents appeared. That was wrong: the agents keep loading for a minute or
more and not at the same rate, so it compared three different points on three
different curves — at N=2 it reported the no-Orca control as *more* expensive
than N containers, which cannot be true. The convergence sampling above replaced
it, and it moved the headline conclusion from "16 % cheaper" to "about the same".
Method caveats that remain: the benchmark repo is trivial, so per-worktree disk
is understated on both sides equally, and the N-sandbox agents self-updated
(`opencode` 1.18.19 → 1.18.21) while the Orca-launched ones used the baked
binary.

### 6.1 A bug the first five gates could not see

`orca-state auto-restore` is the kit's second startup command, `background:
false`, and `ORCA_STATE_DIR` is empty by default. On that default it called
`resolve_dir`, which **dies**:

```
orca-state: no snapshot directory. Pass one, or set ORCA_STATE_DIR.
```

`sbx` stops the chain there, so `orca-serve` never ran. The symptom is a sandbox
with no runtime and, because `orca-serve` truncates the log only just before it
launches, *no log at all* — `orca-pair` reports
`(no log at /home/agent/.local/state/orca/serve.log)`, which points nowhere near
the cause.

Gates 1–5 all install the helper scripts themselves and call `orca-serve`
directly, so none of them exercised the chain sbx actually runs. Gate 6 does:
it reads `spec.yaml` rather than restating it, runs the install and startup
commands in declared order with only the spec's env defaults, asserts every
blocking command exits 0, asserts a runtime came up, and reruns the chain to
stand in for a container restart. Verified to fail on the old `orca-state` and
pass on the fixed one.

The rule this leaves behind: **a startup command must exit 0 on the kit's own
default configuration.** "Not configured" is a success case, not an error.

### 6.2 The runtime came up once, then never again

Orca starts its own Xvfb and leaves `/tmp/.X99-lock` behind. That file is in the
container filesystem, so it survives `sbx stop` and a container restart — the
Xvfb process does not. On the next start Orca sees the lock, concludes the
display is taken, does not spawn a server, and Electron exits:

```
Missing X server or $DISPLAY
The platform failed to initialize.  Exiting.
```

Reproduced deterministically: first start ready → `docker restart` → the lock is
still there with no process behind it → second start fails with exactly that
log → `rm /tmp/.X99-lock` alone → ready again. The socket
`/tmp/.X11-unix/X99` is harmless.

This is why the symptom looked like "it worked when I created the sandbox and
stopped working later": a fresh sandbox has no lock.

`orca-serve` now clears X locks whose pid is gone, next to the Chromium
SingletonLock it already cleared — a live X server keeps its display. Gate 7
restarts the container and asserts the runtime comes back.

Five of the first six gates create a container, use it, and destroy it. None of
them restarted one, which is the single most ordinary thing a user does.

### 6.3 `--set` was a silent no-op

`orca-pair --set` writes `~/.config/orca-kit/pairing-address`, and `orca-serve`
read `ORCA_PAIRING_ADDRESS` **first**. The kit declares that variable with a
default of `127.0.0.1:6768`, so the env always won and the file was never
consulted. Every `--set` reported success and changed nothing.

The damage is worst on the path it exists for. `host-tunnel.sh` sets the tunnel
hostname, then prints a pairing code — which still carried
`"endpoint":"ws://127.0.0.1:6768"`. A phone given that code dials its own
loopback. The script printed `advertised: ws://127.0.0.1:6768` two lines below
its own success message and asserted nothing.

Fixed both ends: the file now wins over the env (the env is a create-time
default, the file is a deliberate override), and `host-tunnel.sh` reads
`advertisedEndpoint` back and fails loudly if the tunnel host is not in it.
Verified with the kit's own default present: `--set` now moves the advertised
endpoint to `wss://…`.

This is the second bug in `orca-tunnel`/`host-tunnel.sh` found by actually
running the tunnel flow rather than reasoning about it. The first was setting
the address before the tunnel had registered.

### 6.4 sbx stops a sandbox that nothing is attached to

`sbx` 0.39.0 stops a sandbox once no **agent** session is attached, and a
headless Orca runtime does not count. The pairing address then stops answering
and the client reports `ERR_CONNECTION_REFUSED` against a URL that is still
perfectly well-formed. There is no idle setting anywhere in the CLI: `sbx
daemon` has none, `sbx diagnose` reports none, `sbx settings` does not exist.

Two workarounds were shipped and both were wrong:

- `sbx run --detached` (`make up`, first version) — the sandbox still stopped.
- a background `sbx exec … sleep infinity` (`make hold`) — the sandbox still
  stopped. I inferred this one would work from a `sleep` process that survived
  a wait, which says nothing about whether the sandbox did; it was an inference
  presented as a measurement, and it should not have shipped.

`make up` now runs an actual agent session inside a detached `tmux`, which is
the only mechanism observed to hold a sandbox open. `make hold` is gone.

## 8. Version this was checked on

The kit pins **v1.4.187** (released 2026-08-21). The audit in sections 1–5 was
carried out on **v1.4.185**, and all five gates were re-run on v1.4.187 after the
bump — the sha256 in `install-orca.sh` was verified against a download taken
independently of the release API, and cross-checked against the sha512 that
electron-builder recorded in `latest-linux.yml` at build time, which is a
separately produced value rather than a restatement of the same one.

The benchmark numbers in section 7 were measured on v1.4.185 and were not
re-taken; nothing in that release changed the agents, which are ~90 % of what it
measures.

## 9. Reproducing this

```bash
make template   # builds on docker/sandbox-templates:claude-code, verifies the sha256,
                # and fails the build if any soname is missing
make verify     # gates 1-4, throwaway containers, ~6 min, no sbx needed
make bench N=8  # the topology comparison in section 7, ~8 min
```

Measurements above came from those gates on a 16-core / 14 GB host,
Docker 29.7.1, `overlayfs`. Verified base images: the sandbox
`claude-code` template (Ubuntu 26.04), plus stock `ubuntu:24.04` and
`ubuntu:22.04`.

Not verified here, because `sbx` is a host CLI and was not available in the
environment this was built in: `sbx kit validate/pack/push`, `sbx template load`,
`sbx run --kit`, and `sbx ports`. Those commands follow the documented syntax;
run `make kit-validate` first on your host, and treat that as the third gate.
