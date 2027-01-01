#!/usr/bin/env bash
# Copy upstream's reference image into our mirror, by digest (story T.4,
# SA-10785):
#   scripts/mirror-upstream.sh images/<name>
#   scripts/mirror-upstream.sh <registry/repository@sha256:...>
#   scripts/mirror-upstream.sh <NAME_IMAGE>      a tool pin of tools.env (SA-11043)
# stdout: the mirror's reference, <UPSTREAM_MIRROR>/<registry/repository>@sha256:...
#
# OUTWARD-FACING: it pushes to our registry. Only the manual workflow
# mirror-upstream.yaml runs it, started by a person.
#
# scripts/check-parity.sh compares our image with upstream's published image
# (image.yaml upstream.image). Some registries limit anonymous downloads
# (public.ecr.aws: a data allowance per source IP, which GitHub's shared
# runners use up: "TOOMANYREQUESTS: Data limit exceeded"), so the check reads
# this copy of the same digest instead, and refuses a copy whose digest
# differs. The copy is the only step that downloads from upstream, once per
# upstream version.
#
# With an image directory, upstream.image's tag (the {version} of
# upstream.version) is resolved to its digest here, once. A reference is
# taken only by digest: a tag alone is refused, since a tag can move. crane
# copy keeps the manifest bytes, every platform of an index included, so the
# copy has upstream's digest; that is checked after the copy. No tag is
# written: the copy is read by digest only (as push-image.sh pushes ours).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

[ $# -eq 1 ] || {
  echo "usage: mirror-upstream.sh images/<name> | <registry/repository@sha256:digest> | <NAME_IMAGE of tools.env>" >&2
  exit 2
}

if [ -f "${1%/}/image.yaml" ]; then
  json=$("$ROOT/scripts/yaml-to-json.sh" "${1%/}/image.yaml") || {
    echo "mirror-upstream: could not read ${1%/}/image.yaml" >&2
    exit 1
  }
  template=$(jq -r '.upstream.image // ""' <<<"$json")
  [ -n "$template" ] || {
    echo "mirror-upstream: ${1%/}/image.yaml names no upstream image (upstream.image): nothing to mirror" >&2
    exit 1
  }
  version=$(jq -r '.upstream.version | sub("^[^0-9]*"; "")' <<<"$json")
  tagged=${template//'{version}'/$version}
  digest=$(crane digest "$tagged") || {
    echo "mirror-upstream: could not read the digest of $tagged" >&2
    exit 1
  }
  echo "mirror-upstream: $tagged is $digest" >&2
  SRC=${tagged%:*}@$digest
elif [[ "$1" =~ ^[A-Z0-9_]+_IMAGE$ ]]; then
  # A tool pin of tools.env (SA-11043): its digest, its tag dropped. The
  # OpenShift runner takes its Docker Hub tools from this copy (tool_ref in
  # scripts/lib.sh), since Docker Hub refuses its anonymous pulls with 429.
  pin=$(sed -n "s/^$1=//p" "${MIRROR_TOOLS_ENV:-$ROOT/tools.env}" | head -n1)
  [ -n "$pin" ] || {
    echo "mirror-upstream: $1 is not pinned in tools.env" >&2
    exit 1
  }
  repo=${pin%%@*}
  case "${repo##*/}" in *:*) repo=${repo%:*} ;; esac
  SRC=$repo@${pin##*@}
else
  SRC=$1
fi

[[ "$SRC" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]] || {
  echo "mirror-upstream: '$SRC' is not a registry/repository@sha256:<digest> reference: an image is mirrored by digest only, never by a tag" >&2
  exit 1
}
digest=${SRC##*@}
DST=$(mirror_of "$SRC")
crane copy "$SRC" "$DST" >&2
got=$(crane digest "$DST")
[ "$got" = "$digest" ] || {
  echo "mirror-upstream: the copy $DST has digest $got, not $digest" >&2
  exit 1
}
echo "$DST"
