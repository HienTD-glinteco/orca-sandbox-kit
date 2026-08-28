#!/usr/bin/env bash
# OPTIONAL/EXPERIMENTAL -- see orca/orca.yaml.
# `sbx` has no `start`; `sbx exec <name> true` is the documented way to boot a
# stopped VM (same trick bin/sbx-up uses for the pool flow).
set -euo pipefail
name="orca-${ORCA_WORKSPACE_ID:?ORCA_WORKSPACE_ID not set -- this only runs as an Orca environment recipe}"
sbx exec "$name" true
