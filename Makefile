# orca-sandbox-kit -- an Orca runtime inside a Docker Sandbox.
#
# Two kinds of target, and it matters which machine you are on:
#   * `sbx ...` targets run on your HOST (sbx is a host CLI)
#   * `docker ...` targets build and test the template image anywhere
#
SHELL := /bin/bash

SANDBOX      ?= orca
TEMPLATE     ?= orca-sandbox-template:v1.4.187
BASE         ?= docker/sandbox-templates:claude-code
ORCA_VERSION ?= v1.4.187
ORCA_PORT    ?= 6768
# Host-side port for `make ports` and `make tunnel`. Deliberately NOT 6768:
# that is the Orca desktop app's own runtime port, and a client pointed at it
# reaches the desktop instead of the sandbox -- it connects, exchanges keys, and
# dies at authentication with a token the desktop has never seen. Prefer
# `make pair-all`, which picks a free one per sandbox instead of pinning any.
HOST_PORT    ?= 6769
# How to draw the phone QR: half (default, always scannable), braille (half the
# width and half the height, but whether a phone can read it depends on the
# terminal font), off. A pairing QR is ~55x28 cells and overflows most windows.
QR           ?= half
AGENT        ?= claude
# sessions to compare in `make bench`
N            ?= 4
# Must match the range .orca/setup.sh assigns from (PREVIEW_PORT_BASE/_END).
PREVIEW_PORT_BASE ?= 3100
PREVIEW_PORT_END  ?= 3119

.DEFAULT_GOAL := help

## help: list targets
help:
	@echo "orca-sandbox-kit"
	@echo
	@grep -hE '^## ' $(MAKEFILE_LIST) | sed -E 's/^## ([a-z-]+): /make \1\t/' | column -t -s $$'\t' | sed 's/^/  /'
	@echo
	@echo '  first run:  make template template-load policy'
	@echo '              make run PROJECTS="~/work/a ~/work/b ~/ref:ro"'
	@echo '              make up            # REQUIRED -- holds the box AND starts the runtime'
	@echo "              make pair-all      # desktop + phone, one command"
	@echo "  after that: make attach       # name only, no flags"

# ------------------------------------------------------------- template ---

## template: build the template image (Orca baked into the sandbox base)
template:
	docker build -t $(TEMPLATE) \
	  --build-arg BASE_TEMPLATE=$(BASE) \
	  --build-arg ORCA_VERSION=$(ORCA_VERSION) \
	  -f template/Dockerfile .

## template-load: load the locally-built template into the sandbox runtime
template-load: template
	docker image save $(TEMPLATE) -o orca-template.tar
	sbx template load orca-template.tar
	@rm -f orca-template.tar
	@echo "loaded. sbx template ls"

## template-push: push the template to a registry (for teammates)
template-push:
	@test -n "$(REPO)" || { echo "usage: make template-push REPO=<you>/orca-sandbox:v1" >&2; exit 1; }
	docker build -t $(REPO) --build-arg BASE_TEMPLATE=$(BASE) \
	  --build-arg ORCA_VERSION=$(ORCA_VERSION) -f template/Dockerfile . --push

# ------------------------------------------------------------------ kit ---

## kit-validate: check the kit is well-formed
kit-validate:
	sbx kit validate ./kit/

## kit-pack: package the kit as a ZIP for sharing
kit-pack:
	sbx kit pack ./kit/ -o orca-runtime-kit.zip
	@echo "wrote orca-runtime-kit.zip"

## kit-push: publish the kit to a registry -- make kit-push REF=ghcr.io/you/orca-kit:1.0
kit-push:
	@test -n "$(REF)" || { echo "usage: make kit-push REF=<registry>/<name>:<tag>" >&2; exit 1; }
	sbx kit push ./kit/ $(REF)

# -------------------------------------------------------------- sandbox ---

## policy: allow the domains the kit needs (host-wide; the kit also declares them)
policy:
	sbx policy allow network github.com,objects.githubusercontent.com,registry.npmjs.org,api.anthropic.com

## up: start the sandbox and keep it up, detached in tmux
# sbx 0.39.0 stops a sandbox when nothing is using it, and exposes no idle
# setting. Neither `sbx run --detached` nor a background `sbx exec` prevents it;
# both were tried and the sandbox still stopped. The only thing observed to hold
# it is an attached AGENT session -- so run one, in a detached tmux session, and
# the terminal is yours again.
up:
	@command -v tmux >/dev/null 2>&1 || { \
	  echo "tmux not found. Either install it, or keep 'make attach' open in a terminal:" >&2; \
	  echo "  sbx stops the sandbox once no agent session is attached." >&2; exit 1; }
	@if tmux has-session -t $(SANDBOX) 2>/dev/null; then \
	  echo "$(SANDBOX) session already up (tmux attach -t $(SANDBOX) to see it)"; \
	else \
	  tmux new-session -d -s $(SANDBOX) 'sbx run --name $(SANDBOX)'; \
	  echo "$(SANDBOX) up in tmux; 'tmux attach -t $(SANDBOX)' to see the agent"; \
	fi
	@$(MAKE) --no-print-directory serve SANDBOX=$(SANDBOX) SERVE_OPTIONAL=1

