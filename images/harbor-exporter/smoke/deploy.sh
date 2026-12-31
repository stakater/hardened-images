#!/usr/bin/env bash
# Harbor's five images share one deploy script: see that script.
exec "$(dirname "$0")/../../harbor-core/smoke/deploy.sh"
