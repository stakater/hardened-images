#!/usr/bin/env bash
# Build a patched pipeline tool (ADR-003 decision 12):
#   scripts/build-tool.sh tools/<name> <local-ref>
# The Containerfile applies the patches and runs the tool's self-test offline,
# so a build that succeeds has the fix. stdout: the upstream version, read from
# the FROM line (the tag before the digest); everything else goes to stderr.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: build-tool.sh tools/<name> <local-ref>}
REF=${2:?usage: build-tool.sh tools/<name> <local-ref>}
DIR=${DIR%/}

"$(dirname "$0")/check-tool.sh" "$DIR"
# The upstream version: ARG TOOL_VERSION for a tool built from source
# here, else the tag of the upstream image it starts from (Hermeto).
version=$(sed -n 's/^ARG TOOL_VERSION=//p' "$DIR/Containerfile" | head -n1)
[ -n "$version" ] ||
  version=$(sed -nE 's#^FROM [^[:space:]]+:([^:@[:space:]]+)@sha256:[a-f0-9]{64}.*#\1#p' "$DIR/Containerfile" | head -n1)
[ -n "$version" ] || {
  echo "build-tool: could not read the upstream version from $DIR/Containerfile" >&2
  exit 1
}
# linux/amd64 only (ADR-002 rule 8).
"$ENGINE" build --platform linux/amd64 -f "$DIR/Containerfile" -t "$REF" "$DIR" >&2
echo "$version"
