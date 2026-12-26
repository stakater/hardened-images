#!/usr/bin/env bash
# The trivy and grype vulnerability databases as one snapshot of our own (story
# DX.7 step 1, SA-10753; docs/planning/dx7-build-caching.md):
#   scripts/scanner-db.sh build <dir> [<repository>]
#   scripts/scanner-db.sh pull <dir>
#   scripts/scanner-db.sh check <dir>
#
# build  what scanner-db.yaml runs on main, and nothing else: downloads both
#        databases with the pinned trivy and grype (tools.env) into
#        <dir>/snapshot, records each one's own build time in scanner-db.json,
#        and packs them as one OCI image of one layer. With <repository> it
#        pushes that image by digest, with no tag, and prints ref=<repo>@<digest>
#        and tag=<UTC time>: the workflow signs the digest, then tags it
#        (ADR-002 rule 3, rev 17, applied to a tool, as tools.yaml does). A
#        new tag each time; none is ever moved.
# pull   what every scan runs first: resolves the newest snapshot tag in
#        SCANNER_DB_REPOSITORY, fetches its manifest and its layer by digest
#        and checks each one's sha256 itself, unpacks it into <dir>
#        (<dir>/trivy/db, <dir>/grype/6), checks its age, and writes
#        <dir>/scanner-db.txt (key=value: the digest, the tag, both databases'
#        build times), which the scan copies into its evidence.
# check  what scan-image.sh and rescan-image.sh run on <dir>: prints
#        "snapshot" (use it, with downloads off) or "download" (the fallback
#        below), and fails on anything else, a snapshot grown too old included.
#
# A snapshot that cannot be pulled (no registry, no package, no tag) or is
# older than SCANNER_DB_MAX_AGE hours (default 30: refreshed every 6 hours,
# plus a missed refresh or two) FAILS the scan by default: it never falls back
# silently to a fresh download, which would let two jobs of one run scan
# against different databases without saying so. SCANNER_DB_ON_MISSING is the
# one setting for that decision (owner, plan DX.7 open question 1): "fail"
# (the default) or "download", where the scanners download as they did before
# and the evidence says the snapshot was not used, and why. A digest that does
# not match always fails: that is not a missing snapshot.
#
# Not in the snapshot: trivy's Java database. trivy downloads it itself, only
# for an image with Java archives, as it did before (SA-10841).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

SCANNER_DB_REPOSITORY=${SCANNER_DB_REPOSITORY:-ghcr.io/stakater/tools/scanner-db}
SCANNER_DB_MAX_AGE=${SCANNER_DB_MAX_AGE:-30}
SCANNER_DB_ON_MISSING=${SCANNER_DB_ON_MISSING:-fail}
TAG_RE='^[0-9]{8}T[0-9]{6}Z$'

die() {
  echo "scanner-db: $*" >&2
  exit 1
}
usage() { die "usage: scanner-db.sh build <dir> [<repository>] | pull <dir> | check <dir>"; }

case "$SCANNER_DB_ON_MISSING" in fail | download) ;; *) die "SCANNER_DB_ON_MISSING must be fail or download, got '$SCANNER_DB_ON_MISSING'" ;; esac
[[ "$SCANNER_DB_MAX_AGE" =~ ^[0-9]+$ ]] || die "SCANNER_DB_MAX_AGE must be a whole number of hours, got '$SCANNER_DB_MAX_AGE'"

now() { echo "${SCANNER_DB_NOW:-$(date -u +%s)}"; }
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
utc() { # <epoch> <format>: GNU date, then BSD date
  date -u -d "@$1" "+$2" 2>/dev/null || date -u -r "$1" "+$2"
}

