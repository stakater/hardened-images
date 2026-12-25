#!/usr/bin/env bash
# The two external-snapshotter images share one cleanup script: see that script.
exec "$(dirname "$0")/../../csi-snapshot-controller/smoke/cleanup.sh"
