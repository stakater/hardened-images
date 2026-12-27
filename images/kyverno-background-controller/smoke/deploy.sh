#!/usr/bin/env bash
# The five Kyverno images share one deploy script: see that script.
exec "$(dirname "$0")/../../kyverno/smoke/deploy.sh"