## serve: make sure the Orca runtime is running inside the sandbox
# Holding the box up and running the runtime are two different things, and only
# a sandbox created with `--kit ./kit/` does the second one for you: the kit
# registers a startup command that runs on every container start. A sandbox
# adopted with `make setup` has no startup command, so after `sbx stop` -- or
# after sbx reaps it and ssh wakes it -- the box comes back with the ports still
# published and nothing listening behind them. orca-serve exits 0 when a runtime
# already owns the profile, so this is safe to run any time.
# SERVE_OPTIONAL=1 (what `up` passes) turns "Orca is not installed here yet"
# into a note instead of an error, so `make up && make setup` works on a box
# that has never been set up -- holding it up is a precondition of setup, not a
# consequence of it. Called on its own, `make serve` still fails in that case:
# nothing is serving, and saying otherwise would be a lie.
serve:
	@if sbx exec $(SANDBOX) -- test -x /home/agent/.local/bin/orca-serve 2>/dev/null; then \
	  sbx exec $(SANDBOX) -- orca-serve; \
	else \
	  echo "$(SANDBOX): no orca-serve -- Orca is not installed in this sandbox yet." >&2; \
	  echo "  next: make setup SANDBOX=$(SANDBOX)" >&2; \
	  [ "$(SERVE_OPTIONAL)" = "1" ]; \
	fi

## attach: re-attach to the existing sandbox -- opens the agent TUI
attach:
	sbx run --name $(SANDBOX)

## stop: stop the runtime cleanly, then the agent session, then the sandbox
stop:
	-sbx exec $(SANDBOX) -- orca-serve stop
	-@tmux kill-session -t $(SANDBOX) 2>/dev/null && echo "tmux session closed" || true
	sbx stop $(SANDBOX)

## run: create the sandbox ONCE -- make run PROJECTS="~/a ~/b ~/ref:ro"
# The FIRST path is the primary workspace; extras keep their host paths and are
# always mounted directly, so --clone only isolates the first one.
# No --publish here on purpose. It used to pin $(ORCA_PORT) on both sides, which
# is wrong twice over: 6768 belongs to the desktop Orca on this machine, and a
# second sandbox would collide with the first. Publishing is a runtime decision
# now -- `make pair-all` picks a free host port and publishes it for both
# clients. Use `make ports` only for the cases it does not cover.
run:
	sbx run $(AGENT) --name $(SANDBOX) --template $(TEMPLATE) --kit ./kit/ $(PROJECTS)

## run-notemplate: same, but let the kit install Orca at creation (nothing to build)
run-notemplate:
	sbx run $(AGENT) --name $(SANDBOX) --kit ./kit/ $(PROJECTS)

## ports: publish the runtime port -- make ports HOST_IP=100.x.y.z for a tailnet
# Without HOST_IP this binds the host's loopback only, which is right for a
# client on this machine and useless for anything else: a phone on the tailnet
# cannot reach your laptop's 127.0.0.1. Bind the tailnet address instead.
# HOST_PORT defaults to the container port, but must differ from 6768 on any
# machine that also runs the Orca desktop app, and from every other sandbox's.
ports:
	sbx ports $(SANDBOX) --publish $(if $(HOST_IP),$(HOST_IP):,)$(HOST_PORT):$(ORCA_PORT)/tcp
	@echo "now: make address ADDR=$(if $(HOST_IP),$(HOST_IP),127.0.0.1):$(HOST_PORT) && make pair"

## preview-ports: publish the per-worktree dev-server range (one call per port)
# `sbx ports` takes a single port per --publish and rejects a range:
#   invalid sandbox port: "3100-3119" is not a valid port number
# So expand it. Keep the bounds equal to the ones .orca/setup.sh hands out, or
# you publish ports no worktree uses and miss the ones they do.
preview-ports:
	@for p in $$(seq $(PREVIEW_PORT_BASE) $(PREVIEW_PORT_END)); do \
	  echo "publishing $$p"; \
	  sbx ports $(SANDBOX) --publish $$p:$$p/tcp || exit 1; \
	done
	@echo "published $(PREVIEW_PORT_BASE)-$(PREVIEW_PORT_END); 'sbx ports $(SANDBOX)' to list"

