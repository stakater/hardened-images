#!/usr/bin/env bash
# What charts/valkey/chart's own defaults need to exist before it installs
# (scripts/chart-deploy.sh, preInstall).
#
# The chart's defaults enable ACL authentication and read every password from a
# secret, never from a values file (CLAUDE.md: secrets by reference only;
# ADR-012 story C.2). So the secret must exist first. Creating it here is what
# lets the chart test install the chart's REAL defaults: the alternative is a
# values file that turns authentication off, which would test something we do
# not ship.
#
# The password is generated here, never printed, and never leaves the cluster:
# the test reads it inside the pod from the environment the chart gives it.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
RELEASE=${CHART_RELEASE:?CHART_RELEASE must be set}

# One key per username, named as the user is (auth.usersExistingSecret). The
# chart's defaults define only the default user.
secret="$RELEASE-valkey-users"

# Never echoed. Read a FIXED number of bytes and transform them: piping
# /dev/urandom into `head -c` makes head close the pipe, which under
# `set -o pipefail` fails the script with "tr: write error: Broken pipe" (seen in
# CI, 2026-12-21). base64 of 24 bytes is 32 characters; tr drops the three that
# would need quoting in a valkey ACL rule, leaving about 30.
password=$(head -c 24 /dev/urandom | base64 | LC_ALL=C tr -dc 'A-Za-z0-9')
[ ${#password} -ge 20 ] || { echo "pre-install: could not generate a password" >&2; exit 1; }

kubectl -n "$NS" create secret generic "$secret" \
  --from-literal=default="$password" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
unset password

echo "pre-install: created secret $secret in $NS with a key for the default user"
