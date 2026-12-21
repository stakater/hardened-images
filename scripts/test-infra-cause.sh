#!/usr/bin/env bash
# Was a test kept from running by an outside outage? (SA-10522)
#   scripts/test-infra-cause.sh <test log>
#
# Prints one line, "<image>: <error>", when the log shows an image pull that
# failed for a reason outside the image and outside us: a registry's or a
# signature server's 5xx, rate limiting, a timeout, a dropped connection.
# Prints nothing otherwise, and for a pull that failed because the image is
# not there or not ours to read (manifest unknown, not found, unauthorized,
# denied): those are real failures.
#
# Seen 2026-12-20: Red Hat's signature server answered 500, OpenShift (which
# checks Red Hat's signatures on every pull) could not pull the test's own UBI
# init image, and the daily re-test reported ~30 published images as failing.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

LOG=${1:?usage: test-infra-cause.sh <test log>}
[ -f "$LOG" ] || {
  echo "test-infra-cause: no log at $LOG" >&2
  exit 1
}

PULL='(Failed to pull image|failed to pull image|Error response from daemon|error pulling|ErrImagePull)'
OUTSIDE='(HTTP status: 5[0-9][0-9]|status code:? 5[0-9][0-9]|5[0-9][0-9] (Internal Server Error|Bad Gateway|Service Unavailable|Gateway Time-?out)|toomanyrequests|rate limit|i/o timeout|TLS handshake timeout|connection reset by peer|connection refused|context deadline exceeded|no such host)'
REAL='(manifest unknown|not found|unauthorized|denied|authentication required)'

line=$(grep -E "$PULL" "$LOG" | grep -E "$OUTSIDE" | grep -vE "$REAL" | head -1 || true)
[ -n "$line" ] || exit 0
image=$(grep -oE 'image "[^"]+"' <<<"$line" | head -1 | sed 's/^image "//; s/"$//' || true)
error=$(grep -oE "${OUTSIDE}[^\"]{0,60}" <<<"$line" | head -1 || true)
echo "${image:-an image}: ${error:-an outside error}"