## preview-ports-off: unpublish the same range
preview-ports-off:
	@for p in $$(seq $(PREVIEW_PORT_BASE) $(PREVIEW_PORT_END)); do \
	  sbx ports $(SANDBOX) --unpublish $$p:$$p/tcp || true; \
	done

## setup: first-time setup of an EXISTING sandbox, then pair both clients -- make setup SANDBOX=box1
# For a sandbox not created with `--kit ./kit/`. Installs Orca and the helpers
# with sbx cp/exec (a kit cannot be added after create), starts the runtime,
# then hands off to pair-all. Idempotent; safe to re-run.
setup:
	@bash scripts/setup-sandbox.sh $(SANDBOX) $(PORT)

## pair-all: pair BOTH desktop and phone with one sandbox -- make pair-all SANDBOX=box1 [PORT=6769]
# The default way to bring a new sandbox online. Picks a free host port,
# publishes it twice (loopback for the desktop, tailnet for the phone), and
# issues one link per client -- they need different endpoints and different
# scopes, and neither flip disturbs a client that is already paired.
# scripts/pair-sandbox.sh carries the why for each of those three facts.
pair-all:
	@QR_STYLE=$(QR) bash scripts/pair-sandbox.sh $(SANDBOX) $(PORT)

## pair: print the pairing URL (a credential -- do not paste it anywhere)
# Reads the CURRENT offer; changes nothing. Use pair-all to set one up.
pair:
	sbx exec $(SANDBOX) -- orca-pair

## pair-mobile: switch to mobile pairing and print the QR -- QR=braille for a half-size code
pair-mobile:
	sbx exec -it $(SANDBOX) -- env ORCA_QR_STYLE=$(QR) orca-pair --mobile

## pair-desktop: switch back to the desktop/web pairing offer
pair-desktop:
	sbx exec $(SANDBOX) -- orca-pair --runtime