# databases_present <dir>: both scanners' files are there and not empty.
databases_present() {
  local g
  [ -s "$1/trivy/db/trivy.db" ] && [ -s "$1/trivy/db/metadata.json" ] || return 1
  for g in "$1"/grype/*/vulnerability.db; do [ -s "$g" ] && return 0; done
  return 1
}

# fresh <dir>: the snapshot's own creation time is at most SCANNER_DB_MAX_AGE
# hours ago. Prints its age in hours.
fresh() {
  local created age
  created=$(jq -r '.createdEpoch // empty' "$1/scanner-db.json" 2>/dev/null) || created=""
  [[ "$created" =~ ^[0-9]+$ ]] || {
    echo "an unknown number of"
    return 1
  }
  age=$((($(now) - created) / 3600))
  echo "$age"
  [ $(($(now) - created)) -le $((SCANNER_DB_MAX_AGE * 3600)) ] || return 1
}
# quiet <cmd...>: run it with the ERR trap off, for a failure the caller
# reports itself (inside $(...) the trap would also print one).
quiet() { (
  trap - ERR
  "$@"
); }

build() {
  local dir=${1:-} repo=${2:-} snap created tag trivy_built grype_built status
  [ -n "$dir" ] || usage
  rm -rf "$dir"
  mkdir -p "$dir/snapshot/trivy" "$dir/snapshot/grype" "$dir/out"
  dir=$(cd "$dir" && pwd)
  snap="$dir/snapshot"
  # As this user, not the images' root: grype makes its schema directory
  # mode 0700, so what root downloaded the runner's user could not read (the
  # first run on main, 2026-12-25). As this user, the images' own /tmp is not
  # writable, so each gets a TMPDIR of its own, outside the snapshot.
  local user tmp
  user="$(id -u):$(id -g)"
  tmp="$dir/tmp"
  mkdir -p "$tmp"
  "$ENGINE" run --rm --user "$user" -v "$tmp:/scratch" -e TMPDIR=/scratch -v "$snap/trivy:/cache" "$TRIVY_IMAGE" \
    image --download-db-only --cache-dir /cache --no-progress >&2 ||
    die "trivy could not download its database"
  "$ENGINE" run --rm --user "$user" -v "$tmp:/scratch" -e TMPDIR=/scratch -v "$snap/grype:/db" -e GRYPE_DB_CACHE_DIR=/db "$GRYPE_IMAGE" db update >&2 ||
    die "grype could not download its database"
  rm -rf "$tmp"
  databases_present "$snap" || die "a scanner wrote no database into $snap: nothing is pushed"
  status=$("$ENGINE" run --rm --user "$user" -v "$snap/grype:/db:ro" -e GRYPE_DB_CACHE_DIR=/db -e GRYPE_DB_AUTO_UPDATE=false "$GRYPE_IMAGE" db status -o json) ||
    die "grype could not read the database it downloaded"
  grype_built=$(jq -r '.built // empty' <<<"$status")
  trivy_built=$(jq -r '.UpdatedAt // empty' "$snap/trivy/db/metadata.json")
  [ -n "$grype_built" ] && [ -n "$trivy_built" ] || die "could not read the databases' build times"
  # A time-stamp of grype's own; it has no meaning in a snapshot.
  rm -f "$snap"/grype/*/last_update_check
  # Readable by whoever unpacks it, whatever user a scanner runs as.
  chmod -R a+rX "$snap"
  created=$(now)
  tag=$(utc "$created" '%Y%m%dT%H%M%SZ')
  jq -n --arg tag "$tag" --arg created "$(utc "$created" '%Y-%m-%dT%H:%M:%SZ')" --argjson epoch "$created" \
    --arg ti "$TRIVY_IMAGE" --arg tb "$trivy_built" --arg gi "$GRYPE_IMAGE" --arg gb "$grype_built" \
    --arg gs "$(jq -r '.schemaVersion // empty' <<<"$status")" \
    '{ tag: $tag, created: $created, createdEpoch: $epoch,
       trivy: { image: $ti, built: $tb }, grype: { image: $gi, built: $gb, schema: $gs } }' >"$snap/scanner-db.json"
  tar -C "$snap" -cf - scanner-db.json trivy grype | gzip -6 >"$dir/out/layer.tar.gz"
  rm -rf "$snap/trivy" "$snap/grype"
  echo "scanner-db: snapshot $tag: trivy database of $trivy_built, grype database of $grype_built" >&2
  if [ -z "$repo" ]; then
    echo "tag=$tag"
    return 0
  fi
  # By digest, with no tag, as push-image.sh does: crane writes the image to
  # an archive, reads its digest, and pushes the manifest by that digest.
  chmod a+rwx "$dir/out"
  chmod a+r "$dir/out/layer.tar.gz"
  CRANE_MOUNT="$dir/out:/work" crane append -f /work/layer.tar.gz -t "$repo:$tag" -o /work/snapshot.tar >&2 ||
    die "crane could not pack the snapshot"
  rm -f "$dir/out/layer.tar.gz"
  local digest
  digest=$(CRANE_MOUNT="$dir/out:/work:ro" crane digest --tarball /work/snapshot.tar)
  [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "could not read the snapshot's digest (got '$digest')"
  CRANE_MOUNT="$dir/out:/work:ro" crane push /work/snapshot.tar "$repo@$digest" >&2 || die "could not push the snapshot to $repo"
  rm -f "$dir/out/snapshot.tar"
  echo "ref=$repo@$digest"
  echo "tag=$tag"
}

# missing <dir> <reason>: no usable snapshot. Fails, or with
# SCANNER_DB_ON_MISSING=download says so in <dir>/scanner-db.txt and exits 0.
missing() {
  if [ "$SCANNER_DB_ON_MISSING" = download ]; then
    rm -rf "$1" && mkdir -p "$1"
    printf 'snapshot=none\nreason=%s\non_missing=download\n' "$2" >"$1/scanner-db.txt"
    echo "scanner-db: WARNING - $2. SCANNER_DB_ON_MISSING=download: the scanners download their own databases, and the evidence says so" >&2
    exit 0
  fi
  rm -rf "$1"
  die "$2. The scan does not fall back to a fresh download (SCANNER_DB_ON_MISSING=fail): start scanner-db.yaml on main (docs/setup.md), then re-run"
}

