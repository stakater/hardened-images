#!/usr/bin/env bash
# Functional test for the Barman Cloud plugin's sidecar (ADR-010, story Y.1):
# the plugin's own test (images/plugin-barman-cloud/functional/test.bats),
# with this image as the sidecar the plugin puts into PostgreSQL pods. It
# archives a database's WAL and takes a base backup to the S3 store through
# the sidecar's Barman Cloud, then restores it into a new cluster. With the
# do-nothing stand-in as TEST_IMAGE it must fail (scripts/smoke-test.sh).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
BARMAN_CLOUD_SIDECAR_IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set} \
  exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/../../plugin-barman-cloud/functional/test.bats"
