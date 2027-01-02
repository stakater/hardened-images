#!/usr/bin/env bash
# Run Red Hat's container checks locally, as a quality check, submitting nothing:
#   scripts/preflight-dry-run.sh <image-ref> <context-dir>
#
# preflight reads images from a registry, so this starts a throwaway local
# registry, pushes the image to it, runs `preflight check container`, and
# removes the registry. No credentials, nothing leaves the machine except
# preflight's own lookups against Red Hat's catalog API. Passing is not
# certification: no image is certified by Red Hat (ADR-002 rev 27).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
# The registry and its network are this run's own (SA-10722: several jobs may
# share one engine): a name no other run uses, and a host port the engine
# chooses, unless PREFLIGHT_REGISTRY_PORT asks for one.
REG=$(run_name preflight)
NET=$REG

REF=${1:?usage: preflight-dry-run.sh <image-ref> <context-dir>}
CTX=${2:?usage: preflight-dry-run.sh <image-ref> <context-dir>}
mkdir -p "$CTX/evidence/preflight"
OUT=$(cd "$CTX/evidence/preflight" && pwd)

started=""
cleanup() { [ -z "$started" ] || stop_registry "$REG"; }
trap cleanup EXIT
started=1
PORT=$(start_registry "$REG" "${PREFLIGHT_REGISTRY_PORT:-}")

name=${REF##*/}
local_ref="localhost:$PORT/$name"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  "$ENGINE" tag "$REF" "$local_ref" && "$ENGINE" push -q "$local_ref" >/dev/null 2>&1 && pushed=1 && break
  sleep 1
done
[ -n "${pushed:-}" ] || {
  echo "preflight-dry-run: could not push $REF to the local registry" >&2
  exit 1
}

set +e
"$ENGINE" run --rm --platform linux/amd64 --network "$NET" -v "$OUT:/artifacts" \
  -e PFLT_ARTIFACTS=/artifacts -e PFLT_LOGFILE=/artifacts/preflight.log \
  "$PREFLIGHT_IMAGE" check container "$REG:5000/$name" --insecure --platform amd64 >"$OUT/results.json"
rc=$?
set -e
"$ENGINE" rmi "$local_ref" >/dev/null 2>&1 || true

if [ "$rc" -ne 0 ] || ! jq -e . "$OUT/results.json" >/dev/null 2>&1; then
  echo "preflight-dry-run: preflight did not run cleanly (exit $rc). See $OUT/preflight.log" >&2
  exit 1
fi

jq -r '
  (.results.passed // [])[] | "ok   - \(.name)"
  ' "$OUT/results.json"
jq -r '
  ((.results.failed // []) + (.results.errors // []))[] | "FAIL - \(.name): \(.description // .help // "")"
  ' "$OUT/results.json"

if [ "$(jq -r '.passed' "$OUT/results.json")" != "true" ]; then
  echo "preflight-dry-run: the image fails Red Hat's container checks. Full report: $OUT/results.json" >&2
  exit 1
fi
echo "preflight-dry-run: all of Red Hat's container checks passed (dry run, nothing submitted; not certification, ADR-002 rev 27)" >&2
