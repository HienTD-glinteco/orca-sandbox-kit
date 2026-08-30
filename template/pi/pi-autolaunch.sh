# pi sandbox template: auto-launch pi in the sandbox's own entrypoint shell.
#
# Sourced from ~/.bashrc, so it also runs each time the file below is
# re-copied into an already-running sandbox to pick up a fix without
# recreating the sandbox from a new template image -- see "Update an
# already-running sandbox" in README.md:
#   sbx cp template/pi/pi-autolaunch.sh <box>:/home/agent/.pi-autolaunch.sh
#
# Guarded so it:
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
if [[ $- == *i* ]] && [[ "$PPID" == "1" ]] && [[ -z "${PI_SANDBOX_SKIP_AUTOLAUNCH:-}" ]] && [[ -z "${PI_AUTOLAUNCHED:-}" ]]; then
  export PI_AUTOLAUNCHED=1
  pi
fi
