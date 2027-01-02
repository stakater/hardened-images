#!/usr/bin/env bash
# Test a built image before anything else looks at it:
#   scripts/test-image.sh <image-ref> images/<name>
#
# Checks what Red Hat's container policy and OpenShift need, and that the image
# actually starts: labels match image.yaml, /licenses is populated, the user is
# not root, the architecture is amd64, and the container exits 0 for
# image.yaml's test.command, both as its own user and as an arbitrary UID in
# group 0 (how OpenShift runs it). The container gets no network. Also the
# checks every image must pass (scripts/check-hygiene.sh), parity with
# upstream's published image (scripts/check-parity.sh; reads that image from
# its registry, so this step needs the network), and for a
# Crossplane package (kind xpkg) that /package.yaml is a valid package.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

REF=${1:?usage: test-image.sh <image-ref> images/<name>}
DIR=${2:?usage: test-image.sh <image-ref> images/<name>}
DIR=${DIR%/}

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || {
  echo "test-image: could not read $DIR/image.yaml" >&2
  exit 1
}
INSPECT=$("$ENGINE" image inspect "$REF") || {
  echo "test-image: image $REF not found locally" >&2
  exit 1
}
get() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }
cfg() { printf '%s' "$INSPECT" | jq -r ".[0] | $1 // \"\""; }

failures=0
check() { # <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    echo "ok   - $1"
  else
    failures=$((failures + 1))
    echo "FAIL - $1: expected '$3', got '$2'"
  fi
}
present() { # <description> <value>
  if [ -n "$2" ]; then
    echo "ok   - $1"
  else
    failures=$((failures + 1))
    echo "FAIL - $1: empty"
  fi
}


# Labels (ADR-009): Red Hat's required ones, what built the image, what is
# inside it and what it is based on. Checked against image.yaml, this checkout's
# commit and the base digest pinned in the Containerfile.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
printf '%s' "$INSPECT" | jq '.[0].Config.Labels // {}' >"$tmp/labels.json"
printf '%s' "$JSON" >"$tmp/image.json"
# EXPECT_VCS_REF, when set, replaces this checkout's commit; set empty, the
# revision label is not compared with any commit (still a full commit, equal
# to vcs-ref): retest-image.sh, for a published release, which was built at
# an earlier commit than the pull request re-testing it (SA-10992).
if [ -n "${EXPECT_VCS_REF+x}" ]; then
  vcs=$EXPECT_VCS_REF
  [ -n "$vcs" ] || echo "note - the revision label is not compared with this checkout: the image was built at an earlier commit"
else
  vcs=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || true)
  if [ -n "$vcs" ] && [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then vcs="$vcs-dirty"; fi
fi
base=$(sed -n 's/^ARG BASE_TAG=.*@\(sha256:[a-f0-9]*\)$/\1/p' "$DIR/Containerfile")
if EXPECT_RELEASE="${RELEASE:-}" EXPECT_VCS_REF="$vcs" EXPECT_BASE_DIGEST="$base" \
  "$ROOT/scripts/check-labels.sh" "$tmp/labels.json" "$tmp/image.json"; then
  :
else
  failures=$((failures + 1))
fi
rm -rf "$tmp"

check "architecture" "$(cfg .Architecture)" "amd64"

user=$(cfg .Config.User)
case "$user" in
  "" | 0 | root | 0:* | root:*)
    failures=$((failures + 1))
    echo "FAIL - runs as non-root: USER is '${user:-unset}'"
    ;;
  *) echo "ok   - runs as non-root (USER $user)" ;;
esac

# /licenses must hold at least one file (preflight HasLicense). Read from the
# filesystem export, so it works on images with no shell.
cid=$("$ENGINE" create --platform linux/amd64 "$REF")
licenses=$("$ENGINE" export "$cid" | tar -t 2>/dev/null | grep -E '^licenses/.+[^/]$' || true)
"$ENGINE" rm -f "$cid" >/dev/null
present "/licenses holds files" "$licenses"

# Checks applied to every image (ADR-010 layer 4): a numeric user, an
# entrypoint, a safe PATH, no password hashes, no setuid files beyond the base
# image's, nothing left behind by the build. scripts/check-hygiene.sh has the
# list and where each is copied from.
hy=$(mktemp -d)
printf '%s' "$INSPECT" | jq '.[0].Config' >"$hy/config.json"
cid=$("$ENGINE" create --platform linux/amd64 "$REF")
"$ENGINE" export "$cid" >"$hy/rootfs.tar"
"$ENGINE" rm -f "$cid" >/dev/null
tar -tvf "$hy/rootfs.tar" >"$hy/files.txt" 2>/dev/null || true
tar -xOf "$hy/rootfs.tar" etc/passwd >"$hy/passwd" 2>/dev/null || true
tar -xOf "$hy/rootfs.tar" etc/shadow >"$hy/shadow" 2>/dev/null || rm -f "$hy/shadow"
rm -f "$hy/rootfs.tar"
# The base image's own setuid and setgid files are not ours to remove.
base_registry=$(sed -n 's/^ARG BASE_REGISTRY=//p' "$DIR/Containerfile" | head -n 1)
base_image=$(sed -n 's/^ARG BASE_IMAGE=//p' "$DIR/Containerfile" | head -n 1)
if [ -n "$base" ] && [ -n "$base_registry" ] && [ -n "$base_image" ]; then
  if bid=$("$ENGINE" create --platform linux/amd64 "$base_registry/$base_image@$base" 2>/dev/null); then
    "$ENGINE" export "$bid" | tar -tv 2>/dev/null |
      awk '$1 !~ /^l/ { m = $1; if (substr(m, 4, 1) ~ /[sS]/ || substr(m, 7, 1) ~ /[sS]/) print $NF }' |
      sed 's|^\./||' | sort -u >"$hy/base-setuid.txt"
    "$ENGINE" rm -f "$bid" >/dev/null
  else
    failures=$((failures + 1))
    echo "FAIL - could not read the base image $base_registry/$base_image@$base to compare its setuid files"
  fi
