#!/usr/bin/env bash
# Rehearse the registry half of a publish, with no credentials:
#   scripts/publish-rehearsal.sh <local-ref> images/<name>
#
# Against a throwaway local registry it runs the real scripts twice: list tags,
# compute the release, push by digest, sign, tag, then copy that digest to a
# second repository, sign and tag it there: copy-image.sh and promote-image.sh,
# which the release job, the tools and the scanner DB use. (Until ADR-002
# rev 27 this was also the copy to Red Hat's registry.) The first release must
# be 1 and the second 2.
#
# No tag before the signature (ADR-002 rule 3, rev 17): the first time, signing
# fails as it did when Sigstore did not answer (publish run 48767719087), and
# the repository must hold no tag; the re-run pushes the same digest, signs it
# and only then tags it. cosign is a stand-in here, so the order and the resume
# are rehearsed, not cosign: real signing needs real credentials and writes to
# public services.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

REF=${1:?usage: publish-rehearsal.sh <local-ref> images/<name>}
DIR=${2:?usage: publish-rehearsal.sh <local-ref> images/<name>}
# The registry and its network are this run's own (SA-10722: several jobs may
# share one engine): a name no other run uses, and a host port the engine
# chooses, unless REHEARSAL_REGISTRY_PORT asks for one.
REG=$(run_name rehearsal)
NET=$REG
NAME=$(basename "${DIR%/}")

VERSION=$("$ROOT/scripts/publish-plan.sh" "$DIR" | sed -n 's/^version=//p')
[ -n "$VERSION" ] || {
  echo "publish-rehearsal: no upstream version for $DIR" >&2
  exit 1
}

WORK=$(mktemp -d)
started=""
cleanup() {
  [ -z "$started" ] || stop_registry "$REG"
  rm -rf "$WORK"
}
trap cleanup EXIT
started=1
PORT=$(start_registry "$REG" "${REHEARSAL_REGISTRY_PORT:-}")
for _ in 1 2 3 4 5 6 7 8 9 10; do
  curl -fsS "http://localhost:$PORT/v2/" >/dev/null 2>&1 && break
  sleep 1
done

# crane runs in a container, so it reaches the registry by its network name;
# the engine pulls from the published port on localhost.
run() { REGISTRY_INSECURE=1 TOOL_NETWORK=$NET REGISTRY_AUTH_FILE=/nonexistent "$@"; }
STAGING="$REG:5000/rehearsal/$NAME"
PROMOTED="$REG:5000/rehearsal-promoted/$NAME"
tags() { run "$ROOT/scripts/list-tags.sh" "${1:-$STAGING}" 2>/dev/null; }

# The stand-in for cosign: fails the way Sigstore did while $WORK/down exists,
# and logs each call otherwise. The evidence files only need to exist.
mkdir -p "$WORK/bin" "$WORK/evidence"
cat >"$WORK/bin/cosign" <<'COSIGN'
#!/usr/bin/env bash
if [ -e "$REHEARSAL_DOWN" ]; then
  echo 'Error: signing: Post "https://rekor.sigstore.dev/api/v1/log/entries": context deadline exceeded' >&2
  exit 1
fi
echo "$*" >>"$REHEARSAL_SIGNED"
COSIGN
chmod +x "$WORK/bin/cosign"
: >"$WORK/evidence/sbom.image.spdx.json"
: >"$WORK/evidence/sbom.deps.spdx.json"
: >"$WORK/evidence/test-result.json"
sign() {
  PATH="$WORK/bin:$PATH" REHEARSAL_DOWN="$WORK/down" REHEARSAL_SIGNED="$WORK/signed" COSIGN_RETRY_SECONDS=0 \
    "$ROOT/scripts/sign-image.sh" "$1" "$WORK/evidence" >/dev/null 2>&1
}
has_tag() { tags "$1" | grep -qxF -- "$2"; }

