#!/usr/bin/env bash
# Flux's four images share one cleanup script: see that script.
exec "$(dirname "$0")/../../flux-source-controller/smoke/cleanup.sh"
