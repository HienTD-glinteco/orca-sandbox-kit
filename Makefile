# orca-sandbox-kit -- Orca runs on the HOST; each session gets its own `sbx`
# sandbox from a pre-provisioned pool, reached over SSH. See GUIDE.md.
#
# Every target here runs on your HOST (`sbx` is a host CLI) -- there is no
# sandbox to `sbx exec` into anymore, because Orca isn't inside one.
#
SHELL := /bin/bash

# Where per-box clones live: $(POOL_DIR)/<name>
POOL_DIR     ?= $(HOME)/work
# Sandbox names, space-separated.
BOXES        ?= box1 box2 box3
# vCPUs and memory per box -- always set these explicitly (§2). This is the
# exact knob whose default ("--cpus 0" = every host core) caused the original
# incident this repo's architecture exists to avoid.
CPUS         ?= 4
MEMORY       ?= 8g
# e.g. myorg/proto:latest; empty = plain shell sandbox.
BOX_TEMPLATE ?=

.DEFAULT_GOAL := help

## help: list targets
help:
	@echo "orca-sandbox-kit -- host Orca + sbx sandbox pool"
	@echo
	@grep -hE '^## ' $(MAKEFILE_LIST) | sed -E 's/^## ([a-zA-Z-]+): /make \1\t/' | column -t -s $$'\t' | sed 's/^/  /'
	@echo
	@echo '  first run:  make secrets'
	@echo '              make pool-create REPO=~/work/myproject'
	@echo '  after that: pair Orca with each box in Settings -> SSH (GUIDE.md §7)'

# --------------------------------------------------------------- pool ---

## pool-create: provision the box pool -- make pool-create REPO=~/repo BOXES="box1 box2 box3"
# Each box gets its OWN clone under $(POOL_DIR) -- never point two boxes at
# the same host directory, or concurrent `git worktree add` calls corrupt a
# shared .git (GUIDE.md §4). Boxes are left stopped; ssh's lazy-wake hook
# (below) boots them on first connection.
pool-create:
	@test -n "$(REPO)" || { echo 'usage: make pool-create REPO=<path> [BOXES="box1 box2 box3"] [CPUS=4] [MEMORY=8g] [BOX_TEMPLATE=<image>]' >&2; exit 1; }
	@for b in $(BOXES); do \
	  echo "== $$b =="; \
	  [ -d "$(POOL_DIR)/$$b/.git" ] || git clone "$(REPO)" "$(POOL_DIR)/$$b" || exit 1; \
	  sbx create shell "$(POOL_DIR)/$$b" --name "$$b" --cpus $(CPUS) -m $(MEMORY) \
	    $(if $(BOX_TEMPLATE),-t $(BOX_TEMPLATE),) || exit 1; \
	  sbx stop "$$b" || exit 1; \
	done
	$(MAKE) ssh-setup

## pool-list: what's in the pool and its state
pool-list:
	sbx ls

## pool-stop: stop every configured box
pool-stop:
	@for b in $(BOXES); do sbx stop "$$b" || true; done

## pool-rm: DELETE every configured box -- make pool-rm BOXES="box1 box2"
pool-rm:
	@for b in $(BOXES); do sbx rm "$$b" || true; done

# ---------------------------------------------------------------- ssh ---

## ssh-setup: sbx setup ssh + install the lazy-wake hook
# Safe to re-run any time (e.g. after a newer sbx rewrites its own SSH
# config block) -- both steps are idempotent. See GUIDE.md §5.
ssh-setup:
	sbx setup ssh
	./scripts/install-ssh-hooks.sh

# ------------------------------------------------------------ secrets ---

## secrets: push a credential into the global secret store every box inherits
# Without this, every new box hits Claude Code's own OAuth login flow.
secrets:
	sbx secret set ANTHROPIC_API_KEY

# ----------------------------------------------------------- template ---

## template-save: bake a hand-provisioned box into a reusable template
# make template-save SANDBOX=proto IMAGE=myorg/proto:latest -- see
# template/Dockerfile.example and GUIDE.md §4 for the two ways to provision
# the box you're saving from.
template-save:
	@test -n "$(SANDBOX)" && test -n "$(IMAGE)" || { echo 'usage: make template-save SANDBOX=<name> IMAGE=<registry>/<name>:<tag>' >&2; exit 1; }
	sbx template save $(SANDBOX) $(IMAGE)

# ------------------------------------------------------------- doctor ---

## doctor: host-side pool health check (sizing, ssh wiring, per-box reachability)
doctor:
	BOXES="$(BOXES)" CPUS="$(CPUS)" ./scripts/doctor.sh

.PHONY: help pool-create pool-list pool-stop pool-rm ssh-setup \
        secrets template-save doctor
