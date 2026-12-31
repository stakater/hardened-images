#!/usr/bin/env bash
# The five VictoriaMetrics images share one deploy script: see that script.
exec "$(dirname "$0")/../../vmstorage/smoke/deploy.sh"
