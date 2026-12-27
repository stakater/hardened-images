#!/usr/bin/env bash
# The five Kyverno images share one cleanup script: see that script.
exec "$(dirname "$0")/../../kyverno/smoke/cleanup.sh"
