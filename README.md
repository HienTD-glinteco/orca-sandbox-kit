# orca-sandbox-kit

Run an [Orca](https://github.com/stablyai/orca) runtime **inside a Docker
Sandbox** and drive it from a desktop, a browser or a phone. The sandbox holds
the runtime; the sessions you open in it are opened from a paired client.

- **paired in one command** — `make pair-all` publishes the port and issues one
  link per client; [MOBILE.md](MOBILE.md) covers a phone off the tailnet
- **many projects** — mount them at their host paths and register each with the
  runtime; worktrees for all of them live in one place
- **many agents** — the template installs Claude Code, OpenCode and Pi, and Orca
  finds an agent by its binary name on PATH. A sandbox adopted with `make setup`
  gets none of them: install the one you want yourself
- **disposable sandbox** — keep the Orca profile on a host-mounted directory and
  a recreated sandbox comes back paired, with its projects and ports intact

The sandbox is already the security boundary, so Orca is installed *into* it —
as a [template](https://docs.docker.com/ai/sandboxes/customize/templates/), a
[kit](https://docs.docker.com/ai/sandboxes/customize/kits/), or both. No nested
container, nothing to keep in sync.

## Quick start

Two ways in. They differ in one thing, and it is the one that bites later:
**only a sandbox created with `--kit ./kit/` starts its own runtime** when its
container comes back.

**A sandbox you already have.** Nothing to build:

```bash
make up SANDBOX=box1        # hold the box up -- first, always
make setup SANDBOX=box1     # install Orca, start the runtime, pair both clients
```

`--kit` is create-time and `sbx kit add` refuses a kit with static files, so
`make setup` copies the installer and the helpers in with `sbx cp` instead. What
it cannot add is the kit's **startup command** — so this box needs `make up`
after every stop, and it does not come with an agent binary.

**A sandbox this repo creates.** Costs one image build, and restarts its runtime
by itself afterwards:

```bash
make template          # build the image with Orca baked in (once, ~5 min)
make template-load     # hand it to the sandbox runtime (no registry needed)
make policy            # allow the domains the kit needs
make run PROJECTS="~/work/project-a ~/work/project-b"
make up                # hold the box up AND start the runtime -- not optional
make pair-all          # pair the desktop AND the phone, one command
```

`make up` is not optional and must come **before** anything that talks to the
runtime. `sbx` stops a sandbox when no agent session is attached, and an open
SSH session, a background `sbx exec` and `sbx run --detached` were all measured
not to hold it. The box then comes back as a *fresh container*: a `--kit` box
starts its runtime again there, an adopted one comes back with its ports still
published and nothing listening behind them — while `sbx ls` says "running"
either way, because it is describing the new container.

Then, day to day — `make` looks after the sandbox and the runtime, nothing above
them:

```bash
make up                              # every time: the box AND the runtime
make status                          # is it serving, and what is it advertising
make attach                          # look at the agent TUI in this terminal
make logs                            # tail the runtime log
make down                            # stop cleanly -- always, before sbx rm
```

Worktrees and the agents in them are Orca's job, not `make`'s — open them from a
paired client, or call the CLI that already lives in the sandbox:

```bash
sbx exec box1 -- orca worktree create --name fix-login --agent claude --setup run
sbx exec box1 -- orca worktree ps
```

`make help` lists everything. Full setup, configuration and troubleshooting:
**[GUIDE.md](GUIDE.md)**.

> `sbx` is a **host** CLI, so every `make` target that wraps it runs on your
> machine, not inside the sandbox. `make verify` is the exception: it only needs
> docker.

## Documentation

| | |
| --- | --- |
| **[GUIDE.md](GUIDE.md)** | setup, everyday use, what each `make` target runs, every supported setting |
| [MOBILE.md](MOBILE.md) | a phone off the tailnet: cloudflared on the host, Cloudflare Access, and Orca Relay |

## What's in it

| | |
| --- | --- |
| `kit/spec.yaml` | schema v2 mixin over `claude`: network allow/deny, the container port, env, install + startup commands, agent instructions |
| `kit/files/home/.local/bin/` | `orca-serve`, `orca-pair`, `orca-projects`, `orca-profile`, `orca-state`, `orca-upgrade` |
| `kit/files/home/.local/libexec/` | `install-orca.sh` + verified package lists — the same installer the template uses |
| `template/orca/Dockerfile` | bakes that installer and the agent CLIs into the sandbox base image |
| `orca/` | `orca.yaml` + lifecycle hooks that give each worktree its own dev-server port |
| `scripts/setup-sandbox.sh` | adopt a sandbox that was created without the kit — one command |
| `scripts/pair-sandbox.sh` | publish a free host port and issue one pairing link per client |
| `scripts/gate-*.sh` | the seven tests that decide whether this works, with plain docker |
| `scripts/doctor.sh` | sandbox-side health check |

The kit works with or without the template: `install-orca.sh` is idempotent, so
with the template baked in it prints "already installed" and exits 0.

## Verify before you invest

```bash
make verify
```

Seven gates, run against the template image with plain docker — no `sbx`, no
sandbox, no config:

1. the runtime reaches serve mode as the non-root `agent` user, binds a
   listener and mints a pairing offer — no D-Bus session, no manual Xvfb — and
   `orca-serve` is idempotent
2. `repo add` → `worktree create` (with the setup hook) → `terminal create` →
   `send` → `read`
3. two repos at unrelated absolute paths in one runtime, same worktree name in
   each, running `opencode` and `pi` concurrently on distinct preview ports
4. sandbox A pairs, snapshots to a shared volume and is destroyed; a fresh
   sandbox B restores and comes back with the **same E2EE keypair**
5. the same, with **no snapshot**: A keeps its profile on a mounted host
   directory and B mounts the same one
6. the kit's own install and startup commands, read out of `spec.yaml` and run
   in order with only the spec's defaults, then rerun to simulate a restart
7. the runtime comes back after the container is stopped and started — Orca
   leaves an X lock in `/tmp` that outlives its own Xvfb, and without clearing
   it the second start dies with `Missing X server or $DISPLAY`

All seven pass on `docker/sandbox-templates:claude-code` (Ubuntu 26.04) with Orca
**v1.4.187**.

## The trade-off you are making

One sandbox, N worktrees. That is the model Orca is built for, and it removes
nearly every operational cost of running N runtimes: pair once, one profile, one
place to upgrade, no branch-name collisions.

What it costs:

|  | sandbox per session | this kit |
| --- | --- | --- |
| host protected from agents | yes | yes |
| session A can reach session B | no | **yes** |
| blast radius of one bad agent | that session | every session in the sandbox |
| one crash / OOM takes down | that session | every session |

Orca launches agents with permission prompts bypassed by design. N agents then
share one uid, one filesystem and one network namespace, and can read, modify
and kill each other's work — including Orca's own state directory.

If your sandbox-per-session exists to keep agents off your machine, you lose
nothing. If it exists because sessions must not touch each other, this is a
deliberate step down, and the honest alternative is N sandboxes with Orca SSH
targets rather than pretending this is equivalent.

## Sharing this kit

Nothing here holds a secret — credentials go through `sbx secret set` and the
host-side proxy, never into the image or the kit.

```bash
make kit-validate
make kit-pack                                 # a ZIP to hand someone
make kit-push REF=ghcr.io/you/orca-kit:1.0
```

By default `sbx` only installs kits from Docker Hub, so a teammate pulling yours
from another registry has to allow that source first. The `sbx settings` command
this used to name does not exist in the CLI shipped here (`sbx --help` lists no
`settings`); check your own version before relying on a specific incantation.
Handing over the ZIP, or this repo, sidesteps the question entirely.

For the template, the cheapest option is to share **this repo** and let each
person run `make template` — the build is pinned by version and sha256, so it is
reproducible and costs no registry quota. Otherwise `make template-push
REPO=you/orca-sandbox:v1`, or send the tar and let them `sbx template load`.

## Extending it

- **another agent** — add the package to `EXTRA_AGENT_PACKAGES` in
  `template/orca/Dockerfile`, allow its API domain in `kit/spec.yaml`, rebuild. The
  build fails if the binary does not land on PATH.
- **another base image** — `make libs BASE=docker/sandbox-templates:codex`
  prints each missing soname next to the package that provides it. Add a list
  under `kit/files/home/.local/libexec/packages/`. Note the agent variant must
  match: a template extending `codex` runs with `sbx run codex`, and the kit's
  `requires.agent` changes with it.
- **a newer Orca** — `make upgrade` for a live sandbox, then bump
  `ORCA_VERSION`/`ORCA_SHA256` and `make template template-load` for new ones.
  See [GUIDE.md §9](GUIDE.md).
