#!/usr/bin/env bash
# Check a patched pipeline tool against ADR-003 decision 12:
#   scripts/check-tool.sh tools/<name>
# Its base is pinned by digest, it has patches, and every patch says where
# upstream has it (Forwarded: <URL>) and which issue drops it (Bug-Stakater:).
# Reports every broken rule and exits 1 if any is broken.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: check-tool.sh tools/<name>}
DIR=${DIR%/}
CF="$DIR/Containerfile"
errors=0
err() {
  errors=$((errors + 1))
  echo "$DIR: $*" >&2
}

[ -f "$CF" ] || {
  echo "$DIR: missing $CF" >&2
  exit 1
}
while read -r _ ref _; do
  [[ "$ref" =~ @sha256:[a-f0-9]{64}$ ]] || err "FROM $ref is not pinned by digest (ADR-004)"
done < <(grep -E '^FROM[[:space:]]' "$CF")

shopt -s nullglob
patches=("$DIR"/patches/*.patch)
[ "${#patches[@]}" -gt 0 ] || err "no patches in $DIR/patches: without one, use upstream's image in tools.env"
for p in "${patches[@]}"; do
  grep -Eq '^Forwarded: https://' "$p" || err "$p: needs 'Forwarded: <URL of the upstream pull request>' (DEP-3)"
  grep -Eq '^Bug-Stakater: https://github\.com/stakater/hardened-images/issues/[0-9]+$' "$p" ||
    err "$p: needs 'Bug-Stakater: <URL of the issue that drops it>'"
done

[ "$errors" -eq 0 ] || exit 1
echo "check-tool: $DIR ok" >&2
