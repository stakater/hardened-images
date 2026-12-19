#!/usr/bin/env bash
# Write an image's RPM lockfile (ADR-003 decision 15, story U.1):
#   scripts/rpm-lock.sh images/<name>
#
# Resolves images/<name>/rpms.in.yaml against the image's runtime base (the
# Containerfile's BASE_REGISTRY/BASE_IMAGE:BASE_TAG) with Konflux's
# rpm-lockfile-prototype, and writes images/<name>/rpms.lock.yaml: a header
# naming that base and the generator, then the generator's output. Only
# packages the base lacks are locked, at versions that install on it.
#
# Uses the network: run it when rpms.in.yaml or the base changes, never in a
# build. The generator has no published image, so it runs from its own
# recipe in UBI 9 (UBI_IMAGE), at the tag and commit pinned in tools.env.
# Leaves the old lock in place if anything fails.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: rpm-lock.sh images/<name>}
DIR=${DIR%/}
CF="$DIR/Containerfile"

die() {
  echo "rpm-lock: $*" >&2
  exit 1
}

[ -f "$DIR/rpms.in.yaml" ] || die "$DIR has no rpms.in.yaml (the packages to lock)"
[ -f "$CF" ] || die "$DIR has no Containerfile"
arg() { sed -n "s/^ARG $1=//p" "$CF" | head -n 1; }
BASE="$(arg BASE_REGISTRY)/$(arg BASE_IMAGE):$(arg BASE_TAG)"
[[ "$BASE" =~ ^[^/[:space:]]+/[^:[:space:]]+:[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] ||
  die "the runtime base must be pinned by digest (ARG BASE_REGISTRY, BASE_IMAGE, BASE_TAG=tag@sha256:...), got '$BASE'"
if ! [[ "${RPM_LOCKFILE_COMMIT:-}" =~ ^[a-f0-9]{40}$ ]] || [ -z "${RPM_LOCKFILE_VERSION:-}" ]; then
  die "tools.env must pin RPM_LOCKFILE_VERSION and RPM_LOCKFILE_COMMIT (40 hex)"
fi

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
chmod 0777 "$OUT" # the generator runs as root in its container; it writes here

# Upstream's own recipe (its Containerfile), on UBI instead of Fedora: its
# Python dependencies are Red Hat's RPMs, except what UBI does not ship or
# ships too old: dockerfile-parse, and setuptools to install the tool (it
# needs 61 or newer; UBI 9 has 53). Those two come from PyPI by version and
# the wheel's sha256, and nothing else does. The tool is installed from its
# source at the pinned commit (it finds its parts through package metadata,
# so it cannot run uninstalled), without build isolation, which would
# download an unpinned setuptools.
# shellcheck disable=SC2016 # expanded inside the container
GENERATE='
set -euo pipefail
dnf install -y -q python3-pip python3-dnf python3-pyyaml python3-requests python3-jsonschema \
  python3-productmd skopeo rpm git-core >/dev/null
printf "%s\n" \
  "dockerfile-parse==2.0.1 --hash=sha256:bdffd126d2eb26acf1066acb54cb2e336682e1d72b974a40894fac76a4df17f6" \
  "setuptools==80.9.0 --hash=sha256:062d34222ad13e0cc312a4c02d73f059e86a4acbfbdea8f8f76b28c99f306922" >/tmp/req.txt
python3 -m pip install -q --no-deps --only-binary=:all: --require-hashes -r /tmp/req.txt
git clone -q https://github.com/konflux-ci/rpm-lockfile-prototype /tmp/tool
tagged=$(git -C /tmp/tool rev-parse "refs/tags/$VERSION^{commit}")
[ "$tagged" = "$COMMIT" ] || { echo "tag $VERSION points to $tagged, not the pinned $COMMIT" >&2; exit 1; }
git -C /tmp/tool checkout -q "$COMMIT"
python3 -m pip install -q --no-deps --no-build-isolation /tmp/tool
rpm-lockfile-prototype --image "$BASE" --outfile /out/rpms.lock.yaml /in/rpms.in.yaml
'
echo "rpm-lock: resolving $DIR/rpms.in.yaml against $BASE (rpm-lockfile-prototype $RPM_LOCKFILE_VERSION)" >&2
"$ENGINE" run --rm --platform linux/amd64 \
  -v "$(cd "$DIR" && pwd)/rpms.in.yaml:/in/rpms.in.yaml:ro" -v "$OUT:/out" \
  -e "BASE=$BASE" -e "VERSION=$RPM_LOCKFILE_VERSION" -e "COMMIT=$RPM_LOCKFILE_COMMIT" \
  "$UBI_IMAGE" bash -c "$GENERATE" >&2 || die "the generator failed; $DIR/rpms.lock.yaml is unchanged"
[ -s "$OUT/rpms.lock.yaml" ] || die "the generator wrote no lockfile; $DIR/rpms.lock.yaml is unchanged"

{
  echo "# Written by scripts/rpm-lock.sh from rpms.in.yaml; do not edit (ADR-003 decision 15)."
  echo "# base: $BASE"
  echo "# generator: rpm-lockfile-prototype $RPM_LOCKFILE_VERSION"
  cat "$OUT/rpms.lock.yaml"
} >"$OUT/lock" && mv "$OUT/lock" "$DIR/rpms.lock.yaml"
echo "rpm-lock: wrote $DIR/rpms.lock.yaml" >&2
