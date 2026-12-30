#!/usr/bin/env bash
# Deploy the NetBird signal server for the smoke test (scripts/smoke-test.sh).
#
# The signal server introduces NetBird peers to each other, so it is tested in
# a small NetBird network: our published management server (tools.env) and
# the signal server under test as the Deployment netbird-signal (Recreate, so
# the mutation check replaces it in place), made by scripts/netbird-network.sh.
# No relay and no STUN server: the peers are pods of one cluster and reach
# each other directly once the signal server has introduced them.
#
# Everything runs under restricted pod security, with no route to the
# internet. Passes when the management server is Ready and the signal server
# serves its metrics. Everything is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

: "${TEST_IMAGE:?TEST_IMAGE must be set}"
NETBIRD_TEST_SIGNAL_IMAGE=$TEST_IMAGE "$(dirname "$0")/../../../scripts/netbird-network.sh" up
echo "ok   - a NetBird network is up in the namespace: our management server and the signal server under test, under restricted pod security"
