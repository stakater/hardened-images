#!/usr/bin/env bash
# The two external-snapshotter images share one functional test: see that test.
exec "$(dirname "$0")/../../csi-snapshot-controller/functional/test.sh"