for expected in 1 2; do
  existing=$(tags)
  release=$(printf '%s\n' "$existing" | "$ROOT/scripts/next-release.sh" "$VERSION")
  [ "$release" = "$expected" ] || {
    echo "FAIL - expected release $expected, got $release. Tags the registry listed: '$(echo "$existing" | tr '\n' ' ')'" >&2
    exit 1
  }
  TAG="$VERSION-$release"
  run "$ROOT/scripts/assert-tag-free.sh" "$STAGING" "$TAG" 2>/dev/null
  digest=$(run "$ROOT/scripts/push-image.sh" "$REF" "$STAGING")
  ! has_tag "$STAGING" "$TAG" || {
    echo "FAIL - pushing by digest created the tag $TAG" >&2
    exit 1
  }
  "$ENGINE" pull -q "localhost:$PORT/rehearsal/$NAME@${digest##*@}" >/dev/null
  echo "ok   - release $release pushed by digest, with no tag, and pulled back by that digest"

  # Sigstore does not answer: signing fails, and nothing tags.
  touch "$WORK/down"
  if sign "$digest"; then
    echo "FAIL - signing passed while the stand-in for Sigstore was down" >&2
    exit 1
  fi
  ! has_tag "$STAGING" "$TAG" || {
    echo "FAIL - a failed signature left the tag $TAG" >&2
    exit 1
  }
  echo "ok   - release $release: a failed signature leaves no tag"

  # The re-run: the same image pushes to the same digest, is signed, then tagged.
  rm -f "$WORK/down" "$WORK/signed"
  again=$(run "$ROOT/scripts/push-image.sh" "$REF" "$STAGING")
  [ "$again" = "$digest" ] || {
    echo "FAIL - the re-run pushed $again, not $digest" >&2
    exit 1
  }
  if ! sign "$digest" || ! grep -q "^sign --yes $digest\$" "$WORK/signed"; then
    echo "FAIL - the re-run did not sign $digest" >&2
    exit 1
  fi
  ! has_tag "$STAGING" "$TAG" || {
    echo "FAIL - the tag $TAG existed before the tag step" >&2
    exit 1
  }
  run "$ROOT/scripts/promote-image.sh" "$digest" "$STAGING" "$TAG" >/dev/null 2>&1
  [ "$(run crane digest "$STAGING:$TAG" 2>/dev/null)" = "${digest##*@}" ] || {
    echo "FAIL - $TAG does not hold the signed digest ${digest##*@}" >&2
    exit 1
  }
  echo "ok   - release $release: the re-run pushes the same digest, signs it, and only then tags it"

  # A copy to a second repository: by digest, signed there, then tagged.
  copied=$(run "$ROOT/scripts/copy-image.sh" "$digest" "$PROMOTED" 2>/dev/null)
  if [ "${copied##*@}" != "${digest##*@}" ] || has_tag "$PROMOTED" "$TAG"; then
    echo "FAIL - the copy to a second repository changed the digest (${copied##*@}) or wrote the tag" >&2
    exit 1
  fi
  sign "$copied"
  promoted=$(run "$ROOT/scripts/promote-image.sh" "$copied" "$PROMOTED" "$TAG" 2>/dev/null)
  [ "${promoted##*@}" = "${digest##*@}" ] || {
    echo "FAIL - promoted digest ${promoted##*@} differs from staged ${digest##*@}" >&2
    exit 1
  }
  echo "ok   - release $release copied to a second repository by digest, signed, then tagged, same digest"
done
# A promotion that already happened is resumed (a re-run after signing failed);
# another digest is never written over the tag.
promote() { run "$ROOT/scripts/promote-image.sh" "$STAGING@$1" "$PROMOTED" "$VERSION-2" 2>&1; }
again=$(promote "${digest##*@}") || again="failed: $again"
printf '%s\n' "$again" | grep -q 'already promoted: resuming' || {
  echo "FAIL - promoting the same digest to its own tag again was not resumed: $again" >&2
  exit 1
}
echo "ok   - promoting the same digest again resumes, and copies nothing"
# Both releases are the same local image, so they share a digest. A different
# one: the same image with one more label, made in the registry.
other=$(run crane mutate --label rehearsal=other -t "$STAGING:other" "$digest" 2>/dev/null)
[[ "$other" =~ @sha256:[a-f0-9]{64}$ ]] && [ "${other##*@}" != "${digest##*@}" ] || {
  echo "FAIL - could not make a second digest to try overwriting with (got '$other')" >&2
  exit 1
}
if refused=$(promote "${other##*@}"); then
  echo "FAIL - another digest was promoted over an existing tag" >&2
  exit 1
fi
printf '%s\n' "$refused" | grep -q 'Refusing to overwrite' || {
  echo "FAIL - promoting another digest over an existing tag failed, but not as a refusal: $refused" >&2
  exit 1
}
echo "ok   - another digest is never promoted over an existing tag"
# The tag just pushed must now be refused.
if run "$ROOT/scripts/assert-tag-free.sh" "$STAGING" "$VERSION-2" 2>/dev/null; then
  echo "FAIL - an existing tag was reported as free" >&2
  exit 1
fi
echo "ok   - an existing tag is refused"
echo "publish-rehearsal: release numbering, push by digest, no tag before the signature, a re-run on the same digest, promotion and its resumption work (cosign stood in for; submission not rehearsed)"