fi
if "$ROOT/scripts/check-hygiene.sh" "$hy"; then
  :
else
  failures=$((failures + 1))
fi
rm -rf "$hy"

# Parity with upstream's published image of the same version (story T.2,
# SA-10157): its entrypoint, command, user, and the paths a chart written for
# it calls. Every difference is fixed or recorded in image.yaml with a reason.
# scripts/check-parity.sh says what is compared.
if "$ROOT/scripts/check-parity.sh" "$REF" "$DIR"; then
  :
else
  failures=$((failures + 1))
fi

# A Crossplane package (kind xpkg, story X.1): Crossplane reads /package.yaml
# from the image, so check it is there and is what the specification asks.
if [ "$(get .kind)" = xpkg ]; then
  pkg=$(mktemp)
  cid=$("$ENGINE" create --platform linux/amd64 "$REF")
  "$ENGINE" export "$cid" | tar -xO package.yaml >"$pkg" 2>/dev/null || true
  "$ENGINE" rm -f "$cid" >/dev/null
  if [ ! -s "$pkg" ]; then
    failures=$((failures + 1))
    echo "FAIL - /package.yaml: missing or empty; Crossplane could not install this image as a package"
  elif "$ROOT/scripts/check-package.sh" "$pkg" "$(get .package.type)"; then
    :
  else
    failures=$((failures + 1))
    echo "FAIL - /package.yaml does not follow Crossplane's package specification"
  fi
  rm -f "$pkg"
fi

# It starts. No network: a start-up check must not depend on the internet.
cmd=()
while IFS= read -r arg; do cmd+=("$arg"); done < <(printf '%s' "$JSON" | jq -r '.test.command[]')
start() { # <description> <extra run args...>
  local desc=$1 out
  shift
  if out=$("$ENGINE" run --rm --network=none --platform linux/amd64 "$@" "$REF" "${cmd[@]}" 2>&1); then
    echo "ok   - $desc"
  else
    failures=$((failures + 1))
    echo "FAIL - $desc: '${cmd[*]}' exited non-zero"
    printf '%s\n' "$out" | tail -n 20 | sed 's/^/       /'
  fi
}
start "starts as its own user (${cmd[*]})"
start "starts as an arbitrary UID in group 0, as on OpenShift" --user 1234567:0

# The binary reports the pinned upstream version (ADR-010 layer 4; copied from
# Hummingbird's "versions" test). A build that compiled no version in, or the
# wrong one, shows here.
# test.version.expect: what the binary reports when the tag has a suffix it
# does not (check-image rule 22: the tag must start with it).
want=$(get .test.version.expect)
[ -n "$want" ] || want=$(get .upstream.version)
want=${want#v}
vargs=()
while IFS= read -r arg; do [ -n "$arg" ] && vargs+=("$arg"); done < <(printf '%s' "$JSON" | jq -r '(.test.version.command // [])[]')
if [ "${#vargs[@]}" -gt 0 ]; then
  ventry=$(get .test.version.entrypoint)
  vrun=("$ENGINE" run --rm --network=none --platform linux/amd64)
  [ -z "$ventry" ] || vrun+=(--entrypoint "$ventry")
  vout=$("${vrun[@]}" "$REF" "${vargs[@]}" 2>&1 || true)
  if printf '%s' "$vout" | grep -qF -- "$want"; then
    echo "ok   - reports the pinned version ($want) for '${vargs[*]}'"
  else
    failures=$((failures + 1))
    echo "FAIL - '${vargs[*]}' does not report the pinned version $want. It says:"
    printf '%s\n' "$vout" | head -n 8 | sed 's/^/       /'
  fi
else
  echo "ok   - reports no version, as image.yaml says: $(get .test.version.none | cut -c1-120)"
fi

# A bad configuration fails loudly (ADR-010 layer 4; copied from Hummingbird's
# "exit-on-invalid-kubeconfig"). An image that starts anyway, or dies without
# saying why, costs someone an evening.
bargs=()
while IFS= read -r arg; do [ -n "$arg" ] && bargs+=("$arg"); done < <(printf '%s' "$JSON" | jq -r '(.test.badConfig.command // [])[]')
if [ "${#bargs[@]}" -gt 0 ]; then
  bentry=$(get .test.badConfig.entrypoint)
  bmessage=$(get .test.badConfig.message)
  brun=("$ENGINE" run --rm --network=none --platform linux/amd64)
  [ -z "$bentry" ] || brun+=(--entrypoint "$bentry")
  if bout=$("${brun[@]}" "$REF" "${bargs[@]}" 2>&1); then
    failures=$((failures + 1))
    echo "FAIL - given a configuration that cannot work ('${bargs[*]}'), it exited 0"
  elif printf '%s' "$bout" | grep -Eq -- "$bmessage"; then
    echo "ok   - given a configuration that cannot work, it exits non-zero and says why ('${bargs[*]}')"
  else
    failures=$((failures + 1))
    echo "FAIL - given a configuration that cannot work ('${bargs[*]}'), it exited non-zero but did not say /$bmessage/. It said:"
    printf '%s\n' "$bout" | tail -n 6 | sed 's/^/       /'
  fi
fi

echo
if [ "$failures" -eq 0 ]; then
  echo "test-image: $REF passed"
else
  echo "test-image: $REF failed $failures check(s)"
  exit 1
fi
