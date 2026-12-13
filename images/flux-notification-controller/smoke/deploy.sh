#!/usr/bin/env bash
# Flux's four images share one deploy script: see that script.
exec "$(dirname "$0")/../../flux-source-controller/smoke/deploy.sh"
