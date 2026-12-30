#!/usr/bin/env bash
# Deploy the NetBird relay server for the smoke test (scripts/smoke-test.sh).
#
# The relay server carries traffic between NetBird peers that cannot reach
# each other directly, so it is tested in a small NetBird network: our
# published management and signal servers (tools.env) and the relay under test
# as the Deployment netbird-relay (Recreate, so the mutation check replaces it
# in place), made by scripts/netbird-network.sh. The management server hands
# the peers the relay's address, rel://relay:8080, and relay tokens signed with
# the relay's secret (kept in the Secret netbird-relay-auth).
#
# Everything runs under restricted pod security, with no route to the
# internet. Passes when the three servers are ready (the relay's /health).
# Everything is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

: "${TEST_IMAGE:?TEST_IMAGE must be set}"
NETBIRD_TEST_SIGNAL_IMAGE=${NETBIRD_SIGNAL_IMAGE:?NETBIRD_SIGNAL_IMAGE must be set (tools.env)} \
  NETBIRD_TEST_RELAY_IMAGE=$TEST_IMAGE "$(dirname "$0")/../../../scripts/netbird-network.sh" up
echo "ok   - a NetBird network is up in the namespace: our management and signal servers and the relay server under test, under restricted pod security"
