#!/usr/bin/env bash
# OPTIONAL/EXPERIMENTAL -- see orca/orca.yaml.
set -euo pipefail
name="orca-${ORCA_WORKSPACE_ID:?ORCA_WORKSPACE_ID not set -- this only runs as an Orca environment recipe}"
sbx rm -f "$name"
