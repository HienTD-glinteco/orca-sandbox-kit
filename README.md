# orca-sandbox-kit

Run an [Orca](https://github.com/stablyai/orca) runtime **inside a Docker
Sandbox**: one sandbox, many projects, several coding agents side by side,
steered from a desktop or a phone.

- **many projects** — mount them at their host paths and register each with the
  runtime; worktrees for all of them live in one place
- **many agents** — Claude Code, OpenCode and Pi are installed and launchable
  per worktree; Orca finds an agent by its binary name on PATH
- **from a phone** — [MOBILE.md](MOBILE.md) covers the tunnel and Tailscale
  paths, and why the tunnel client belongs on the host rather than the sandbox
- **survives a recreate** — snapshot the Orca profile to a host-mounted dir and
  a fresh sandbox comes back paired, with its projects and ports intact

The sandbox is already the security boundary. Orca is installed into it — as a
[template](https://docs.docker.com/ai/sandboxes/customize/templates/), a
[kit](https://docs.docker.com/ai/sandboxes/customize/kits/), or both. No nested
container, nothing to keep in sync.

Every decision here was tested against Orca **v1.4.185** running in
`docker/sandbox-templates:claude-code` (Ubuntu 26.04). What was measured, and
what the usual advice gets wrong, is in [AUDIT.md](AUDIT.md).

## Two ways in

**Kit only** — nothing to build. The kit installs Orca at sandbox creation
(~200 MB download, once per sandbox).

```bash
sbx policy allow network github.com,objects.githubusercontent.com,registry.npmjs.org,api.anthropic.com
sbx run claude --kit ./kit/
```

**Template + kit** — build the image once, then every sandbox starts with Orca
already in it.

```bash
make template          # docker build on top of docker/sandbox-templates:claude-code
make template-load     # docker image save | sbx template load   (no registry needed)
sbx run claude --template orca-sandbox-template:v1.4.185 --kit ./kit/
```

Then, from the host:

```bash
sbx run claude --template orca-sandbox-template:v1.4.185 --kit ./kit/ \
  --publish 6768:6768 ~/work/project-a ~/work/project-b ~/reference:ro

sbx exec orca -- orca-projects add /home/you/work/project-a /home/you/work/project-b
sbx exec orca -- orca-pair                # the pairing URL for your client
```

Extra workspaces keep their **absolute host paths** inside the sandbox, so the
path you mount is the path you register. Only the first one is the primary
workspace, and only it is affected by `--clone`.

That long command runs **once**. `--kit`, `--template`, the workspace list and
`--publish` are all create-time, so afterwards the name is the whole command:

```bash
sbx run --name orca      # re-attaches from any directory; make attach
```

`make` wraps all of these — `make help`.

## What's in it

| | |
| --- | --- |
| `kit/spec.yaml` | schema v2 mixin over `claude`: network allow/deny, port 6768, env, install + startup commands, agent instructions |
| `kit/files/home/.local/bin/` | `orca-serve` (idempotent startup) and `orca-pair` (readiness + pairing URL) |
| `kit/files/home/.local/libexec/` | `install-orca.sh` + verified package lists — the same installer the template uses |
| `template/Dockerfile` | bakes that installer into the sandbox base image |
| `kit/files/home/.local/bin/orca-projects` | register/clone several repos in one runtime |
| `kit/files/home/.local/bin/orca-tunnel` | outbound-only Cloudflare tunnel for phone access |
| `kit/files/home/.local/bin/orca-state` | snapshot/restore the profile across `sbx rm` |
| `orca/` | `orca.yaml` + lifecycle hooks that give each worktree its own dev-server port |
| `scripts/gate-*.sh` | the two tests that decide whether this works, in ~3 minutes, with plain docker |
| `scripts/doctor.sh` | sandbox-side health check |
| `SETUP.md` | pairing reachability, network policy, secrets, clone vs direct mode |

The kit works with or without the template because `install-orca.sh` is
idempotent: with the template baked in it prints "already installed" and exits 0.

## Verify before you invest

```bash
make verify
```

Four gates, run with plain docker against the template image — no `sbx`, no
sandbox, no config:

- **Gate 1** — the runtime reaches serve mode as the non-root `agent` user,
  binds a listener, and mints a pairing offer, with no D-Bus session and no
  manual Xvfb. It also asserts `orca-serve` is idempotent, because that script
  is a kit startup command and reruns on every container restart.
- **Gate 2** — `repo add` → `worktree create` (with the setup hook) →
  `terminal create` → `send` → `read`, and prints the `ORCA_*` variables your
  hooks receive **on your version**.
- **Gate 3** — two repos at unrelated absolute paths in one runtime, a worktree
  in each with the *same name* running *different agents* (`opencode` and `pi`
  concurrently), and asserts the two got distinct preview ports.
- **Gate 4** — sandbox A pairs and registers a project, snapshots to a shared
  volume and is destroyed; a fresh sandbox B restores and comes back with the
  **same E2EE keypair** (so paired clients reconnect) and the same project list.

All four pass on `docker/sandbox-templates:claude-code`.

## Driving Orca from inside Orca

Every `orca` command works from a terminal Orca itself opened — the agent in a
worktree can inspect and steer the fleet it belongs to. Verified inside a
worktree terminal:

```
$ orca worktree current --json     # resolves the worktree from the cwd
$ orca worktree ps                 # demo refs/heads/inide  live:2  pty:yes  unread:no
$ orca-projects list               # /home/agent/demo
$ echo $ORCA_TERMINAL_HANDLE       # term_5682776f-...  the pane's own id
```

Orca exports `ORCA_TERMINAL_HANDLE`, `ORCA_WORKTREE_PATH`, `ORCA_ROOT_PATH` and
friends into every managed terminal, so an agent can identify itself and act on
its own worktree. The `orchestration` subcommands exist for exactly this.

Two caveats. First, an agent that can run `orca terminal send` can drive *other*
worktrees — the isolation trade-off below, in concrete form. Second, upstream
notes that in an Orca **SSH workspace or the WSL bridge** the `orca` shim
forwards to the Orca host and refuses to run locally; that does not apply here,
where the runtime is in the same sandbox.

## The trade-off you are making

One sandbox, N worktrees. That is the model Orca is built for, and it removes
nearly every operational cost of running N runtimes: pair once, one profile, one
place to upgrade, no branch-name collisions.

What it costs, stated plainly:

|  | sandbox per session | this kit |
| --- | --- | --- |
| host protected from agents | yes | yes |
| session A can reach session B | no | **yes** |
| blast radius of one bad agent | that session | every session in the sandbox |
| one crash / OOM takes down | that session | every session |

Orca launches agents with permission prompts bypassed by design
(`--dangerously-skip-permissions` for Claude, `--yolo` for others). N agents then
share one uid, one filesystem, one network namespace, and can read, modify and
kill each other's work — including Orca's own state directory.

If your sandbox-per-session exists to keep agents off your machine, you lose
nothing. If it exists because sessions must not touch each other, this is a
deliberate step down, and the honest alternative is N sandboxes with Orca SSH
targets rather than pretending this is equivalent.

## Facts worth knowing before you tune anything

- **Memory**: the runtime plus its managed Xvfb is **~200–500 MB**, not the
  1–2 GB quoted by VPS guides. Budget the agents, not the runtime: 2–4 GB each,
  concurrently.
- **Worktrees are not in your repo.** They live under
  `~/orca/workspaces/<project>/<name>`.
- **State** is `~/.config/orca` — profile, worktree metadata, terminal history,
  paired-device keys. It is independent of the binary, so upgrading Orca does
  not force clients to re-pair. It lives for the sandbox's lifetime, and `sbx rm`
  takes it with it — which is what `orca-state` and `ORCA_STATE_DIR` are for.
- **One runtime per profile.** A second process on the same profile exits `3`.
  `orca-serve` checks first and returns 0 instead of starting one.
- **Ports collide.** One network namespace for N worktrees means N dev servers
  fighting for :3000. `orca/hooks/setup.sh` assigns each worktree a stable port
  and records it; `archive.sh` releases it. The reservation is keyed by
  *project and* worktree name, because `fix-login` in two projects is two
  different worktrees.
- **Each agent authenticates separately.** Installing `opencode` or `pi` gets
  you the binary, not a session. An unauthenticated agent starts and then sits
  at its own login prompt; log in once per sandbox with
  `sbx exec -it orca -- opencode auth login` (or the agent's equivalent).
- **`omp` is not installed.** Its CLI needs `bun`, which the base image does not
  ship. Add bun to the template first if you want it.
- **The pairing URL is a credential** — a device token plus E2EE key material.
  Treat it like a password.

## Upgrading Orca

Orca never updates itself headlessly; the built-in updater only runs in the
desktop GUI. Upgrading is deliberate:

```bash
# bump ORCA_VERSION and ORCA_SHA256 in kit/files/home/.local/libexec/install-orca.sh
# (and the ARG defaults in template/Dockerfile if you use a template)
curl -fsSL https://github.com/stablyai/orca/releases/download/<tag>/orca-linux.AppImage | sha256sum
make template template-load
```

Existing sandboxes keep their old runtime until recreated. Rolling **back** is
not binary-only safe: a newer build rewrites `orca-data.json` in the current
schema and an older build can silently drop fields it does not recognise. Copy
`~/.config/orca` out of the sandbox before a downgrade.

## Sharing this kit

Nothing here holds a secret — credentials go through `sbx secret set` and the
host-side proxy, never into the image or the kit.

```bash
sbx kit validate ./kit/                       # check it is well-formed
sbx kit pack ./kit/ -o orca-runtime-kit.zip   # hand someone a file
sbx kit push ./kit/ ghcr.io/you/orca-kit:1.0  # or publish it
```

By default `sbx` only installs kits from Docker Hub. A teammate loading yours
from elsewhere needs to allow that source:

```bash
sbx settings set kit.allowedSources '["docker.io/","github.com/your-org/"]'
```

For the template, either `make template-push REPO=you/orca-sandbox:v1`, or send
the tar and let them `sbx template load`.

## Adding another agent

Orca knows ~35 agents and finds each by its binary name on PATH, so integration
is just installing the CLI. Add the package to `EXTRA_AGENT_PACKAGES` in
`template/Dockerfile`, allow its API domain in `kit/spec.yaml`, and rebuild. The
build fails if the binary does not land on PATH.

## Adding another base image

```bash
make libs BASE=docker/sandbox-templates:codex
```

It prints each missing soname next to the package that provides it. Add a list
under `kit/files/home/.local/libexec/packages/`; the installer fails loudly if
anything is still missing, so a wrong list breaks the build, not the runtime.

Note the agent variant must match: a template extending `codex` runs with
`sbx run codex`, and the kit's `requires.agent` would need to change with it.
