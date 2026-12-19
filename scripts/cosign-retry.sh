#!/usr/bin/env bash
# Run cosign, and try again when Sigstore or the registry did not answer:
#   scripts/cosign-retry.sh sign --yes <ref>
#   scripts/cosign-retry.sh attest --yes --type ... --predicate ... <ref>
#
# Signing calls outside services (Fulcio for the certificate, Rekor for the
# transparency log, the registry for the upload). One of them not answering is
# not a reason to lose a release (publish run 48767719087, 2026-12-11), so a
# network error or a 5xx/429 answer is retried with a growing pause, the way
# scan-image.sh retries a scanner that could not run. Anything else (a refused
# push, no identity token, a missing file, an error this script does not know)
# fails at once: only what is known to pass by itself is retried.
#
# Trying again is safe: cosign adds signatures and attestations, it never
# replaces one, and verification needs one that is valid. A second signature
# of the same digest by the same workflow changes nothing a consumer checks.
set -uo pipefail
# errexit off: it reads each attempt's exit status itself, to retry or stop (check-scripts.sh, story Q.1)

ATTEMPTS=4
# cosign reports every failure with exit 1, so the text decides. The first
# alternative is how Go reports a request that got no answer.
TRANSIENT='(Post|Get|Put|Head|Patch) "https?://[^"]*": |(^|[^0-9a-f])(429|50[0234])([^0-9a-f]|$)|Bad Gateway|Service Unavailable|Gateway Time-?out|Internal Server Error|Too Many Requests|context deadline exceeded|i/o timeout|TLS handshake timeout|connection (reset|refused)|unexpected EOF|no such host|temporary failure'

command -v cosign >/dev/null || {
  echo "cosign-retry: cosign is not on the PATH" >&2
  exit 1
}
err=$(mktemp)
trap 'rm -f "$err"' EXIT
attempt=1
while :; do
  cosign "$@" 2>"$err"
  rc=$?
  cat "$err" >&2
  [ "$rc" -ne 0 ] || exit 0
  grep -Eqi -- "$TRANSIENT" "$err" || {
    echo "cosign-retry: cosign $1 failed (exit $rc), and not for a reason that passes by itself: not retried" >&2
    exit "$rc"
  }
  [ "$attempt" -lt "$ATTEMPTS" ] || {
    echo "cosign-retry: cosign $1 failed after $ATTEMPTS attempts (exit $rc): Sigstore or the registry did not answer. Nothing is wrong with the image: re-run the job." >&2
    exit "$rc"
  }
  pause=$((attempt * ${COSIGN_RETRY_SECONDS:-30}))
  echo "cosign-retry: cosign $1 attempt $attempt of $ATTEMPTS got no answer (exit $rc); retrying in ${pause}s" >&2
  sleep "$pause"
  attempt=$((attempt + 1))
done