pull() {
  local dir=${1:-} repo=$SCANNER_DB_REPOSITORY tags tag digest layer got age says
  [ -n "$dir" ] || usage
  rm -rf "$dir"
  mkdir -p "$dir"
  dir=$(cd "$dir" && pwd)
  tags=$(trap - ERR; crane ls "$repo") || missing "$dir" "could not list the snapshots in $repo"
  tag=$(printf '%s\n' "$tags" | grep -E "$TAG_RE" | sort | tail -n1 || true)
  [ -n "$tag" ] || missing "$dir" "$repo holds no snapshot"
  digest=$(trap - ERR; crane digest "$repo:$tag") || missing "$dir" "could not read the digest of $repo:$tag"
  [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "$repo:$tag: not a digest: '$digest'"
  # By digest, each piece checked here against the digest that names it: the
  # manifest against the tag's digest, the layer against the manifest.
  quiet crane manifest "$repo@$digest" >"$dir/.manifest.json" || missing "$dir" "could not fetch $repo@$digest"
  got="sha256:$(sha256_of "$dir/.manifest.json")"
  [ "$got" = "$digest" ] || { rm -rf "$dir"; die "the manifest of $repo:$tag does not match its digest ($got, not $digest): refused"; }
  [ "$(jq '.layers | length' "$dir/.manifest.json")" = 1 ] || { rm -rf "$dir"; die "$repo@$digest does not have exactly one layer: not a snapshot"; }
  layer=$(jq -r '.layers[0].digest' "$dir/.manifest.json")
  [[ "$layer" =~ ^sha256:[a-f0-9]{64}$ ]] || { rm -rf "$dir"; die "$repo@$digest: its layer is not named by a sha256 digest"; }
  quiet crane blob "$repo@$layer" >"$dir/.layer" || missing "$dir" "could not fetch the layer of $repo@$digest"
  got="sha256:$(sha256_of "$dir/.layer")"
  [ "$got" = "$layer" ] || { rm -rf "$dir"; die "the layer of $repo@$digest does not match its digest ($got, not $layer): refused"; }
  tar -xzf "$dir/.layer" -C "$dir" || { rm -rf "$dir"; die "could not unpack $repo@$digest"; }
  rm -f "$dir/.layer" "$dir/.manifest.json"
  says=$(jq -r '.tag // empty' "$dir/scanner-db.json" 2>/dev/null || true)
  [ "$says" = "$tag" ] || { rm -rf "$dir"; die "$repo@$digest says it is snapshot '$says', not $tag: refused"; }
  databases_present "$dir" || { rm -rf "$dir"; die "$repo@$digest does not hold both databases: refused"; }
  age=$(trap - ERR; fresh "$dir") || missing "$dir" "the newest snapshot, $repo:$tag, is $age hours old: older than SCANNER_DB_MAX_AGE ($SCANNER_DB_MAX_AGE hours)"
  jq -r --arg ref "$repo@$digest" '"snapshot=\($ref)", "tag=\(.tag)", "created=\(.created)",
    "trivy_db_built=\(.trivy.built)", "grype_db_built=\(.grype.built)",
    "trivy_image=\(.trivy.image)", "grype_image=\(.grype.image)"' "$dir/scanner-db.json" >"$dir/scanner-db.txt"
  echo "scanner-db: $repo@$digest ($tag, $age hours old): trivy database of $(jq -r .trivy.built "$dir/scanner-db.json"), grype database of $(jq -r .grype.built "$dir/scanner-db.json")" >&2
  echo "$repo@$digest"
}

check() {
  local dir=${1:-} age
  [ -n "$dir" ] || usage
  [ -s "$dir/scanner-db.txt" ] || die "no snapshot in $dir (scanner-db.txt is missing): run scripts/scanner-db.sh pull $dir first"
  if grep -qx 'snapshot=none' "$dir/scanner-db.txt"; then
    [ "$SCANNER_DB_ON_MISSING" = download ] || die "$dir holds no snapshot ($(sed -n 's/^reason=//p' "$dir/scanner-db.txt")), and SCANNER_DB_ON_MISSING=fail"
    echo download
    return 0
  fi
  grep -qE '^snapshot=[^@[:space:]]+@sha256:[a-f0-9]{64}$' "$dir/scanner-db.txt" || die "$dir/scanner-db.txt names no snapshot digest"
  databases_present "$dir" || die "$dir does not hold both databases"
  age=$(trap - ERR; fresh "$dir") || die "the snapshot in $dir is $age hours old: older than SCANNER_DB_MAX_AGE ($SCANNER_DB_MAX_AGE hours)"
  echo snapshot
}

cmd=${1:-}
shift || true
case "$cmd" in
  build) build "$@" ;;
  pull) pull "$@" ;;
  check) check "$@" ;;
  *) usage ;;
esac
