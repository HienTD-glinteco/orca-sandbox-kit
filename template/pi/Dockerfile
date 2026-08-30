# A standalone Docker Sandboxes template with `pi` as the default agent.
#
# Docker publishes no official `docker/sandbox-templates:pi` variant, so this
# extends `shell` (no agent pre-installed) and makes `pi` the default by
# auto-launching it from an interactive shell. This is independent of the
# Orca runtime baked into ../orca/Dockerfile -- the two are not coupled.
#
# The base variant matters: `sbx run <agent>` must match the variant you
# extend. This extends `shell`, so run it with `shell`:
#   sbx run --template <you>/pi-sandbox-template:v1 shell
#
# Build from this directory:
#   docker build -t <you>/pi-sandbox-template:v1 -f template/pi/Dockerfile template/pi/
ARG BASE_TEMPLATE=docker/sandbox-templates:shell
FROM ${BASE_TEMPLATE}

# pi requires Node >=22.19.0. The `shell` variant already ships a
# new-enough Node (and gh) as of this writing; fail loudly instead of
# silently installing an older one if that ever changes upstream, since
# adding a NodeSource repo here would need network access this template
# doesn't otherwise require.
USER root
RUN set -eux; \
    command -v gh >/dev/null || { echo "gh missing from base image" >&2; exit 1; }; \
    node -e 'const [maj, min] = process.versions.node.split(".").map(Number); \
      if (maj < 22 || (maj === 22 && min < 19)) { \
        console.error(`node ${process.version} < 22.19.0 required by pi`); process.exit(1); \
      }'

# npm global installs must run as `agent`, not `root` -- otherwise the
# global prefix lands under /root/ and is invisible in the sandbox.
USER agent
RUN npm install -g --ignore-scripts @earendil-works/pi-coding-agent && \
    npm cache clean --force

# Fail the build if `pi` did not land on PATH -- a silently missing agent
# only shows up later as "the shell did not start pi".
RUN command -v pi >/dev/null || { echo "pi binary missing from PATH" >&2; exit 1; }

# Auto-launch pi in interactive shells, so attaching to the sandbox drops
# straight into it -- guarded so it:
#   * only fires for interactive shells, never for pi's own `bash -c` tool
#     calls (which are non-interactive and never source ~/.bashrc)
#   * only fires in the sandbox's OWN entrypoint shell (PPID 1, i.e. a
#     direct child of tini), never in a shell opened separately into the
#     running sandbox -- `sbx exec -it <box> -- bash`, a paired client's
#     "open terminal" action, etc. all get a shell whose parent is outside
#     this process tree, so they land in plain bash instead of relaunching
#     pi. Without this check, EVERY interactive shell in the sandbox
#     re-triggers pi, including ones meant to be a plain terminal.
#   * only fires once per shell tree (PI_AUTOLAUNCHED), so quitting pi
#     returns to a plain bash prompt instead of relaunching
#   * can still be skipped with PI_SANDBOX_SKIP_AUTOLAUNCH=1 on the
#     entrypoint shell itself, if you want that to stay plain too
RUN cat >> /home/agent/.bashrc <<'EOF'

# --- pi sandbox template: auto-launch pi ---
if [[ $- == *i* ]] && [[ "$PPID" == "1" ]] && [[ -z "${PI_SANDBOX_SKIP_AUTOLAUNCH:-}" ]] && [[ -z "${PI_AUTOLAUNCHED:-}" ]]; then
  export PI_AUTOLAUNCHED=1
  pi
fi
EOF