## address: set the address clients dial -- make address ADDR=192.168.1.50:6769
address:
	@test -n "$(ADDR)" || { echo "usage: make address ADDR=<host-or-ip>[:port]" >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-pair --set "$(ADDR)"

## projects: register mounted projects -- make projects PATHS="/home/user/a /srv/b"
projects:
	@test -n "$(PATHS)" || { echo 'usage: make projects PATHS="/path/a /path/b"' >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-projects add $(PATHS)

## projects-list: what the runtime currently owns
projects-list:
	sbx exec $(SANDBOX) -- orca-projects list

## clone: clone a repo inside the sandbox and register it -- make clone URL=git@...
clone:
	@test -n "$(URL)" || { echo "usage: make clone URL=<git-url>" >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-projects clone "$(URL)"

## tunnel: expose the runtime to the internet from the HOST (see MOBILE.md)
# The tunnel client runs on your machine, not in the sandbox: cloudflared pins
# Cloudflare's CA, which an intercepting sandbox egress can never satisfy.
tunnel:
	SANDBOX=$(SANDBOX) ORCA_PORT=$(ORCA_PORT) HOST_PORT=$(HOST_PORT) ./scripts/host-tunnel.sh $(URL)

## session: create a worktree -- make session NAME=fix-login WORKTREE_AGENT=pi
session:
	@test -n "$(NAME)" || { echo "usage: make session NAME=<branch> [PROMPT='...'] [WORKTREE_AGENT=claude|none]" >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca worktree create --name "$(NAME)" \
	  $(if $(filter-out none,$(or $(WORKTREE_AGENT),claude)),--agent $(or $(WORKTREE_AGENT),claude),) \
	  --setup run $(if $(PROMPT),--prompt "$(PROMPT)",) --json

## fanout: create several sessions at once -- make fanout ARGS="name1 'prompt' name2 'prompt'"
# Wrapper over `make session`; scripts/fanout.sh has the naming caveat.
fanout:
	@test -n "$(ARGS)" || { echo 'usage: make fanout ARGS="<name> <prompt> [<name> <prompt>...]"' >&2; exit 1; }
	@SANDBOX=$(SANDBOX) bash scripts/fanout.sh $(ARGS)

## sessions: what every agent is doing
sessions:
	sbx exec $(SANDBOX) -- orca worktree ps

## logs: tail the runtime log inside the sandbox
logs:
	sbx exec $(SANDBOX) -- tail -f /home/agent/.local/state/orca/serve.log

## state-save: snapshot the Orca profile to a host-mounted dir (survives sbx rm)
state-save:
	@test -n "$(STATE_DIR)" || { echo 'usage: make state-save STATE_DIR=/home/you/orca-state  (a HOST-mounted path)' >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-state save "$(STATE_DIR)" $(if $(WITH_WORKTREES),--with-worktrees,)

## state-restore: restore the newest snapshot into a fresh sandbox
state-restore:
	@test -n "$(STATE_DIR)" || { echo 'usage: make state-restore STATE_DIR=/home/you/orca-state' >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-state restore "$(STATE_DIR)"

## state-list: snapshots available
state-list:
	@test -n "$(STATE_DIR)" || { echo 'usage: make state-list STATE_DIR=/home/you/orca-state' >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-state list "$(STATE_DIR)"

## profile-bind: move the Orca profile onto a host-mounted dir (survives sbx rm)
profile-bind:
	@test -n "$(PROFILE_DIR)" || { echo 'usage: make profile-bind PROFILE_DIR=/home/you/orca-profile  (a HOST-mounted path)' >&2; exit 1; }
	sbx exec $(SANDBOX) -- orca-profile bind --dir "$(PROFILE_DIR)" $(if $(WITH_CREDS),--with-creds,)

## profile-status: is the profile inside the sandbox or on the host?
profile-status:
	sbx exec $(SANDBOX) -- orca-profile status

## upgrade-check: is there a newer Orca release?
upgrade-check:
	sbx exec $(SANDBOX) -- orca-upgrade check

## upgrade: install the newest Orca and restart the runtime -- make upgrade TO=v1.4.187
upgrade:
	sbx exec $(SANDBOX) -- orca-upgrade apply $(if $(TO),--to $(TO),)

## upgrade-watch: check daily in the background -- make upgrade-watch APPLY=1
upgrade-watch:
	sbx exec $(SANDBOX) -- orca-upgrade watch $(if $(APPLY),--apply,)

## down: stop the runtime cleanly -- ALWAYS do this before `sbx rm`
# orca-serve stop now returns non-zero if anything is still running, so a
# failure here means do NOT proceed to sbx rm.
# Orca flushes its project registry and worktree metadata on shutdown. `sbx rm`
# is a kill; whatever has not been flushed is gone, mounted profile or not.
down:
	sbx exec $(SANDBOX) -- orca-serve stop

## sync-scripts: push the repo's orca-* helpers into a running sandbox
# For a sandbox created from an older kit. `sbx kit add` cannot update a kit
# with static files or startup commands, and recreating loses the sandbox --
# this copies the scripts in place instead. Recreate when convenient; this is
# for not having to.
sync-scripts:
	@for b in orca-serve orca-pair orca-projects orca-profile orca-state orca-upgrade; do \
	  sbx cp kit/files/home/.local/bin/$$b $(SANDBOX):/home/agent/.local/bin/$$b || exit 1; \
	  echo "  $$b"; \
	done
	@sbx exec $(SANDBOX) -- bash -lc 'chmod 755 /home/agent/.local/bin/orca-*'
	@echo "synced; 'make doctor' to check, 'sbx exec $(SANDBOX) -- orca-serve restart' to pick up serve changes"

## status: is the Orca runtime up in the sandbox?
status:
	@sbx exec $(SANDBOX) -- orca-serve status || true
	@sbx exec $(SANDBOX) -- orca-pair --status 2>/dev/null \
	  | jq -r '"  advertised: " + .advertisedEndpoint + "  pairing: " + (.pairing.available|tostring) + " (" + .pairing.scope + ")"' \
	  2>/dev/null || echo "  (no readiness block -- the runtime is not serving)"

## doctor: check the sandbox-side setup
doctor:
	sbx exec $(SANDBOX) -- bash -s < scripts/doctor.sh

# --------------------------------------------------------------- verify ---

## verify: run all seven gates in throwaway containers (no sbx needed)
verify:
	@./scripts/gate-01-serve.sh
	@./scripts/gate-02-worktree-pty.sh
	@./scripts/gate-03-multi.sh
	@./scripts/gate-04-state.sh
	@./scripts/gate-05-mounted-profile.sh
	@./scripts/gate-06-startup-chain.sh
	@./scripts/gate-07-restart.sh

## bench: measure N sandboxes vs one sandbox with N worktrees -- make bench N=4
bench:
	@N=$(N) ./scripts/bench-topology.sh

## libs: regenerate the package list for another base -- make libs BASE=debian:12
libs:
	@./scripts/find-missing-libs.sh $(BASE)

.PHONY: help template template-load template-push kit-validate kit-pack kit-push \
        policy run run-notemplate ports preview-ports pair address projects \
        projects-list clone tunnel attach session sessions \
        logs doctor verify bench libs state-save state-restore state-list \
        profile-bind profile-status upgrade-check upgrade upgrade-watch down \
        preview-ports-off up stop pair-mobile pair-desktop sync-scripts status
