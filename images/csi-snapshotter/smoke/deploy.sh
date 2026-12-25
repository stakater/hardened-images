#!/usr/bin/env bash
# The two external-snapshotter images share one deploy script: see that script.
exec "$(dirname "$0")/../../csi-snapshot-controller/smoke/deploy.sh"
