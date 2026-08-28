# orca-sandbox-kit

Run an [Orca](https://github.com/stablyai/orca) runtime **inside a Docker
Sandbox**: one sandbox, many projects, several coding agents side by side,
steered from a desktop, a browser or a phone.

- **many projects** — mount them at their host paths and register each with the
  runtime; worktrees for all of them live in one place
- **many agents** — Claude Code, OpenCode and Pi are installed and launchable
  per worktree; Orca finds an agent by its binary name on PATH
- **from a phone** — one command pairs the desktop and the phone to the same
  sandbox; [MOBILE.md](MOBILE.md) covers a phone off the tailnet
- **disposable sandbox** — keep the Orca profile on a host-mounted directory and
  a recreated sandbox comes back paired, with its projects and ports intact

The sandbox is already the security boundary, so Orca is installed *into* it —
as a [template](https://docs.docker.com/ai/sandboxes/customize/templates/), a
[kit](https://docs.docker.com/ai/sandboxes/customize/kits/), or both. No nested
container, nothing to keep in sync.

## Quick start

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
not to hold it. A box that stops takes the runtime with it and comes back as a
fresh container with nothing restarting it — while `sbx ls` still says
"running", because it is describing the new container.

Then, day to day:

```bash
make up                              # start it in a detached tmux agent session
make attach                          # ...or attach the agent TUI here
make session NAME=fix-login          # a worktree + an agent
make sessions                        # what every agent is doing
make down                            # stop cleanly -- always, before sbx rm
```

`make help` lists everything. Full setup, configuration and troubleshooting:
**[GUIDE.md](GUIDE.md)**.

> `sbx` is a **host** CLI, so every `make` target that wraps it runs on your
> machine, not inside the sandbox. `make verify` and `make bench` only need
> docker.

## Documentation

| | |
| --- | --- |
| **[GUIDE.md](GUIDE.md)** | setup, everyday use, what each `make` target runs, every supported setting |
| [MOBILE.md](MOBILE.md) | a phone off the tailnet: cloudflared on the host, Cloudflare Access, and Orca Relay |
| [AUDIT.md](AUDIT.md) | what was measured, what the usual advice gets wrong, and the mistakes this kit made on the way |

## What's in it

| | |
| --- | --- |
| `kit/spec.yaml` | schema v2 mixin over `claude`: network allow/deny, the container port, env, install + startup commands, agent instructions |
| `kit/files/home/.local/bin/` | `orca-serve`, `orca-pair`, `orca-projects`, `orca-profile`, `orca-state`, `orca-upgrade` |
| `kit/files/home/.local/libexec/` | `install-orca.sh` + verified package lists — the same installer the template uses |
| `template/Dockerfile` | bakes that installer and the agent CLIs into the sandbox base image |
| `orca/` | `orca.yaml` + lifecycle hooks that give each worktree its own dev-server port |
| `scripts/setup-sandbox.sh` | adopt a sandbox that was created without the kit — one command |
| `scripts/pair-sandbox.sh` | publish a free host port and issue one pairing link per client |
| `scripts/gate-*.sh` | the seven tests that decide whether this works, with plain docker |
| `scripts/bench-topology.sh` | N sandboxes vs one sandbox with N worktrees, measured |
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

**It is not a resource decision.** Measured with `make bench`, live `opencode`
sessions, same image both sides:

|  | 4 sessions | 8 sessions |
| --- | --- | --- |
| memory, N sandboxes | 2267 MiB | 5050 MiB |
| memory, one sandbox + Orca | 2524 MiB | 4640 MiB |
| container writable layer | 1092 → **400 MiB** | 2180 → **477 MiB** |

Memory crosses over around five or six concurrent sessions and both sides stay
within a few percent of each other. Disk is the one large difference (4.6×), and
it is not the image — it is the ~272 MiB of per-`$HOME` state each agent writes,
once per container. Method, the no-Orca control run, and the measurement mistake
this replaced: [AUDIT.md §7](AUDIT.md).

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
  `template/Dockerfile`, allow its API domain in `kit/spec.yaml`, rebuild. The
  build fails if the binary does not land on PATH.
- **another base image** — `make libs BASE=docker/sandbox-templates:codex`
  prints each missing soname next to the package that provides it. Add a list
  under `kit/files/home/.local/libexec/packages/`. Note the agent variant must
  match: a template extending `codex` runs with `sbx run codex`, and the kit's
  `requires.agent` changes with it.
- **a newer Orca** — `make upgrade` for a live sandbox, then bump
  `ORCA_VERSION`/`ORCA_SHA256` and `make template template-load` for new ones.
  See [GUIDE.md §9](GUIDE.md).
