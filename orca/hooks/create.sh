#!/usr/bin/env bash
# OPTIONAL/EXPERIMENTAL -- see orca/orca.yaml. Creates one sandbox for one
# Orca-managed workspace, sized the same way `make pool-create` sizes the
# pre-provisioned pool -- keep CPUS/MEMORY/BOX_TEMPLATE in sync with the
# Makefile if you use both.
set -euo pipefail

CPUS="${CPUS:-4}"
MEMORY="${MEMORY:-8g}"
BOX_TEMPLATE="${BOX_TEMPLATE:-}"

name="orca-${ORCA_WORKSPACE_ID:?ORCA_WORKSPACE_ID not set -- this only runs as an Orca environment recipe}"

sbx create shell "$PWD" --name "$name" --cpus "$CPUS" -m "$MEMORY" \
  ${BOX_TEMPLATE:+-t "$BOX_TEMPLATE"} -q

echo "host=${name}.sbx user=agent"
