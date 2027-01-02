#!/usr/bin/env bash
# Check one image directory against the rules no standard linter knows:
#   scripts/check-image.sh images/<name>
# Reports every broken rule as "rule N: ..." and exits 1 if any is broken.
# The rules and their reasons are in docs/planning/dx2-make-verify.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: check-image.sh images/<name>}
DIR=${DIR%/}
YAML="$DIR/image.yaml"
CF="$DIR/Containerfile"

for f in "$YAML" "$CF"; do
  [ -f "$f" ] || {
    echo "$DIR: missing $f" >&2
    exit 1
  }
done

# A check that cannot run must fail, never pass by default.
JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$YAML") || {
  echo "$DIR: could not read $YAML as YAML (is $ENGINE running?)" >&2
  exit 1
}

errors=0
err() {
  errors=$((errors + 1))
  echo "$DIR: rule $1: $2" >&2
}
get() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }

# rule 1: kind (ADR-005)
kind=$(get .kind)
case "$kind" in
  container | xpkg) ;;
  *) err 1 "kind must be 'container' or 'xpkg', got '$kind'" ;;
esac

# rule 2: name equals the directory name
name=$(get .name)
[[ "$name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || err 2 "name '$name' must be a lowercase slug: letters, digits and hyphens"
[ "$name" = "$(basename "$DIR")" ] || err 2 "name '$name' must equal the directory name '$(basename "$DIR")'"

# rule 39: notes, if present, is free text (SA-10730, DX.6). It is not a label
# and is never built into the image, so a change to it alone neither rebuilds
# (pr-images.sh) nor releases (changed-images.sh) the image.
if [ "$(get 'has("notes")')" = "true" ] && [ "$(get '.notes | type')" != "string" ]; then
  err 39 "notes must be text (a string), got $(get '.notes | type')"
fi

# rule 3: pinned upstream (ADR-003 §1)
repo=$(get .upstream.repo)
version=$(get .upstream.version)
commit=$(get .upstream.commit)
[[ "$repo" =~ ^https://[^[:space:]]+$ ]] || err 3 "upstream.repo must be an https:// URL, got '$repo'"
[ -n "$version" ] || err 3 "upstream.version must be set"
[[ "$commit" =~ ^[a-f0-9]{40}$ ]] || err 3 "upstream.commit must be 40 hex characters, got '$commit'"

# rule 4: licence recorded (ADR-002 rule 1b)
license=$(get .upstream.license)
if [ -z "$license" ] || [ "$license" = "TODO" ]; then
  err 4 "upstream.license must be set (ADR-002 rule 1), got '$license'"
fi

# rule 5: the shape Renovate's regex manager matches (renovate.json):
#   # renovate: datasource=... depName=...
#   version: ...
#   commit: ...
if ! awk '
  /^[[:space:]]*# renovate: datasource=[^[:space:]]+ depName=[^[:space:]]+[[:space:]]*$/ { c = NR; next }
  c && NR == c + 1 && /^[[:space:]]*version: [^[:space:]]+/ { v = NR; next }
  v && NR == v + 1 && /^[[:space:]]*commit: [a-f0-9]+/ { found = 1 }
  END { exit found ? 0 : 1 }
' "$YAML"; then
  err 5 "'# renovate: datasource=… depName=…' must sit directly above 'version:', with 'commit:' on the next line"
fi

# rule 6: typed fetchers only (ADR-003 §4)
prefetch=$(get .build.prefetch)
if [ -z "$prefetch" ]; then
  err 6 "build.prefetch must be set"
elif ! printf '%s' "$prefetch" | jq -e 'type == "object" or type == "array"' >/dev/null 2>&1; then
  err 6 "build.prefetch must be a JSON object or array, got '$prefetch'"
elif printf '%s' "$prefetch" | jq -e '[.. | objects | select(.type == "generic")] | length > 0' >/dev/null &&
  ! printf '%s' "$JSON" | jq -e '(.build.downloads // []) | length > 0' >/dev/null; then
  err 6 "build.prefetch uses the 'generic' fetcher; typed fetchers only (ADR-003 §4), unless each download is a recorded exception in build.downloads (rule 33)"
elif printf '%s' "$prefetch" | jq -e '. == []' >/dev/null &&
  ! printf '%s' "$JSON" | jq -e '(.build.extraSources // []) | length > 0' >/dev/null &&
  [ ! -f "$DIR/rpms.lock.yaml" ] && [ ! -e "$DIR/pip" ] && [ -z "$(get .upstream.sourceDist.file)" ]; then
  # Story L.2: '[]' is for an image whose every input is a pinned source:
  # extra sources, or UBI packages from its lock, which prefetch.sh hands
  # Hermeto's rpm fetcher (ADR-003 decision 15; Redis's deps/, SA-10700), or
  # a Python lock in pip/, which prefetch.sh hands its pip fetcher (decision 19),
  # or an upstream's signed source archive (decision 20).
  err 6 "build.prefetch '[]' (nothing to prefetch) needs build.extraSources, an rpms.lock.yaml, a pip/ lock or upstream.sourceDist: with none, the build has no dependencies at all"
fi

# rule 7 is retired: it checked the field that named per-image secrets. No
# secret is named per image any more (ADR-002 rev 7).

# rule 8: no drift between image.yaml and the Containerfile ARG defaults.
# Renovate bumps image.yaml only; a stale ARG means wrong labels or toolchain.
drift() { # <ARG name> <expected value> <image.yaml field>
  local values
  values=$(sed -n "s/^ARG $1=//p" "$CF" | sort -u)
  if [ -z "$values" ]; then
    err 8 "Containerfile has no 'ARG $1=' default; expected '$2' ($3)"
  elif [ "$values" != "$2" ]; then
    err 8 "Containerfile ARG $1 is '$(echo "$values" | tr '\n' ' ' | sed 's/ $//')' but $3 is '$2'"
  fi
}
drift UPSTREAM_VERSION "$version" upstream.version
drift UPSTREAM_COMMIT "$commit" upstream.commit

# rule 9: parameterised base (ADR-004)
for arg in BASE_REGISTRY BASE_IMAGE BASE_TAG; do
  grep -q "^ARG $arg=" "$CF" || err 9 "Containerfile must declare 'ARG $arg=' (ADR-004)"
done

# rule 26: where a runtime base may come from (ADR-004 rev 4): Red Hat's
# registry, no login; a UBI image, or Red Hat's hardened image of the very
# product this image is (hi/<name>: that product plus our additions built
# from source). Rule 10 makes it a digest. A mirror is a build-time override,
# never the default.
base_registry=$(sed -n 's/^ARG BASE_REGISTRY=//p' "$CF" | head -n 1)
base_image=$(sed -n 's/^ARG BASE_IMAGE=//p' "$CF" | head -n 1)
if [ -n "$base_registry" ] && [ "$base_registry" != registry.access.redhat.com ]; then
  err 26 "ARG BASE_REGISTRY must be registry.access.redhat.com (Red Hat's registry, no login), got '$base_registry' (ADR-004)"
fi
if [ -n "$base_image" ] && ! [[ "$base_image" =~ ^ubi[0-9]+/[a-z0-9][a-z0-9.-]*$ ]] && [ "$base_image" != "hi/$name" ]; then
  if [[ "$base_image" == hi/* ]]; then
    err 26 "ARG BASE_IMAGE '$base_image': a Red Hat hardened image is a base only for the image that is that product, hi/$name (ADR-004 rev 4)"
  else
    err 26 "ARG BASE_IMAGE must be a UBI image (ubi<N>/<name>) or hi/$name, got '$base_image' (ADR-004)"
  fi
fi

# rule 10: every external image is pinned by digest (ADR-004). An unpinned
# base or toolchain is an unpinned build input.
while IFS= read -r line; do
  [[ "$line" =~ ^ARG[[:space:]]+([A-Z0-9_]*_TAG)=(.*)$ ]] || continue
  arg=${BASH_REMATCH[1]}
  value=${BASH_REMATCH[2]}
  [[ "$value" =~ ^[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] ||
    err 10 "ARG $arg must be tag@sha256:<digest>, got '$value' (ADR-004)"
done <"$CF"
stages=" scratch "
while read -r _ ref as alias _; do
  case "$ref" in --platform=*) err 10 "FROM $ref: put the platform on the build command, not in the Containerfile" ;; esac
  if [[ "$stages" != *" $ref "* ]] && [[ "$ref" != *'_TAG}'* ]] && [[ "$ref" != *@sha256:* ]]; then
    err 10 "FROM $ref is not pinned: use an ARG ending in _TAG that holds tag@sha256:<digest>, or a literal digest (ADR-004)"
  fi
  [ "$(printf '%s' "${as:-}" | tr '[:lower:]' '[:upper:]')" = "AS" ] && stages="$stages$alias "
done < <(grep -E '^FROM[[:space:]]' "$CF")

# rule 11: a start-up test command, so a published image is known to run
if ! printf '%s' "$JSON" | jq -e '(.test.command // []) | type == "array" and length > 0 and all(.[]; type == "string" and . != "" and . != "TODO")' >/dev/null; then
  err 11 "test.command must be a non-empty list of arguments that make the image exit 0 (e.g. [\"--help\"])"
fi

# rule 12: every patch is a recorded deviation, and every recorded deviation
# has its patch (ADR-002 rule 2). A deviation exists only to fix a
# vulnerability, so it must name what it fixes.
listed=$(printf '%s' "$JSON" | jq -r '(.deviations // [])[] | .patch // ""')
shopt -s nullglob
for patch in "$DIR"/patches/*.patch; do
  rel="patches/$(basename "$patch")"
  printf '%s\n' "$listed" | grep -qxF "$rel" || err 12 "$rel is not listed under deviations in image.yaml (ADR-002 rule 2)"
done
shopt -u nullglob
while IFS= read -r rel; do
  [ -z "$rel" ] && continue
  [ -f "$DIR/$rel" ] || err 12 "deviation lists $rel, but that file does not exist"
done <<<"$listed"
# Three exceptions. A deviation of kind "lockfile" adds a lockfile upstream does
# not commit (ADR-003 decision 10); one of kind "alignment" aligns Maven
# dependencies to Red Hat's builds, and names the Red Hat POM it copies,
# alignedTo <groupId>:<artifactId>:<redhat version> (decision 18); one of kind
# "script" changes an upstream file that is not compiled, by the owner's
# decision (story B.1, rule 41). None fixes anything, but each needs a reason.
bad=$(printf '%s' "$JSON" | jq -r '(.deviations // [])[] | select(((.reason // "") == "") or ((.kind // "") != "lockfile" and (.kind // "") != "alignment" and (.kind // "") != "script" and (((.fixes // []) | length) == 0))) | .patch // "(no patch)"')
[ -z "$bad" ] || err 12 "deviation $(echo "$bad" | tr '\n' ' ')needs a reason and a non-empty fixes list of vulnerability IDs (only a kind: lockfile, alignment or script deviation may leave fixes out)"
# A kind: lockfile deviation names the lock it adds as a patch, or, for a
# Python lock written by scripts/pip-lock.sh (decision 19), as files: under
# pip/ (rule 40 says which). A kind: script deviation names, as files:, the
# upstream files its patch changes (rule 41 checks them). No other deviation
# has files.
bad=$(printf '%s' "$JSON" | jq -r '(.deviations // [])[] | select(has("files") and .kind != "script") | select(.kind != "lockfile" or (.files | type) != "array" or (.files | length) == 0 or any(.files[]; type != "string" or (test("^pip/[A-Za-z0-9._-]+$") | not))) | .patch // ((.files // []) | tostring)')
[ -z "$bad" ] || err 12 "deviation $(echo "$bad" | tr '\n' ' ')has files: only a kind: lockfile deviation (files under pip/, ADR-003 decision 19) or a kind: script deviation (rule 41) may"
while IFS= read -r rel; do
  [ -z "$rel" ] && continue
  [ -f "$DIR/$rel" ] || err 12 "deviation lists $rel, but that file does not exist"
done < <(printf '%s' "$JSON" | jq -r '(.deviations // [])[] | select(.kind == "lockfile") | (.files // [])[] | strings')
bad=$(printf '%s' "$JSON" | jq -r '(.deviations // [])[] | select(.kind == "alignment" and ((.alignedTo // "") | test("^[^:]+:[^:]+:[^:]*redhat-[^:]*$") | not)) | .patch // "(no patch)"')
[ -z "$bad" ] || err 12 "alignment deviation $(echo "$bad" | tr '\n' ' ')needs alignedTo: <groupId>:<artifactId>:<redhat version>, the Red Hat POM it copies (ADR-003 decision 18)"

# rule 13: no redhat: block (ADR-002 rev 27, story DS.5). No image goes to
# Red Hat any more: no component ID, no placeholder, no redhat.none. A block
# left in would read as a promise that the image is certified.
if printf '%s' "$JSON" | jq -e 'has("redhat")' >/dev/null; then
  err 13 "image.yaml has a redhat: block; no image is distributed or certified through Red Hat (ADR-002 rev 27): remove it"
fi

# rule 14: a smoke test, so the image is run as a pod and asked to serve
# (scripts/smoke-test.sh). Starting with --help proves very little.
# An image with smoke/deploy.sh deploys itself and needs no port or path.
# A Crossplane package (kind xpkg) is installed into a real Crossplane by
# scripts/xpkg-smoke.sh and needs neither.
if [ -e "$DIR/smoke/deploy.sh" ]; then
  [ -x "$DIR/smoke/deploy.sh" ] || err 14 "smoke/deploy.sh is not executable"
elif [ "$kind" = xpkg ]; then
  :
else
  smoke_port=$(get .smoke.port)
  smoke_path=$(get .smoke.path)
  if ! [[ "$smoke_port" =~ ^[0-9]+$ ]] || [ "$smoke_port" -lt 1 ] || [ "$smoke_port" -gt 65535 ]; then
    err 14 "smoke.port must be the port the image serves HTTP on (1-65535), got '$smoke_port'"
  fi
  if ! printf '%s' "$JSON" | jq -e '(.smoke.files // {}) | type == "object" and all(to_entries[]; (.key | startswith("/")) and (.value | type == "string"))' >/dev/null; then
    err 14 "smoke.files must map absolute paths to file contents"
  fi
  [[ "$smoke_path" == /* ]] || err 14 "smoke.path must be an HTTP path that answers 2xx when the image is healthy (starting with /), got '$smoke_path'"
fi

# smoke.writable, for any image without its own deploy script: paths its pod
# gets as empty writable volumes, because the root filesystem is read-only.
if ! printf '%s' "$JSON" | jq -e '(.smoke.writable // []) | type == "array" and all(.[]; type == "string" and startswith("/"))' >/dev/null; then
  err 14 "smoke.writable must be a list of absolute paths"
fi

# rule 15: the label policy (ADR-009). The Containerfile must set every label
# the policy lists, or the image inherits the base's; and image.yaml must give
# the catalog tags. scripts/check-labels.sh checks the values on the built image.
if ! printf '%s' "$JSON" | jq -e '(.tags // []) | type == "array" and length > 0 and all(.[]; type == "string" and test("^[a-z0-9][a-z0-9-]*$"))' >/dev/null; then
  err 15 "tags must be a non-empty list of lowercase slugs; they become io.openshift.tags (ADR-009)"
fi
for label in name vendor maintainer version release summary description \
  io.k8s.display-name io.k8s.description io.openshift.tags \
  org.opencontainers.image.title org.opencontainers.image.description org.opencontainers.image.vendor \
  org.opencontainers.image.version org.opencontainers.image.licenses org.opencontainers.image.source \
  org.opencontainers.image.revision org.opencontainers.image.created org.opencontainers.image.url \
  org.opencontainers.image.base.name org.opencontainers.image.base.digest \
  vcs-ref vcs-type build-date url \
  com.stakater.upstream.repo com.stakater.upstream.version com.stakater.upstream.commit; do
  grep -Eq "^(LABEL)?[[:space:]]+${label//./\\.}=" "$CF" || err 15 "Containerfile does not set the label '$label' (ADR-009)"
done

# rule 16: staging visibility is public or private; absent means private
# (ADR-002 rev 6). Declaring public is a decision, made in a reviewed PR.
visibility=$(get .staging.visibility)
case "$visibility" in
  "" | public | private) ;;
  *) err 16 "staging.visibility must be 'public' or 'private' (default private), got '$visibility'" ;;
esac

# rule 17: a functional/ directory holds an executable test.sh, which the smoke
# test runs. A directory without one would look tested and not be.
if [ -d "$DIR/functional" ]; then
  if [ ! -f "$DIR/functional/test.sh" ]; then
    err 17 "functional/ exists but has no test.sh"
  elif [ ! -x "$DIR/functional/test.sh" ]; then
    err 17 "functional/test.sh is not executable"
  fi
fi

# rule 18: build.dropVendor, when present, is a boolean (ADR-003 §7). A typo
# would otherwise be read as "do not drop" and the prefetch would fail later.
if ! printf '%s' "$JSON" | jq -e '(.build // {}) | (has("dropVendor") | not) or (.dropVendor | type == "boolean")' >/dev/null; then
  err 18 "build.dropVendor must be true or false, got '$(get .build.dropVendor)'"
fi

# rule 19: a Crossplane package (ADR-005, story X.1). Crossplane reads
# /package.yaml from the image and runs the image itself, so an xpkg must say
# which kind of package it is and its Containerfile must put that file at the
# image root. A container must not claim to be a package.
package_type=$(get .package.type)
if [ "$kind" = xpkg ]; then
  case "$package_type" in
    provider | function) ;;
    *) err 19 "package.type must be 'provider' or 'function' for kind: xpkg, got '$package_type'" ;;
  esac
  grep -Eq '^COPY[[:space:]].*[[:space:]]/package\.yaml[[:space:]]*$' "$CF" ||
    err 19 "Containerfile must COPY the package metadata to /package.yaml (Crossplane reads it from the image root)"
elif printf '%s' "$JSON" | jq -e 'has("package")' >/dev/null; then
  err 19 "a package block is only for kind: xpkg"
fi

# rule 20: more pinned sources (ADR-003 decision 10). Each needs a path inside
# the source directory, an https repository, a full commit, and either the tag
# that points at it or a stated reason why there is none.
if ! printf '%s' "$JSON" | jq -e '(.build.extraSources // []) | type == "array"' >/dev/null; then
  err 20 "build.extraSources must be a list"
else
  earlier=" "
  while IFS= read -r extra; do
    [ -n "$extra" ] || continue
    x() { printf '%s' "$extra" | jq -r "$1 // \"\""; }
    x_path=$(x .path)
    [[ "$x_path" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] && [[ "$x_path" != *..* ]] ||
      err 20 "build.extraSources path '$x_path' must be a relative path inside the source directory"
    # Story L.2: compiledIn (does the source end up in the shipped artifact)
    # and submoduleOf (a git submodule of an earlier entry, or of ".", the
    # main source; fetch-source.sh checks the commit against the parent's).
    printf '%s' "$extra" | jq -e '(has("compiledIn") | not) or (.compiledIn | type == "boolean")' >/dev/null ||
      err 20 "build.extraSources entry '$x_path': compiledIn must be true or false, got '$(x .compiledIn)'"
    x_of=$(x .submoduleOf)
    if [ -n "$x_of" ] && [ "$x_of" != . ]; then
      if [[ "$earlier" != *" $x_of "* ]]; then
        err 20 "build.extraSources entry '$x_path': submoduleOf '$x_of' must be '.' or the path of an earlier entry (a parent comes before its submodules)"
      elif [[ "$x_path" != "$x_of"/* ]]; then
        err 20 "build.extraSources entry '$x_path' must be inside '$x_of', the source it is a submodule of"
      fi
    fi
    earlier="$earlier$x_path "
    # ADR-003 rev 14 (b), story G.1: git:// only where the host serves no
    # https, with the reason as noHttps; fetch-source.sh checks the commit.
    x_repo=$(x .repo)
    if [[ "$x_repo" =~ ^git://[^[:space:]]+$ ]]; then
      [ -n "$(x .noHttps)" ] ||
        err 20 "build.extraSources entry '$x_path': a git:// repo needs noHttps, the reason its host serves no https (ADR-003 revision 14)"
    elif [[ "$x_repo" =~ ^https://[^[:space:]]+$ ]]; then
      [ -z "$(x .noHttps)" ] ||
        err 20 "build.extraSources entry '$x_path': noHttps is only for a git:// repo; this one is https"
    else
      err 20 "build.extraSources repo must be an https:// URL (or git:// with noHttps), got '$x_repo'"
    fi
    [[ "$(x .commit)" =~ ^[a-f0-9]{40}$ ]] || err 20 "build.extraSources commit must be 40 hex characters, got '$(x .commit)'"
    if [ -z "$(x .version)" ] && [ -z "$(x .untagged)" ]; then
      err 20 "build.extraSources entry '$x_path' needs version (the tag at that commit) or untagged (why there is no tag, and what identifies the commit)"
    fi
    # ADR-008 rev 4: purl and cpe are what the scanners match a compiled-in
    # source by (scripts/sources-sbom.sh). Only on a compiled-in, tagged
    # source, and at its version: a stale one would scan what is not built.
    # The numbers must agree: the entry's, in order, end the reference's
    # (v29.0 is protobuf's C++ 5.29.0, cares-1_19_1 is c-ares 1.19.1), or the
    # same digits run together (re2's tag 2022-04-01 is Conan's 20220401).
    # cpe may be a list: NVD files some projects under several vendors.
    while read -r ref ref_v; do
      [ -n "$ref_v" ] || continue
      if [ "$(x .compiledIn)" != true ]; then
        err 20 "build.extraSources entry '$x_path': $ref is only for a compiledIn: true source"
        continue
      fi
      if [ -z "$(x .version)" ]; then
        err 20 "build.extraSources entry '$x_path': $ref needs version; an untagged source has no version a database knows"
        continue
      fi
      if [ "$ref" = purl ]; then
        [[ "$ref_v" =~ ^pkg:[a-z]+/[^@[:space:]]+@[^@[:space:]]+$ ]] || {
          err 20 "build.extraSources entry '$x_path': purl must be pkg:<type>/<name>@<version>, got '$ref_v'"
          continue
        }
        ref_at=${ref_v##*@}
        ref_at=${ref_at%%[?#]*}
      else
        [[ "$ref_v" =~ ^cpe:2\.3:a:[^:]+:[^:]+:[^:]+(:[^:]+){7}$ ]] || {
          err 20 "build.extraSources entry '$x_path': cpe must be cpe:2.3:a:<vendor>:<product>:<version>:..., got '$ref_v'"
          continue
        }
        ref_at=$(printf '%s' "$ref_v" | cut -d: -f6)
      fi
      want=$(printf '%s' "$(x .version)" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
      got=$(printf '%s' "$ref_at" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
      if [ -z "$want" ] || { [[ " $got" != *" $want" ]] && [ "${got// /}" != "${want// /}" ]; }; then
        err 20 "build.extraSources entry '$x_path': $ref '$ref_v' is not at the entry's version $(x .version)"
      fi
    done <<EOF3
$(printf '%s' "$extra" | jq -r '(.purl // empty | "purl \(.)"), ([.cpe // empty] | flatten[] | "cpe \(.)")')
EOF3
  done <<EOF2
$(printf '%s' "$JSON" | jq -c '(.build.extraSources // [])[]')
EOF2
fi

# rule 21: no image without a functional test (ADR-010, story T.1). "It
# starts" is not "it works". An image that has no test yet says so with
# test.functionalWaiver: a reason, and a date at most 30 days ahead on which
# the waiver runs out and this rule fails. NOW (epoch seconds) overrides the
# current time; tests use it.
waiver=$(printf '%s' "$JSON" | jq -c '.test.functionalWaiver // empty')
if [ -e "$DIR/functional/test.sh" ]; then
  [ -z "$waiver" ] || err 21 "test.functionalWaiver is set, but the image has a functional test: remove the waiver"
elif [ -z "$waiver" ]; then
  err 21 "no functional test: add functional/test.sh, a test of what the image does (ADR-010). If it cannot be written yet, set test.functionalWaiver with a reason and an until date"
else
  w_reason=$(printf '%s' "$waiver" | jq -r '.reason // ""')
  w_until=$(printf '%s' "$waiver" | jq -r '.until // ""')
  [ -n "$w_reason" ] || err 21 "test.functionalWaiver needs a reason: what the functional test is waiting for"
  if ! [[ "$w_until" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    err 21 "test.functionalWaiver needs until, a date (YYYY-MM-DD) on which the waiver runs out, got '$w_until'"
  else
    w_state=$(jq -rn --arg until "$w_until" --argjson now "${NOW:-$(date +%s)}" '
      (($until + "T23:59:59Z") | fromdateiso8601) as $end
      | if $end < $now then "expired" elif ($end - $now) > (31 * 86400) then "far" else "ok" end') || w_state=unreadable
    case "$w_state" in
      ok) ;;
      expired) err 21 "test.functionalWaiver expired on $w_until: write the functional test" ;;
      far) err 21 "test.functionalWaiver until $w_until is more than 30 days ahead" ;;
      *) err 21 "test.functionalWaiver until '$w_until' is not a date" ;;
    esac
  fi
fi

# rule 25: test.openshiftWaiver (ADR-007 rev 5): the image's test needs rights
# the shared OpenShift cluster does not give, so the daily OpenShift re-test
# does not run it. A reason, and a date at most 30 days ahead on which this
# rule fails. It is never a pass: nothing may say OpenShift (ADR-010 rev 4).
os_waiver=$(printf '%s' "$JSON" | jq -c '.test.openshiftWaiver // empty')
if [ -n "$os_waiver" ]; then
  [ -n "$(printf '%s' "$os_waiver" | jq -r '.reason // ""')" ] || err 25 "test.openshiftWaiver needs a reason: which right the shared cluster lacks, and the tracking issue"
  os_until=$(printf '%s' "$os_waiver" | jq -r '.until // ""')
  os_state=$(jq -rn --arg until "$os_until" --argjson now "${NOW:-$(date +%s)}" '
    (($until + "T23:59:59Z") | fromdateiso8601) as $end
    | if $end < $now then "expired" elif ($end - $now) > (31 * 86400) then "far" else "ok" end' 2>/dev/null) || os_state=unreadable
  case "$os_state" in
    ok) ;;
    expired) err 25 "test.openshiftWaiver expired on $os_until: test the image on OpenShift, or renew the waiver with a reason" ;;
    far) err 25 "test.openshiftWaiver until $os_until is more than 30 days ahead" ;;
    *) err 25 "test.openshiftWaiver needs until, a date (YYYY-MM-DD) at most 30 days ahead, got '$os_until'" ;;
  esac
fi

# rule 22: the binary's version (ADR-010 layer 4; Hummingbird's "versions"
# test). test.version.command says how to ask the image for its version, and
# the build fails unless the answer names the pinned upstream version
# (scripts/test-image.sh). An image whose binary reports no version says so,
# and why, with test.version.none.
v_command=$(printf '%s' "$JSON" | jq -c '.test.version.command // empty')
v_none=$(get .test.version.none)
if [ -n "$v_command" ] && [ -n "$v_none" ]; then
  err 22 "test.version has both a command and a reason for none: keep one"
elif [ -n "$v_command" ]; then
  printf '%s' "$v_command" | jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' >/dev/null ||
    err 22 "test.version.command must be a non-empty list of arguments that make the image print its version"
elif [ -z "$v_none" ]; then
  err 22 "test.version must say how the image reports its version (command, and entrypoint if it is not the image's own), or why it reports none (none)"
fi
v_expect=$(get .test.version.expect)
if [ -n "$v_expect" ] && [[ "$(get .upstream.version)" != "$v_expect"* ]]; then
  err 22 "test.version.expect ($v_expect) must be the start of upstream.version ($(get .upstream.version)): only a suffix of the tag may be left out"
fi

# rule 23: a bad configuration fails loudly (ADR-010 layer 4; Hummingbird's
# "exit-on-invalid-kubeconfig"). Optional: test.badConfig.command gives the
# image a configuration that cannot work, and the build fails unless it exits
# non-zero and its output matches test.badConfig.message
# (scripts/test-image.sh). When present, both are needed.
if printf '%s' "$JSON" | jq -e '.test.badConfig != null' >/dev/null; then
  printf '%s' "$JSON" | jq -e '.test.badConfig.command | type == "array" and length > 0 and all(.[]; type == "string")' >/dev/null ||
    err 23 "test.badConfig.command must be a non-empty list of arguments that give the image a configuration that cannot work"
  [ -n "$(get .test.badConfig.message)" ] ||
    err 23 "test.badConfig.message must be set: what the image must say (an extended regular expression) when it refuses that configuration"
fi

# rule 33: a download the build needs, only by recorded exception (ADR-003
# decision 18 f). Each entry of build.downloads names an https URL and its
# sha256, why, who decided and when, and a review date at most 6 months
# (183 days) after the decision; the rule fails after that date (NOW, epoch
# seconds, overrides today for tests). Hermeto's generic fetcher takes it
# from a lock of our own (artifacts.lock.yaml, in a kind: lockfile patch),
# which may name only recorded URLs, each with its recorded sha256; and the
# Containerfile checks the file again with sha256sum.
dl_locks=$(cat "$DIR"/patches/*.patch 2>/dev/null | grep -E '^\+ *(- )?download_url:' | sed -E 's/.*download_url: *"?([^" ]+)"?.*/\1/' || true)
while IFS= read -r dl; do
  [ -n "$dl" ] || continue
  dd() { printf '%s' "$dl" | jq -r "$1 // \"\""; }
  url=$(dd .url) sum=$(dd .sha256)
  [[ "$url" =~ ^https://[^[:space:]]+$ ]] || err 33 "build.downloads: url must be an https URL, got '$url'"
  [[ "$sum" =~ ^[a-f0-9]{64}$ ]] || err 33 "build.downloads $url: sha256 must be 64 hex characters, got '$sum'"
  for f in reason decidedBy; do [ -n "$(dd ".$f")" ] || err 33 "build.downloads $url: needs $f"; done
  state=$(jq -rn --arg d "$(dd .decided)" --arg r "$(dd .review)" --argjson now "${NOW:-$(date +%s)}" '
    (try (($d + "T00:00:00Z") | fromdateiso8601) catch null) as $dec
    | (try (($r + "T23:59:59Z") | fromdateiso8601) catch null) as $rev
    | if $dec == null or $rev == null then "dates"
      elif $rev - $dec > 183 * 86400 then "far"
      elif $now > $rev then "past" else "ok" end')
  case "$state" in
    dates) err 33 "build.downloads $url: needs decided and review, dates (YYYY-MM-DD)" ;;
    far) err 33 "build.downloads $url: review $(dd .review) is more than 6 months after decided $(dd .decided)" ;;
    past) err 33 "build.downloads $url: its review date $(dd .review) has passed; review the exception (ADR-003 decision 18 f)" ;;
  esac
  printf '%s\n' "$dl_locks" | grep -qxF "$url" ||
    err 33 "build.downloads $url: no artifacts.lock.yaml in a kind: lockfile patch names it"
  cat "$DIR"/patches/*.patch 2>/dev/null | grep -A3 -F "download_url: \"$url\"" | grep -qF "checksum: \"sha256:$sum\"" ||
    err 33 "build.downloads $url: the lock must give it checksum sha256:$sum, the recorded sha256"
  grep -v '^[[:space:]]*#' "$CF" | grep -F 'hermeto-output/deps/generic/' | grep -qF sha256sum ||
    err 33 "build.downloads $url: the Containerfile must check the prefetched file with sha256sum (a line with sha256sum and hermeto-output/deps/generic/)"
done <<EOF2
$(printf '%s' "$JSON" | jq -c '(.build.downloads // [])[]')
EOF2
recorded=$(printf '%s' "$JSON" | jq -r '(.build.downloads // [])[].url')
while IFS= read -r u; do
  [ -n "$u" ] || continue
  printf '%s\n' "$recorded" | grep -qxF "$u" || err 33 "a lock downloads $u, which build.downloads does not record"
done <<<"$dl_locks"

# rule 34: a Maven image (ADR-003 decision 18 c). Its lockfiles are one OCI
# image, pinned by digest in build.maven.lockfiles; scripts/prefetch.sh makes
# the x-maven entry from it, so build.prefetch never lists one by hand. The
# build never runs Maven's wrapper (./mvnw downloads Maven).
m_locks=$(get .build.maven.lockfiles)
if [ -n "$m_locks" ] && ! [[ "$m_locks" =~ ^[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]]; then
  err 34 "build.maven.lockfiles must be the lockfile image by digest, <repository>@sha256:<64 hex>, got '$m_locks'"
fi
if printf '%s' "$prefetch" | jq -e '[.. | objects | select(.type == "x-maven")] | length > 0' >/dev/null 2>&1; then
  err 34 "build.prefetch lists x-maven by hand; scripts/prefetch.sh adds it from build.maven.lockfiles"
fi
if grep -v '^[[:space:]]*#' "$CF" | grep -qE '(^|[^[:alnum:]_])\./mvnw'; then
  err 34 "the Containerfile runs ./mvnw, which downloads Maven; use the toolchain image's mvn"
fi

# rule 43: a Gradle image (ADR-003 decision 21, story L.5). Its record of one
# networked build is one OCI image pinned by digest (build.gradle.lockfiles),
# made against only the https repositories it lists, for each of its builds
# (a path and the arguments). Gradle is a build tool from its signed
# distribution (build.buildTools, checked by rule 29), never the wrapper,
# which downloads it; and every gradle the Containerfile runs is offline,
# with the init script and Hermeto's prefetched repository in place of every
# repository the build declares.
if [ "$(printf '%s' "$JSON" | jq '.build.gradle != null')" = true ]; then
  g_locks=$(get .build.gradle.lockfiles)
  [[ "$g_locks" =~ ^[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] ||
    err 43 "build.gradle.lockfiles must be the record's image by digest, <repository>@sha256:<64 hex>, got '$g_locks'"
  [ "$(printf '%s' "$JSON" | jq '(.build.gradle.repositories // []) | length')" -gt 0 ] ||
    err 43 "build.gradle.repositories must list at least one repository (only those are used)"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [[ "$r" =~ ^https://[^[:space:],]+$ ]] || err 43 "build.gradle.repositories: '$r' must be an https:// URL"
  done < <(printf '%s' "$JSON" | jq -r '(.build.gradle.repositories // [])[]')
  if [ "$(printf '%s' "$JSON" | jq '(.build.gradle.builds // []) | length')" -eq 0 ]; then
    err 43 "build.gradle.builds must list each Gradle build: a path in the source and its args"
  fi
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    [ -n "$(printf '%s' "$b" | jq -r '.path // ""')" ] || err 43 "build.gradle.builds: an entry has no path"
    [ "$(printf '%s' "$b" | jq '(.args // []) | length')" -gt 0 ] ||
      err 43 "build.gradle.builds: '$(printf '%s' "$b" | jq -r '.path // "?"')' has no args (the tasks and flags of that build)"
  done < <(printf '%s' "$JSON" | jq -c '(.build.gradle.builds // [])[]')
  [ "$(printf '%s' "$JSON" | jq '[(.build.buildTools // [])[] | select(.name == "gradle")] | length')" = 1 ] ||
    err 43 "a Gradle image declares Gradle as one build tool (build.buildTools, name: gradle), from its signed distribution"
  [ "$(printf '%s' "$JSON" | jq '.build.maven != null')" = false ] ||
    err 43 "build.maven and build.gradle are both set: one Java build tool per image"
  g_lines=$(awk '{ if (sub(/\\[[:space:]]*$/, "")) { buf = buf $0 " "; next } print buf $0; buf = "" }' "$CF" | grep -v '^[[:space:]]*#' || true)
  if printf '%s\n' "$g_lines" | grep -qE '(^|[^[:alnum:]_])\./gradlew'; then
    err 43 "the Containerfile runs ./gradlew, which downloads Gradle; run the gradle of the build tool"
  fi
  g_runs=$(printf '%s\n' "$g_lines" | grep -E '(^|[[:space:]/])gradle[[:space:]]+-' || true)
  [ -n "$g_runs" ] || err 43 "the Containerfile runs no gradle (a Gradle image builds with it, offline)"
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    printf '%s' "$l" | grep -qE '(^|[[:space:]])--offline([[:space:]]|$)' || err 43 "every gradle the Containerfile runs needs --offline: $l"
    printf '%s' "$l" | grep -qF -- '--init-script /tmp/gradle-init.gradle' ||
      err 43 "every gradle the Containerfile runs needs --init-script /tmp/gradle-init.gradle: $l"
    printf '%s' "$l" | grep -qF -- '-Dfactory.gradle.repositories=file:///tmp/hermeto-output/deps/maven' ||
      err 43 "every gradle the Containerfile runs needs -Dfactory.gradle.repositories=file:///tmp/hermeto-output/deps/maven: $l"
  done <<<"$g_runs"
fi

# rule 24: a build tool from a lockfile of our own (ADR-003 decision 11). A
# lockfile deviation may name the tool it brings (tool: <npm package>@<exact
# version>). It must then say where upstream pins that tool's checksum
# (checksum), and the Containerfile must run sha512sum on the installed
# package, so the tool that runs is the one upstream chose, byte for byte.
while IFS= read -r dev; do
  [ -n "$dev" ] || continue
  d() { printf '%s' "$dev" | jq -r "$1 // \"\""; }
  tool=$(d .tool)
  [ -n "$tool" ] || continue
  if [ "$(d .kind)" != lockfile ]; then
    err 24 "deviation $(d .patch) names a tool, but only a kind: lockfile deviation may (ADR-003 decision 11)"
    continue
  fi
  pkg=${tool%@*}
  ver=${tool##*@}
  if [ -z "$pkg" ] || [ "$pkg" = "$tool" ] || ! [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    err 24 "tool '$tool' must be <npm package>@<exact version>, as upstream names it"
    continue
  fi
  [ -n "$(d .checksum)" ] ||
    err 24 "tool $tool: set checksum to where upstream pins the tool's checksum (for example webui/package.json packageManager)"
  if [ "$(d .checksum)" = npm-registry-integrity ]; then
    # Temporary exception (ADR-003 rev 10): upstream names the tool by exact
    # version only. Our lockfile pins it with the registry's integrity and the
    # build checks the version against packageManager; it ends when upstream
    # pins the checksum. An upstream pull request is optional: upstreamPR may
    # be absent, "none" with a reason, or its link, but not a placeholder.
    pr=$(d .upstreamPR)
    [ -z "$pr" ] || [[ "$pr" =~ ^none ]] || [[ "$pr" =~ ^${repo%/}/pull/[0-9]+$ ]] ||
      err 24 "tool $tool: upstreamPR must be absent, 'none' with a reason, or a link to the pull request at $repo that pins the tool's checksum (ADR-003 rev 10)"
    if ! grep -qsF "\"resolved\": \"https://registry.npmjs.org/$pkg/-/${pkg##*/}-$ver.tgz\"" "$DIR/$(d .patch)" ||
      ! grep -qsE '"integrity": "sha512-[A-Za-z0-9+/]+={0,2}"' "$DIR/$(d .patch)"; then
      err 24 "tool $tool: our lockfile ($(d .patch)) must pin $pkg $ver from registry.npmjs.org with its sha512 integrity"
    fi
    grep -v '^[[:space:]]*#' "$CF" | grep -F "node_modules/$pkg/package.json" | grep -qF packageManager ||
      err 24 "tool $tool: the Containerfile must check the installed version against upstream's packageManager (a line with node_modules/$pkg/package.json and packageManager)"
    continue
  fi
  # The installed package (Yarn: upstream hashes bin/yarn.js), or the npm
  # tarball Hermeto prefetched (pnpm: upstream hashes the tarball).
  grep -v '^[[:space:]]*#' "$CF" | grep -E "node_modules/$pkg/|hermeto-output/deps/npm/${pkg##*/}-" | grep -qF sha512sum ||
    err 24 "tool $tool: the Containerfile must check it with sha512sum against upstream's checksum (a line with sha512sum and node_modules/$pkg/, or the prefetched tarball hermeto-output/deps/npm/${pkg##*/}-<version>.tgz)"
done <<EOF2
$(printf '%s' "$JSON" | jq -c '(.deviations // [])[]')
EOF2

# rule 25: a Rust image shows the CVE gate its crates (story L.1, ADR-003
# decision 13). An image is a Rust image when its main source (path ".") is
# prefetched with cargo; Rust in a second source only (function-kcl) is not.
# The scanners find no crate in a Rust binary by themselves: grype reads only
# the list cargo-auditable records in the binary, and trivy reads that and a
# Cargo.lock shipped in the image. So both are required.
if printf '%s' "$prefetch" | jq -e '[.. | objects | select(.type == "cargo" and ((.path // ".") | ltrimstr("./") | . == "." or . == ""))] | length > 0' >/dev/null 2>&1; then
  grep -Eq '(^|[[:space:]])cargo[[:space:]]+auditable[[:space:]]+build([[:space:]]|$)' "$CF" ||
    err 25 "a Rust image must build with 'cargo auditable build', so grype and trivy see the crates compiled in (ADR-003 decision 13)"
  awk -v dest="/usr/share/$name/Cargo.lock" '
    /^FROM[[:space:]]/ { found = 0 }
    /^COPY[[:space:]]/ && $NF == dest { found = 1 }
    END { exit found ? 0 : 1 }' "$CF" ||
    err 25 "a Rust image must ship upstream's Cargo.lock in its final stage at /usr/share/$name/Cargo.lock, for trivy (ADR-003 decision 13)"
fi

# rule 27: UBI packages come from a lockfile, prefetched by Hermeto's rpm
# fetcher, and are installed from the prefetched repositories only, with the
# network off and signature checks on (ADR-003 decision 15, story U.1).
REPOSDIR=/tmp/hermeto-output/deps/rpm/x86_64/repos.d
IN="$DIR/rpms.in.yaml"
LOCK="$DIR/rpms.lock.yaml"
[ ! -f "$LOCK" ] || [ -f "$IN" ] ||
  err 27 "rpms.lock.yaml needs the rpms.in.yaml it was written from (ADR-003 decision 15)"
[ ! -f "$IN" ] || [ -f "$LOCK" ] ||
  err 27 "rpms.in.yaml has no rpms.lock.yaml: run scripts/rpm-lock.sh $DIR"
# Every package-manager install, one command per line: continuation lines
# joined, comments dropped, and each RUN split at &&, || and ;.
installs=$(awk '
  /^[[:space:]]*#/ { next }
  { if (sub(/\\[[:space:]]*$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""; gsub(/&&|\|\||;/, "\n", line); print line }' "$CF" |
  grep -E '(^|[[:space:]])(microdnf|dnf|yum)[[:space:]]+([^[:space:]]+[[:space:]]+)*install([[:space:]]|$)' || true)
if [ -n "$installs" ]; then
  [ -f "$LOCK" ] || err 27 "the Containerfile installs RPMs but there is no rpms.lock.yaml; the build has no network (ADR-003 decision 15)"
  while IFS= read -r cmd; do
    short=$(printf '%s' "$cmd" | sed -E 's/^.*(^|[[:space:]])((micro)?dnf|yum)[[:space:]]/\2 /' | cut -c1-80)
    [[ "$cmd" == *"--setopt=reposdir=$REPOSDIR"* ]] ||
      err 27 "'${short}…' must install from the prefetched repositories only: --setopt=reposdir=$REPOSDIR"
    if [[ "$cmd" =~ --nogpgcheck|gpgcheck=(0|[Ff]alse|no) ]]; then
      err 27 "'${short}…' turns off the signature check; every package must carry Red Hat's signature"
    fi
    [[ "$cmd" != *--enablerepo* ]] ||
      err 27 "'${short}…' uses --enablerepo; only the prefetched repositories may be read"
  done <<<"$installs"
fi
if [ -f "$LOCK" ]; then
  if [[ "$base_image" =~ ^ubi([0-9]+)/ ]]; then
    ubi=${BASH_REMATCH[1]}
  else
    ubi=
    err 27 "an image with rpms.lock.yaml needs a UBI runtime base (ubi<N>/<name>), got '$base_image'"
  fi
  base="$base_registry/$base_image:$(sed -n 's/^ARG BASE_TAG=//p' "$CF" | head -n 1)"
  locked=$(sed -n 's/^# base: //p' "$LOCK" | head -n 1)
  if [ -z "$locked" ]; then
    err 27 "rpms.lock.yaml does not record the base it was resolved against ('# base:'); run scripts/rpm-lock.sh $DIR"
  elif [ "$locked" != "$base" ]; then
    err 27 "rpms.lock.yaml was resolved against $locked, but the base is $base: run scripts/rpm-lock.sh $DIR"
  fi
  if ! LJSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$LOCK"); then
    err 27 "could not read $LOCK as YAML"
  else
    lj() { printf '%s' "$LJSON" | jq -r "$1"; }
    if [ "$(lj '.lockfileVersion')" != 1 ] || [ "$(lj '.lockfileVendor')" != redhat ]; then
      err 27 "rpms.lock.yaml must be lockfileVersion 1, lockfileVendor redhat"
    fi
    [ "$(lj '[.arches[]?.arch] | join(",")')" = x86_64 ] ||
      err 27 "rpms.lock.yaml must be for x86_64 only (ADR-002 rule 8), got '$(lj '[.arches[]?.arch] | join(",")')'"
    [ "$(lj '[.arches[]?.packages[]?] | length')" -gt 0 ] ||
      err 27 "rpms.lock.yaml locks no package"
    prefix="https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi$ubi/"
    while IFS=$'\t' read -r url checksum size; do
      [ -z "$ubi" ] || [[ "$url" == "$prefix"* ]] ||
        err 27 "$url is not from UBI $ubi's repositories ($prefix)"
      [[ "$checksum" =~ ^sha256:[a-f0-9]{64}$ ]] || err 27 "$url: checksum must be sha256:<64 hex>, got '$checksum'"
      [[ "$size" =~ ^[1-9][0-9]*$ ]] || err 27 "$url: size must be its size in bytes, got '$size'"
    done < <(lj '.arches[]? | ((.packages // []) + (.source // []))[] | [.url // "", .checksum // "", (.size // "" | tostring)] | @tsv')
  fi
fi

# rule 30: the headers of a UBI library (ADR-003 rev 14 (a), story G.1). An
# extra source with headersFor: <package> is compiled against, and the program
# runs with UBI's package, so its tag must be at the version the lock installs
# (epoch and release aside). A base bump that moves the library fails here.
while IFS=$'\t' read -r h_path h_pkg h_version; do
  if [ -z "$h_version" ]; then
    err 30 "build.extraSources entry '$h_path': headersFor needs version, the tag at the version of $h_pkg"
  elif [ ! -f "$LOCK" ] || [ -z "${LJSON:-}" ]; then
    err 30 "build.extraSources entry '$h_path': headersFor $h_pkg needs rpms.lock.yaml installing $h_pkg"
  else
    h_evr=$(printf '%s' "$LJSON" | jq -r --arg p "$h_pkg" '[.arches[]?.packages[]? | select(.name == $p) | .evr] | first // ""')
    # Not locked: the base has it already. Then the build itself must check
    # the version: [ "$(rpm -q --qf '%{VERSION}' <package>)" = <version> ].
    [ -n "$h_evr" ] || h_evr=$(sed -n "s/^[^#]*rpm -q --qf '%{VERSION}' $h_pkg)\" = \([0-9.]*\) .*/\1/p" "$CF" | head -n 1)
    if [ -z "$h_evr" ]; then
      err 30 "build.extraSources entry '$h_path': headersFor $h_pkg, but rpms.lock.yaml does not install $h_pkg, and the Containerfile does not check the base's: [ \"\$(rpm -q --qf '%{VERSION}' $h_pkg)\" = <version> ]"
    else
      h_rpm=${h_evr#*:}
      h_rpm=${h_rpm%%-*}
      want=$(printf '%s' "$h_rpm" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
      got=$(printf '%s' "$h_version" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
      [[ " $got" == *" $want" ]] ||
        err 30 "build.extraSources entry '$h_path': $h_version is not the version of $h_pkg the lock installs ($h_rpm)"
    fi
  fi
done < <(printf '%s' "$JSON" | jq -r '(.build.extraSources // [])[] | select(.headersFor) | [.path // "-", .headersFor, .version // ""] | @tsv')

# rule 29: a build tool from its signed release tarball (ADR-003 decision 16,
# story D.2). The one use of Hermeto's generic fetcher: a build tool that no
# typed fetcher, no UBI repository and no git source can supply (Bison and
# Flex for PostgreSQL). Each is declared in build.buildTools with its reason
# and its signing key's fingerprint; artifacts.lock.yaml holds exactly each
# tarball and its signature, pinned by sha256 and fetched over https; the
# build checks the signature with gpgv against the committed key; and the
# shipped (last) stage neither reads the artifacts nor copies from a stage
# that does.
# ADR-003 decision 20 (rule 42): the lock may also hold an upstream's signed
# source archive (upstream.sourceDist.file) and its .asc, and the shipped
# stage may copy from the stage that unpacks that archive, and from no other
# that reads deps/generic.
GLOCK="$DIR/artifacts.lock.yaml"
tools=$(printf '%s' "$JSON" | jq -c '(.build.buildTools // [])[]')
sdfile=$(get .upstream.sourceDist.file)
if [ -f "$GLOCK" ] && [ -z "$tools" ] && [ -z "$sdfile" ]; then
  err 29 "artifacts.lock.yaml needs build.buildTools or upstream.sourceDist: the generic fetcher is only for a declared build tool or a signed source archive (ADR-003 decisions 16 and 20)"
fi
if [ -n "$tools" ] && [ ! -f "$GLOCK" ]; then
  err 29 "build.buildTools is set, but there is no artifacts.lock.yaml to fetch the tarballs from"
fi
if [ -f "$GLOCK" ] && { [ -n "$tools" ] || [ -n "$sdfile" ]; }; then
  if ! GJSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$GLOCK"); then
    err 29 "could not read $GLOCK as YAML"
  else
    gj() { printf '%s' "$GJSON" | jq -r "$1"; }
    [ "$(gj '.metadata.version // ""')" = 1.0 ] || err 29 "artifacts.lock.yaml must have metadata.version \"1.0\" (Hermeto's generic lockfile)"
    allowed=" "
    [ -z "$sdfile" ] || allowed=" $sdfile $sdfile.asc "
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      tj() { printf '%s' "$t" | jq -r "$1 // \"\""; }
      t_name=$(tj .name) t_tarball=$(tj .tarball) t_key=$(tj .key)
      for f in name version tarball key fingerprint reason; do
        [ -n "$(tj ".$f")" ] || err 29 "build.buildTools entry '$t_name' needs $f"
      done
      [[ "$(tj .fingerprint)" =~ ^[0-9A-F]{40}$ ]] ||
        err 29 "build.buildTools entry '$t_name': fingerprint must be the signing key's 40 hex digits (upper case), got '$(tj .fingerprint)'"
      [ -z "$t_key" ] || [ -s "$DIR/$t_key" ] || err 29 "build.buildTools entry '$t_name': its key $t_key is not committed in $DIR"
      [ -n "$t_tarball" ] || continue
      allowed="$allowed$t_tarball $t_tarball.sig "
      for f in "$t_tarball" "$t_tarball.sig"; do
        [ "$(printf '%s' "$GJSON" | jq --arg f "$f" '[.artifacts[]? | select(.filename == $f)] | length')" = 1 ] ||
          err 29 "artifacts.lock.yaml must list $f once (the build tool '$t_name' and its signature)"
      done
      # The build checks the signature: gpgv on the same line as both files.
      awk '{ if (sub(/\\[[:space:]]*$/, "")) { buf = buf $0 " "; next } print buf $0; buf = "" }' "$CF" |
        grep -E "(^|[[:space:]])gpgv[[:space:]]" | grep -F "$t_tarball.sig" | grep -qF "$t_tarball " ||
        err 29 "the Containerfile must check $t_tarball.sig with gpgv against the committed key before using $t_tarball"
    done <<<"$tools"
    while IFS=$'\t' read -r url checksum filename; do
      [[ "$url" =~ ^https://[^[:space:]]+$ ]] || err 29 "$filename: download_url must be https://, got '$url'"
      [[ "$checksum" =~ ^sha256:[a-f0-9]{64}$ ]] || err 29 "$filename: checksum must be sha256:<64 hex>, got '$checksum'"
      [[ "$allowed" == *" $filename "* ]] || err 29 "artifacts.lock.yaml lists $filename, which is not a declared build tool's tarball or signature, nor upstream.sourceDist's archive or signature"
    done < <(gj '.artifacts[]? | [.download_url // "", .checksum // "", .filename // ""] | @tsv')
  fi
  # Nothing of it is shipped: the last stage neither reads deps/generic nor
  # copies from a stage that does. (A later stage may use the built tool, as
  # PostgreSQL's build stage runs bison; it ships only what that stage builds.)
  last=$(grep -nE '^FROM[[:space:]]' "$CF" | tail -n 1 | cut -d: -f1)
  tainted=" "
  stage=""
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    if [[ "$line" =~ ^FROM[[:space:]]+[^[:space:]]+([[:space:]]+[Aa][Ss][[:space:]]+([^[:space:]]+))? ]]; then
      stage=${BASH_REMATCH[2]:-}
      continue
    fi
    if [[ "$line" == *deps/generic* ]] || { [[ "$line" =~ --from=([^[:space:]]+) ]] && [[ "$tainted" == *" ${BASH_REMATCH[1]} "* ]]; }; then
      if [ "$n" -gt "$last" ]; then
        err 29 "the shipped (last) stage must not read the generic artifacts (a build tool's tarball, or the source archive itself) or copy from a stage that reads a build tool's (line $n): nothing of them may ship"
      elif [ -n "$stage" ] && [[ "$line" == *deps/generic* ]]; then
        # The stage that unpacks the source archive reads only it, by name, or
        # all of deps/generic when no build tool is in there (decision 20 (e)).
        if [ -n "$sdfile" ] && { [ -z "$tools" ] || [[ "$line" == *"deps/generic/$sdfile"* ]]; }; then
          :
        else
          tainted="$tainted$stage "
        fi
      fi
    fi
  done <"$CF"
fi

# rule 28: admission exception (ADR-002 rev 16, rule 1(c)). An upstream with
# no release in the last 6 months is admitted only by an exception the owner
# recorded: a reason, the owner, the date decided, and a review date at most
# 6 months ahead, on which this rule fails until it is renewed or the image
# retired. An upstream with no release at all (or, rev 19, none recent enough
# to build from) is pinned at a commit, with a Go
# pseudo-version as upstream.version (v0.0.0-<commit time, UTC>-<first 12 of
# the commit>), or by upstream's own build version (v<major>.<minor>.<commits
# since the root>-g<short commit>, rev 18); fetch-source.sh checks the time or
# the count, and that the commit is on the default branch. Or (rev 20) by the
# version of what upstream packages, v<appVersion>-g<short commit>, read from
# the Chart.yaml that upstream.versionFrom names; fetch-source.sh reads it.
# Or (rev 25, story R.2, the form untagged pins move to) by a snapshot name,
# v<base>_git<YYYYMMDD>[_<n>].<first 7 of the commit>; fetch-source.sh checks
# the base, the date and n against the source. Only that is visible offline: a stale tag is caught at
# admission and on every bump (add-image skill), not here.
exception=$(printf '%s' "$JSON" | jq -c '.admission.exception // empty')
version_from=$(get .upstream.versionFrom)
if [ -n "$version_from" ]; then
  [[ "$version_from" =~ ^([A-Za-z0-9_][A-Za-z0-9._-]*/)*Chart\.yaml$ ]] ||
    err 28 "upstream.versionFrom must be the path of a Chart.yaml inside the source, got '$version_from'"
  if [[ "$version" =~ ^v[0-9]+(\.[0-9]+)+-g([0-9a-f]{7,12})$ ]]; then
    b_hash=${BASH_REMATCH[2]}
    [ "$b_hash" = "${commit:0:${#b_hash}}" ] ||
      err 28 "upstream.version $version names commit $b_hash, but upstream.commit is ${commit:0:${#b_hash}}…"
  else
    err 28 "upstream.version with versionFrom must be v<appVersion>-g<short commit>, got '$version'"
  fi
  [ -n "$exception" ] ||
    err 28 "upstream.version $version names an untagged commit, which fails ADR-002 rule 1(c). Set admission.exception (reason, owner, decided, review), or do not admit it"
elif [[ "$version" == *_git* ]]; then
  # A snapshot name (ADR-002 rev 25): untagged, so it needs the exception.
  if [[ "$version" =~ ^v([0-9]+(\.[0-9]+)*)_git([0-9]{8})(_([0-9]+))?\.([0-9a-f]{7})$ ]]; then
    s_base=${BASH_REMATCH[1]}
    s_date=${BASH_REMATCH[3]}
    s_seq=${BASH_REMATCH[5]}
    s_hash=${BASH_REMATCH[6]}
    [ "$s_hash" = "${commit:0:7}" ] ||
      err 28 "upstream.version $version names commit $s_hash, but upstream.commit is ${commit:0:7}…"
    [[ "$s_date" =~ ^[0-9]{4}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])$ ]] ||
      err 28 "upstream.version $version: the date $s_date is not a date (yyyymmdd, UTC)"
    [ -z "$s_seq" ] || [[ "$s_seq" =~ ^[1-9][0-9]*$ ]] ||
      err 28 "upstream.version $version: the same-day count _$s_seq must be 1 or more"
    if [[ "$s_base" =~ ^0(\.0)*$ ]] && [ "$s_base" != 0.0.0 ]; then
      err 28 "upstream.version $version: no base release is written 0.0.0 (v${s_base}_git sorts after a later v0.1.0)"
    fi
  else
    err 28 "upstream.version $version is not a snapshot name, v<base>_git<YYYYMMDD>[_<n>].<first 7 of the commit>"
  fi
  [ -n "$exception" ] ||
    err 28 "upstream.version $version is a snapshot of an untagged commit: upstream has no release to build from, which fails ADR-002 rule 1(c). Set admission.exception (reason, owner, decided, review), or do not admit it"
elif [[ "$version" =~ ^v0\.0\.0-([0-9]{14})-([0-9a-f]{12})$ ]]; then
  p_time=${BASH_REMATCH[1]}
  p_hash=${BASH_REMATCH[2]}
  [ "$p_hash" = "${commit:0:12}" ] ||
    err 28 "upstream.version $version names commit $p_hash, but upstream.commit is ${commit:0:12}…"
  [[ "$p_time" =~ ^[0-9]{4}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])([01][0-9]|2[0-3])[0-5][0-9][0-5][0-9]$ ]] ||
    err 28 "upstream.version $version: the timestamp $p_time is not a time (yyyymmddhhmmss, UTC)"
  [ -n "$exception" ] ||
    err 28 "upstream.version $version is a pseudo-version: upstream has no release to build from, which fails ADR-002 rule 1(c). Set admission.exception (reason, owner, decided, review), or do not admit it"
elif [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-g([0-9a-f]{7,12})$ ]]; then
  # Upstream's own build version (ADR-002 rev 18): v<major>.<minor>.<commits>-
  # g<short commit>, computed as upstream's Makefile computes it; fetch-source.sh
  # checks the count. Like a pseudo-version, it means upstream has no release.
  b_hash=${BASH_REMATCH[1]}
  [ "$b_hash" = "${commit:0:${#b_hash}}" ] ||
    err 28 "upstream.version $version names commit $b_hash, but upstream.commit is ${commit:0:${#b_hash}}…"
  [ -n "$exception" ] ||
    err 28 "upstream.version $version is upstream's build version of an untagged commit: upstream has no release, which fails ADR-002 rule 1(c). Set admission.exception (reason, owner, decided, review), or do not admit it"
fi
if [ -n "$exception" ]; then
  ex() { printf '%s' "$exception" | jq -r "$1 // \"\" | tostring"; }
  [ -n "$(ex .reason)" ] || err 28 "admission.exception needs a reason: why the image is needed although upstream does not release"
  [ -n "$(ex .owner)" ] || err 28 "admission.exception needs an owner: the person who decided it"
  [[ "$(ex .decided)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || err 28 "admission.exception needs decided, the date (YYYY-MM-DD) it was decided, got '$(ex .decided)'"
  e_review=$(ex .review)
  e_state=$(jq -rn --arg r "$e_review" --argjson now "${NOW:-$(date +%s)}" '
    (($r + "T23:59:59Z") | fromdateiso8601) as $end
    | if $end < $now then "passed" elif ($end - $now) > (184 * 86400) then "far" else "ok" end' 2>/dev/null) || e_state=unreadable
  case "$e_state" in
    ok) ;;
    passed) err 28 "admission.exception review date $e_review has passed: the owner renews the exception with a new review date, or the image is retired (ADR-002 rule 1, Exit)" ;;
    far) err 28 "admission.exception review $e_review is more than 6 months ahead" ;;
    *) err 28 "admission.exception needs review, a date (YYYY-MM-DD) at most 6 months ahead, got '$e_review'" ;;
  esac
fi

# rule 31: the security profile an image is tested under when it cannot run
# under restricted pod security (ADR-010 rev 5, story G.1): root and the
# capabilities it names, why, and when the owner decided. Another capability
# than these is a new decision of the owner's, made here. smoke-test.sh holds
# every pod to it, so the image deploys itself with it.
PROFILE_CAPABILITIES="CHOWN DAC_OVERRIDE DAC_READ_SEARCH FOWNER NET_BIND_SERVICE SETGID SETPCAP SETUID SYS_RESOURCE"
profile=$(printf '%s' "$JSON" | jq -c '.test.securityProfile // empty')
if [ -n "$profile" ]; then
  pf() { printf '%s' "$profile" | jq -r "$1"; }
  unknown=$(pf 'keys - ["runAsUser", "capabilities", "reason", "decided"] | join(", ")')
  [ -z "$unknown" ] || err 31 "test.securityProfile has only runAsUser, capabilities, reason and decided; not: $unknown"
  [ "$(pf .runAsUser)" = 0 ] || err 31 "test.securityProfile runAsUser must be 0: an image that runs as another user needs no profile"
  [ "$(pf '.capabilities | type == "array" and length > 0')" = true ] || err 31 "test.securityProfile needs capabilities, the list of those it adds"
  while IFS= read -r capability; do
    [ -z "$capability" ] || [[ " $PROFILE_CAPABILITIES " == *" $capability "* ]] ||
      err 31 "test.securityProfile capability $capability is not one the owner has allowed ($PROFILE_CAPABILITIES)"
  done < <(pf '.capabilities[]?')
  [ -n "$(pf '.reason // ""')" ] || err 31 "test.securityProfile needs a reason: what in the image needs root and these capabilities"
  [[ "$(pf '.decided // ""')" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || err 31 "test.securityProfile needs decided, the date (YYYY-MM-DD) the owner decided it"
  [ -e "$DIR/smoke/deploy.sh" ] || err 31 "test.securityProfile needs smoke/deploy.sh: the generic smoke pod is always restricted"
fi

# rule 32: consumers are products under one name each (the evidence for
# admission (d), ADR-002 rule 1); another spelling would count as another
# product. Internal: the catalogue site does not show them (owner, 2026-12-18).
CONSUMERS="multi-tenant-operator stakater-cloud-orchestrator reloader-enterprise"
while IFS= read -r consumer; do
  [ -z "$consumer" ] || [[ " $CONSUMERS " == *" $consumer "* ]] ||
    err 32 "consumers: '$consumer' is not a product's name here; use one of: $CONSUMERS"
done < <(printf '%s' "$JSON" | jq -r '(.consumers // [])[]')

# rule 35: upstream's published image, to compare ours with (story T.2,
# SA-10157; scripts/check-parity.sh), at the pinned version, or a reason why
# there is none. Every recorded difference names what differs (entrypoint,
# cmd, user, or an absolute path) and why.
up_image=$(get .upstream.image)
if [ -n "$up_image" ]; then
  [[ "$up_image" =~ ^[^@:[:space:]{}]+:[^@:/[:space:]{}]*\{version\}[^@:/[:space:]{}]*$ ]] ||
    err 35 "upstream.image must be <repository>:<tag> with {version} in the tag and no digest, got '$up_image'"
elif [ -z "$(get .upstream.noImage)" ]; then
  err 35 "upstream.image must name upstream's published image of this version, or upstream.noImage say why there is none"
fi
while IFS= read -r rec; do
  [ -n "$rec" ] || continue
  d=$(printf '%s' "$rec" | jq -r '.difference // ""')
  [[ "$d" =~ ^(entrypoint|cmd|user|/[^[:space:]]+)$ ]] ||
    err 35 "parity: '$d' is not a difference check-parity.sh reports (entrypoint, cmd, user, or an absolute path)"
  printf '%s' "$rec" | jq -e '(.reason // "") | test("\\S")' >/dev/null ||
    err 35 "parity: the difference '$d' has no reason"
done <<EOF2
$(printf '%s' "$JSON" | jq -c '(.parity // [])[]')
EOF2

# rule 36 (story T.3, ADR-010): the Helm charts that deploy this image, so the
# chart test (scripts/chart-test.sh) installs each with the image under test.
# Each is pinned: an oci:// chart, or an https:// repository with repoChart,
# at a version and a digest; or a chart in the pinned upstream source
# (source: <relative path>), whose version says which chart that is. image
# names the values paths that make the chart use the image under test:
# repository (and tag, and registry), or reference for a full image
# reference. upgradeFrom (a remote chart's earlier version, pinned by
# upgradeFromDigest; for a local chart, its earlier published version,
# upgradeFromChart under oci://ghcr.io/stakater/hardened/charts at
# upgradeFromDigest, which approved/charts.yaml must hold, story C.4 case 5),
# upgradeData (a script run with write before the upgrade and check after
# it) and testPod (the pod the functional test talks to) are optional. A chart is named one of three ways: chart (a published oci:// or
# https:// chart, pinned by digest), source (a path inside the pinned upstream
# source) or local (a chart this repository builds, SA-10572) - exactly one.
# optional. Until an
# image declares its charts, chartsWaiver: a reason, and a date at most 30
# days ahead on which this rule fails (like rule 21). NOW overrides the time.
charts=$(printf '%s' "$JSON" | jq -c '.charts // empty')
charts_waiver=$(printf '%s' "$JSON" | jq -c '.chartsWaiver // empty')
n_charts=$(printf '%s' "$JSON" | jq -r '(.charts // []) | if type == "array" then length else -1 end')
if [ "$n_charts" = -1 ]; then
  err 36 "charts must be a list of the charts that deploy the image"
elif [ "$n_charts" -gt 0 ] && [ -n "$charts_waiver" ]; then
  err 36 "chartsWaiver is set, but the image declares charts: remove the waiver"
elif [ "$n_charts" -eq 0 ] && [ -z "$charts_waiver" ]; then
  err 36 "no charts: declare the Helm charts that deploy the image (charts:, story T.3), or set chartsWaiver with a reason and an until date"
elif [ -n "$charts_waiver" ]; then
  cw_reason=$(printf '%s' "$charts_waiver" | jq -r '.reason // ""')
  cw_until=$(printf '%s' "$charts_waiver" | jq -r '.until // ""')
  [ -n "$cw_reason" ] || err 36 "chartsWaiver needs a reason: why the image declares no chart yet"
  cw_state=$(jq -rn --arg until "$cw_until" --argjson now "${NOW:-$(date +%s)}" '
    (($until + "T23:59:59Z") | fromdateiso8601) as $end
    | if $end < $now then "expired" elif ($end - $now) > (31 * 86400) then "far" else "ok" end' 2>/dev/null) || cw_state=unreadable
  case "$cw_state" in
    ok) ;;
    expired) err 36 "chartsWaiver expired on $cw_until: declare the image's charts" ;;
    far) err 36 "chartsWaiver until $cw_until is more than 30 days ahead" ;;
    *) err 36 "chartsWaiver needs until, a date (YYYY-MM-DD) at most 30 days ahead, got '$cw_until'" ;;
  esac
else
  # coveredBy (a Crossplane package only; the owner, 2027-01-02: "yes change
  # rule 36"): a package is installed by Crossplane, not by a chart, so a
  # chart test of its own cannot run it; another image's chart entry whose
  # scenario installs the package covers it: coveredBy: images/<image>#<entry>.
  # The entry must exist, and its preInstall script (or the script it execs
  # in this repository, one level) must name the package: the narrowest
  # static sign that the scenario installs it, since a scenario installs a
  # package through a script (scripts/xpkg-smoke.sh) that takes its name.
  root=${CHECK_IMAGE_ROOT:-$(cd "$DIR/../.." && pwd)}
  while IFS=$'\t' read -r cname cov; do
    [ -n "$cov" ] || continue
    if [ "$kind" != xpkg ]; then
      err 36 "$cname: coveredBy is for a Crossplane package (kind: xpkg) only; a container image's chart test runs the chart itself"
      continue
    fi
    case "$cov" in
      images/*#*) ;;
      *) err 36 "$cname: coveredBy must be images/<image>#<chart entry>, got $cov"; continue ;;
    esac
    cimg=${cov%%#*} centry=${cov#*#}
    if [ ! -f "$root/$cimg/image.yaml" ]; then
      err 36 "$cname: coveredBy names $cimg, which has no image.yaml"
      continue
    fi
    pre=$("$(dirname "$0")/yaml-to-json.sh" "$root/$cimg/image.yaml" 2>/dev/null |
      jq -r --arg e "$centry" '(.charts // [])[] | select(.name == $e) | .preInstall // "-"' 2>/dev/null || true)
    if [ -z "$pre" ]; then
      err 36 "$cname: coveredBy names $cimg's chart entry $centry, which it does not declare"
      continue
    fi
    files=()
    if [ "$pre" != - ] && [ -f "$root/$cimg/$pre" ]; then
      files+=("$root/$cimg/$pre")
      # One exec of a script in this repository: $(dirname "$0")/<path>.
      # shellcheck disable=SC2016 # the literal text of the script's exec line
      next=$(sed -n 's#^exec "$(dirname "$0")/\([^"]*\)".*#\1#p' "$root/$cimg/$pre" | head -n 1)
      [ -z "$next" ] || [ ! -f "$root/$cimg/$(dirname "$pre")/$next" ] || files+=("$root/$cimg/$(dirname "$pre")/$next")
    fi
    if [ "${#files[@]}" -eq 0 ] || ! grep -qw -- "$name" "${files[@]}"; then
      err 36 "$cname: coveredBy names $cimg#$centry, whose preInstall does not install $name (it never names it)"
    fi
  done < <(printf '%s' "$charts" | jq -r '.[] | select(.coveredBy != null) | [(.name // "?"), (.coveredBy | tostring)] | @tsv')
  charts=$(printf '%s' "$charts" | jq -c '[.[] | select(.coveredBy == null)]')
  while IFS= read -r msg; do
    [ -n "$msg" ] && err 36 "$msg"
  done < <(printf '%s' "$charts" | jq -r '
    def path_ok: type == "string" and test("^[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)*$");
    ([.[] | .name // ""] | group_by(.)[] | select(length > 1) | "the chart name \(.[0]) is declared twice"),
    (.[] | (.name // "") as $n |
      (if ($n | test("^[a-z0-9][a-z0-9-]*$") | not) then "a chart needs a name, a lowercase slug, got \"\($n)\"" else empty end),
      ((([.chart, .source, .local] | map(select(. != null)) | length)) as $forms |
       if $forms != 1 then "\($n): give exactly one of chart (oci:// or https://), source (a path in the pinned upstream source) or local (a chart directory in this repository)" else empty end),
      (if .chart != null and ((.chart | test("^(oci|https)://\\S+$")) | not) then "\($n): chart must be an oci:// or https:// address, got \(.chart)" else empty end),
      (if (.chart // "" | startswith("https://")) and ((.repoChart // "") == "") then "\($n): an https:// chart repository needs repoChart, the chart name in it" else empty end),
      (if .source != null and (((.source | test("^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$")) | not) or ((.source | split("/") | index("..")) != null)) then "\($n): source must be a relative path inside the upstream source, got \(.source)" else empty end),
      (if .local != null and (((.local | test("^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$")) | not) or ((.local | split("/") | index("..")) != null)) then "\($n): local must be a relative path inside this repository, with no .., got \(.local)" else empty end),
      (if .local != null and .digest != null then "\($n): a local chart is the one in this commit and has no published archive, so it takes no digest" else empty end),
      (if (.version // "" | tostring) == "" then "\($n): version, the chart version, is required" else empty end),
      (if .chart != null and ((.digest // "" | test("^sha256:[a-f0-9]{64}$")) | not) then "\($n): a remote chart is pinned by digest (sha256:<64 hex>), got \(.digest // "nothing")" else empty end),
      (if (.image | type) != "object" then "\($n): image names the values paths that set the image under test (repository and tag, or reference)"
       elif ((.image.repository // .image.reference) | path_ok | not) then "\($n): image needs repository (and tag) or reference, each a values path like server.image.repository"
       elif (.image.tag != null and (.image.tag | path_ok | not)) then "\($n): image.tag must be a values path, got \(.image.tag)"
       else empty end),
      (if .helmTest != null and (.helmTest | type) != "boolean" then "\($n): helmTest is true or false, got \(.helmTest)" else empty end),
      (if .preInstall != null and ((.preInstall | type) != "string" or .preInstall == "") then "\($n): preInstall, when set, is a script in the image directory, run before the chart is installed" else empty end),
      (if .openshiftValues != null and ((.openshiftValues | type) != "string" or .openshiftValues == "") then "\($n): openshiftValues, when set, is a values file in the image directory, added only on OpenShift" else empty end),
      (if .cleanup != null and ((.cleanup | type) != "string" or .cleanup == "") then "\($n): cleanup, when set, is a script in the image directory, run after the chart is uninstalled, for what preInstall made outside the namespace" else empty end),
      (if .upgradeFrom != null and ((.upgradeFrom | tostring) == "") then "\($n): upgradeFrom, when set, is the chart version to upgrade from" else empty end),
      (if .upgradeFrom != null and (.chart != null or .local != null) and ((.upgradeFromDigest // "" | test("^sha256:[a-f0-9]{64}$")) | not) then "\($n): upgradeFrom needs upgradeFromDigest, the digest of that chart version (sha256:<64 hex>)" else empty end),
      (if .upgradeFromChart != null and .local == null then "\($n): upgradeFromChart is for a local chart (one the factory writes); a remote chart upgrades from its own address" else empty end),
      (if .upgradeFrom != null and .local != null and ((.upgradeFromChart // "" | test("^oci://ghcr\\.io/stakater/hardened/charts/[a-z0-9][a-z0-9-]*$")) | not) then "\($n): a local chart upgrades from its own published version: upgradeFromChart is its address, oci://ghcr.io/stakater/hardened/charts/<name>, got \(.upgradeFromChart // "nothing")" else empty end),
      (if .upgradeData != null and ((.upgradeData | type) != "string" or .upgradeData == "") then "\($n): upgradeData, when set, is a script in the image directory, run with write before the upgrade and check after it" else empty end),
      (if .upgradeData != null and .upgradeFrom == null then "\($n): upgradeData needs upgradeFrom: there is no upgrade to write data before" else empty end),
      (if (.image | type) == "object" and .image.registry != null and (.image.registry | path_ok | not) then "\($n): image.registry must be a values path, got \(.image.registry)" else empty end),
      (if .testPod != null and ((.testPod | type) != "string" or .testPod == "") then "\($n): testPod, when set, names the pod the functional test talks to, or a label selector matching it ({release} is the release name)" else empty end))')
  while IFS=$'\t' read -r cname cfield cpath; do
    [ -n "$cpath" ] || continue
    case "$cpath" in /* | *..*) err 36 "$cname: $cfield must be a file in the image's directory, got $cpath"; continue ;; esac
    [ -f "$DIR/$cpath" ] || { err 36 "$cname: the $cfield file $cpath is not in $DIR"; continue; }
    # A preInstall, cleanup or upgradeData script is executed, so it must be executable.
    if [ "$cfield" != values ] && [ "$cfield" != openshiftValues ] && [ ! -x "$DIR/$cpath" ]; then
      err 36 "$cname: the $cfield script $cpath is not executable"
    fi
  done < <(printf '%s' "$charts" | jq -r '.[] | (.name // "?") as $n |
    (if .values != null then [$n, "values", .values] | @tsv else empty end),
    (if .preInstall != null then [$n, "preInstall", .preInstall] | @tsv else empty end),
    (if .openshiftValues != null then [$n, "openshiftValues", .openshiftValues] | @tsv else empty end),
    (if .cleanup != null then [$n, "cleanup", .cleanup] | @tsv else empty end),
    (if (.upgradeData | type) == "string" and .upgradeData != "" then [$n, "upgradeData", .upgradeData] | @tsv else empty end)')
  # A local chart's earlier version is one the factory published: its digest
  # must be on approved/charts.yaml (APPROVED_CHARTS), as any digest a
  # product may use (ADR-011).
  while IFS=$'\t' read -r cname cref; do
    [ -n "$cref" ] || continue
    APPROVED_CHARTS="${APPROVED_CHARTS:-$(dirname "$0")/../approved/charts.yaml}" "$(dirname "$0")/approved.sh" check "$cref" >/dev/null 2>&1 ||
      err 36 "$cname: upgradeFrom $cref is not on approved/charts.yaml"
  done < <(printf '%s' "$charts" | jq -r '.[] | select(.local != null and .upgradeFrom != null
    and ((.upgradeFromChart // "") | startswith("oci://")) and ((.upgradeFromDigest // "") | test("^sha256:[a-f0-9]{64}$")))
    | [(.name // "?"), ((.upgradeFromChart | ltrimstr("oci://")) + "@" + .upgradeFromDigest)] | @tsv')
fi

# rule 37: the licence policy is data (story Q.1, gate 6). upstream.license is
# in docs/licences.yaml; a 'never' licence fails; an 'ask-first' licence needs
# the owner's sign-off for this image, for this licence, with who, when and the
# version read. A policy that cannot be read fails, never passes.
# The sign-off is in the image's own file, docs/licences/images/<name>.yaml,
# under signoff (story DX.6, SA-10697: one file per image, so two admissions
# never edit the same file). docs/licences.yaml holds only the policy: a
# signoffs key left there fails, so no sign-off is read from the old place.
# LICENCE_SIGNOFFS=<dir> reads the sign-offs from another directory (tests).
POLICY_FILE=${LICENCE_POLICY:-$(dirname "$0")/../docs/licences.yaml}
SIGNOFF_DIR=${LICENCE_SIGNOFFS:-$(dirname "$0")/../docs/licences/images}
POLICY=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$POLICY_FILE") || {
  echo "$DIR: could not read the licence policy $POLICY_FILE (docs/licences.yaml)" >&2
  exit 1
}
pget() { printf '%s' "$POLICY" | jq -r "$1 // \"\""; }
[ "$(printf '%s' "$POLICY" | jq 'has("signoffs")')" = "false" ] ||
  err 37 "docs/licences.yaml has signoffs: each image's sign-off moved to docs/licences/images/<name>.yaml, under signoff (story DX.6); move it there"
group=$(pget ".licences[\"$license\"]")
case "$group" in
  allowed) ;;
  never) err 37 "upstream.license '$license' is 'never' in docs/licences.yaml: not admitted" ;;
  ask-first)
    sofile="$SIGNOFF_DIR/$name.yaml"
    SIGNOFF='{}'
    if [ -f "$sofile" ]; then
      SIGNOFF=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.signoff // {}' <"$sofile") || {
        echo "$DIR: could not read the sign-off file $sofile" >&2
        exit 1
      }
    fi
    sget() { printf '%s' "$SIGNOFF" | jq -r "$1 // \"\""; }
    if [ "$(printf '%s' "$SIGNOFF" | jq 'type == "object" and length > 0')" != "true" ]; then
      err 37 "upstream.license '$license' is 'ask-first': it needs the owner's sign-off for $name in docs/licences/images/$name.yaml (signoff: license, by, date, version)"
    else
      [ "$(sget .license)" = "$license" ] ||
        err 37 "the sign-off for $name is for '$(sget .license)', not upstream.license '$license': a changed licence needs a new sign-off"
      [ -n "$(sget .by)" ] || err 37 "the sign-off for $name must say who signed off (by)"
      [[ "$(sget .date)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || err 37 "the sign-off for $name must have a date (YYYY-MM-DD)"
      [ -n "$(sget .version)" ] || err 37 "the sign-off for $name must name the upstream version the licence was read at (version)"
    fi
    ;;
  *) err 37 "upstream.license '$license' is not in docs/licences.yaml: add it to its group (allowed, ask-first or never), with the reason in docs/licences.md" ;;
esac

# rule 38: a licence choice upstream offers (story Q.2, SA-10506). Some
# upstreams offer several licences, the user's choice (Redis 8: RSALv2, SSPLv1
# or AGPLv3). upstream.licenseChoice.offers lists every licence offered, each
# in docs/licences.yaml; upstream.license is the one we take, and rule 37
# applies to it as to any other. statedIn is the file of the source that offers
# the choice: check-source-licence.sh sets aside an offered 'never' licence
# found there, and only there.
if [ "$(get '.upstream | has("licenseChoice")')" = "true" ]; then
  if [ "$(get '.upstream.licenseChoice.offers | type')" != "array" ] || [ "$(get '.upstream.licenseChoice.offers | length')" -lt 2 ]; then
    err 38 "upstream.licenseChoice.offers must list at least two licences upstream offers, the user's choice"
  else
    [ "$(printf '%s' "$JSON" | jq --arg l "$license" 'any(.upstream.licenseChoice.offers[]; . == $l)')" = "true" ] ||
      err 38 "upstream.license '$license' must be one of upstream.licenseChoice.offers ($(get '.upstream.licenseChoice.offers | join(", ")')): the licence taken is one upstream offers"
    while IFS= read -r offer; do
      [ -n "$(pget ".licences[\"$offer\"]")" ] ||
        err 38 "upstream.licenseChoice offers '$offer', which is not in docs/licences.yaml: add it to its group, with the reason in docs/licences.md"
    done < <(get '.upstream.licenseChoice.offers[]')
  fi
  stated=$(get .upstream.licenseChoice.statedIn)
  case "$stated" in
    "" | /* | ../* | */../* | *..) err 38 "upstream.licenseChoice.statedIn must name the file of the source that offers the choice, relative to the source (e.g. LICENSE.txt), got '$stated'" ;;
  esac
fi

# rule 45: a public image (ADR-002 rev 29). Every factory image is private but
# one a shipped Stakater product installs on customer clusters without registry
# credentials, by the owner's decision for that image, recorded under
# staging.public: the product (one of the image's consumers), the reason, the
# date and who decided. Only for a licence docs/licences.yaml calls 'allowed'.
# A record on an image that is not public is stale and fails too.
if [ "$visibility" = public ]; then
  if [ "$(get '.staging.public | type')" != "object" ]; then
    err 45 "staging.visibility public needs the owner's decision under staging.public (product, reason, decided, by; ADR-002 rev 29)"
  else
    product=$(get .staging.public.product)
    [[ " $(printf '%s' "$JSON" | jq -r '(.consumers // []) | join(" ")') " == *" $product "* ]] && [ -n "$product" ] ||
      err 45 "staging.public.product '$product' must be one of the image's consumers: the product that pulls it without credentials"
    [ -n "$(get .staging.public.reason)" ] || err 45 "staging.public must say why the product pulls it without credentials (reason)"
    [[ "$(get .staging.public.decided)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || err 45 "staging.public must have the date of the decision (decided: YYYY-MM-DD)"
    [ -n "$(get .staging.public.by)" ] || err 45 "staging.public must name who decided (by), the owner"
  fi
  [ "$group" = allowed ] ||
    err 45 "upstream.license '$license' is not 'allowed' in docs/licences.yaml: only an 'allowed' licence may be public (ADR-002 rev 29)"
elif [ "$(get '(.staging // {}) | has("public")')" = "true" ]; then
  err 45 "staging.public is set but the image is not public (staging.visibility '$visibility'): remove the record"
fi

# rule 40: a Python application's dependencies (ADR-003 decision 19, story
# Y.1). Two hashed requirements files in pip/, written by scripts/pip-lock.sh:
# requirements.txt (what is installed) and requirements-build.txt (every
# package needed to build those from source). Each is checked by
# scripts/pip-req-check.sh: --require-hashes, every requirement name==version
# with its sha256 (or an https source archive with exactly one), no index or
# VCS line. Sdists only: build.prefetch names no pip entry (prefetch.sh adds
# the one entry, without a binary filter, so no wheel is fetched). The lock's
# top-level versions are upstream's lock (upstreamLock, checked by
# fetch-source.sh) or ours (requires); what is ours is a kind: lockfile
# deviation naming its files. The lock was resolved in the Python the build
# stage runs (ARG PYTHON_REGISTRY/PYTHON_IMAGE/PYTHON_TAG), and says so.
has_pip=$([ -e "$DIR/pip" ] && echo yes || true)
has_python=$(get '.build | has("python")' | sed 's/false//')
if printf '%s' "$prefetch" | jq -e '[.. | objects | select(.type == "pip")] | length > 0' >/dev/null 2>&1; then
  err 40 "build.prefetch names a pip entry: a Python lock lives in pip/, and prefetch.sh adds its one entry (sdists only, no binary filter; ADR-003 decision 19)"
fi
if [ -n "$has_pip" ] || [ -n "$has_python" ]; then
  [ -n "$has_python" ] || err 40 "pip/ needs build.python in image.yaml (upstreamLock or requires; ADR-003 decision 19)"
  for f in requirements.txt requirements-build.txt; do
    if [ ! -f "$DIR/pip/$f" ]; then
      err 40 "pip/$f is missing: a Python image needs both requirements files; run scripts/pip-lock.sh $DIR"
    elif ! out=$("$(dirname "$0")/pip-req-check.sh" "$DIR/pip/$f" 2>&1); then
      while IFS= read -r l; do err 40 "${l#"$DIR/"}"; done <<<"$out"
    fi
  done
  up=$(get .build.python.upstreamLock)
  nreq=$(get '(.build.python.requires // []) | length')
  if [ -n "$up" ] && [ "$nreq" != 0 ]; then
    err 40 "build.python.upstreamLock and build.python.requires exclude each other: the versions are upstream's lock or ours"
  elif [ -z "$up" ] && [ "$nreq" = 0 ]; then
    err 40 "build.python needs upstreamLock (upstream's hashed lock, a path in the source) or requires (the top-level name==version list we lock)"
  fi
  bad=$(get '(.build.python.requires // [])[] | select(type != "string" or (test("^[A-Za-z0-9][A-Za-z0-9._-]*(\\[[A-Za-z0-9._,-]+\\])?==[A-Za-z0-9][A-Za-z0-9.+!_-]*$") | not))')
  [ -z "$bad" ] || err 40 "build.python.requires must be name==version, each: $(echo "$bad" | tr '\n' ' ')"
  nrep=$(get '(.build.python.replace // []) | length')
  if [ "$nrep" != 0 ]; then
    [ -n "$up" ] || err 40 "build.python.replace changes upstream's lock, so it needs build.python.upstreamLock"
    bad=$(get '(.build.python.replace // [])[] | select((.package // "") == "" or (.reason // "") == "" or ((.requirement // "") | test("^[A-Za-z0-9][A-Za-z0-9._-]* @ https://[^[:space:]]+ --hash=sha256:[a-f0-9]{64}$") | not)) | .package // "?"')
    [ -z "$bad" ] || err 40 "build.python.replace $(echo "$bad" | tr '\n' ' ')needs package, reason, and requirement '<package> @ https://<source archive> --hash=sha256:<64 hex>' (a sdist that cannot be used, ADR-003 decision 19)"
  fi
  # A replaced package's sdist is not usable: neither lock may pin it by
  # version (the build lock too, where it is a build dependency).
  while IFS= read -r rp; do
    [ -n "$rp" ] || continue
    for f in requirements.txt requirements-build.txt; do
      [ -f "$DIR/pip/$f" ] || continue
      if awk -v p="$rp" 'function norm(s) { s = tolower(s); gsub(/[-_.]+/, "-", s); return s }
        /^[A-Za-z0-9]/ { n = $0; sub(/[^A-Za-z0-9._-].*$/, "", n); rest = substr($0, length(n) + 1)
          if (norm(n) == norm(p) && rest ~ /^[[:space:]]*(\[[^]]*\])?[[:space:]]*==/) found = 1 }
        END { exit !found }' "$DIR/pip/$f"; then
        err 40 "pip/$f pins $rp by version, but build.python.replace takes it from its source archive: run scripts/pip-lock.sh $DIR"
      fi
    done
  done < <(get '(.build.python.replace // [])[] | .package // empty')
  venv=$(get .build.python.venv)
  [[ "$venv" =~ ^/opt/[a-z0-9][a-z0-9-]*/venv$ ]] || err 40 "build.python.venv must be /opt/<name>/venv, where the application is installed, got '$venv'"
  # Which files are ours: the build lock always; the runtime lock unless it
  # is upstream's own, unchanged.
  ours="pip/requirements-build.txt"
  { [ -n "$up" ] && [ "$nrep" = 0 ]; } || ours="pip/requirements.txt $ours"
  for f in $ours; do
    [ "$(printf '%s' "$JSON" | jq --arg f "$f" 'any((.deviations // [])[]; .kind == "lockfile" and any((.files // [])[]; . == $f))')" = true ] ||
      err 40 "$f is a lock of our own: it needs a kind: lockfile deviation that lists it under files, with the reason (ADR-003 decision 10 a, 19)"
  done
  pyref="$(sed -n 's/^ARG PYTHON_REGISTRY=//p' "$CF" | head -n 1)/$(sed -n 's/^ARG PYTHON_IMAGE=//p' "$CF" | head -n 1):$(sed -n 's/^ARG PYTHON_TAG=//p' "$CF" | head -n 1)"
  if ! [[ "$pyref" =~ ^[^/[:space:]]+/[^:[:space:]]+:[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]]; then
    err 40 "the Containerfile must name the build stage's Python, pinned by digest: ARG PYTHON_REGISTRY, PYTHON_IMAGE and PYTHON_TAG=tag@sha256:<digest>, got '$pyref'"
  else
    for f in requirements.txt requirements-build.txt; do
      [ -f "$DIR/pip/$f" ] || continue
      locked=$(sed -n 's/^# python: //p' "$DIR/pip/$f" | head -n 1)
      [ "$locked" = "$pyref" ] ||
        err 40 "pip/$f was resolved in '${locked:-(no '# python:' line)}', but the build stage's Python is $pyref: run scripts/pip-lock.sh $DIR"
    done
  fi
fi

# rule 41: a kind: script deviation (story B.1, SA-10810; ADR-002 rev 26 rule
# 2, ADR-003 rev 18 decision 6). It changes the behaviour of an upstream file
# that is shipped and run as it is (a shell script or similar), never a
# compiled source, a build file or a dependency manifest. It needs the owner
# who decided it and the date (reason says why); the exact files, which the
# patch must touch and nothing else; how a person offers it upstream, and
# upstream's AI policy (forbidden: a person writes the offer, an agent writes
# nothing); and a DEP-3 header in the patch (Description, Author or Origin,
# Forwarded other than not-needed, Bug-Stakater). fetch-source.sh checks the
# files against the source.
today=$(date -u +%Y-%m-%d)
while IFS= read -r dev; do
  [ -n "$dev" ] || continue
  sd() { jq -r "$1 // \"\"" <<<"$dev"; }
  sp=$(sd .patch)
  [ -n "$(sd .owner)" ] || err 41 "script deviation $sp needs owner: the person who decided it (only the owner may)"
  decided=$(sd .decided)
  if ! [[ "$decided" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    err 41 "script deviation $sp needs decided: the date of the owner's decision (YYYY-MM-DD), got '$decided'"
  elif [[ "$decided" > "$today" ]]; then
    err 41 "script deviation $sp: decided $decided is in the future"
  fi
  named=$(jq -r 'if (.files | type) == "array" then .files[] | select(type == "string") else empty end' <<<"$dev" | LC_ALL=C sort -u)
  [ -n "$named" ] || err 41 "script deviation $sp needs files: the exact paths, relative to the source, its patch changes"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    why=$(script_file_problem "$f")
    [ -z "$why" ] || err 41 "script deviation $sp names $f, $why: a script deviation may change only a file that is not compiled"
  done <<<"$named"
  [ -n "$(sd .offer.by)" ] && [ -n "$(sd .offer.where)" ] ||
    err 41 "script deviation $sp needs offer.by (who offers it upstream: a person) and offer.where (the upstream project or issue tracker)"
  case "$(sd .offer.aiPolicy)" in
    allowed | forbidden) ;;
    *) err 41 "script deviation $sp needs offer.aiPolicy: allowed or forbidden, as upstream's contributing policy says (forbidden: a person writes the offer)" ;;
  esac
  pf="$DIR/$sp"
  [ -f "$pf" ] || continue # rule 12 reports it
  header=$(awk '/^(diff --git |--- |Index: )/ { exit } { print }' "$pf")
  for field in 'Description|Subject' 'Author|From|Origin' 'Bug-Stakater'; do
    grep -Eq "^($field): [^[:space:]]" <<<"$header" ||
      err 41 "$sp needs a DEP-3 header before the diff, with $field: Description, Author (or Origin), Forwarded and Bug-Stakater (the ticket that drops it)"
  done
  fwd=$(sed -n 's/^Forwarded: *//p' <<<"$header" | head -n 1)
  case "$fwd" in
    "") err 41 "$sp needs a DEP-3 Forwarded: field: no until a person offers it upstream, then the URL" ;;
    not-needed) err 41 "$sp: Forwarded: not-needed, but a script deviation is always offered upstream" ;;
  esac
  touched=$(sed -n 's|^diff --git a/\(.*\) b/.*|\1|p' "$pf" | LC_ALL=C sort -u)
  [ "$touched" = "$named" ] ||
    err 41 "$sp touches [$(echo "$touched" | paste -sd, -)], but its deviation names [$(echo "$named" | paste -sd, -)]: they must be the same files"
  ! grep -Eq '^(new file mode|deleted file mode|rename from|copy from|old mode) ' "$pf" ||
    err 41 "$sp adds, deletes, renames or changes the mode of a file: a script deviation only changes files that exist"
done < <(printf '%s' "$JSON" | jq -c '(.deviations // [])[] | select(.kind == "script")')

# rule 42: an upstream's signed source archive as the main source, and the
# main source's own purl and CPE (ADR-003 decision 20, ADR-008 rev 6; story
# L.4). upstream.sourceDist names the archive (the release asset of
# upstream.version), the committed key and its fingerprint, the lock inside
# the archive, and the files the archive may add or change, each with a
# reason. scripts/check-source-dist.sh checks the archive itself, before the
# build; the build checks the signature again, offline, with gpgv.
SDJ=$(printf '%s' "$JSON" | jq -c '.upstream.sourceDist // empty')
if [ -n "$SDJ" ]; then
  sdg() { printf '%s' "$SDJ" | jq -r "$1 // \"\""; }
  for f in file key fingerprint lock; do
    [ -n "$(sdg ".$f")" ] || err 42 "upstream.sourceDist needs $f"
  done
  [ -z "$sdfile" ] || [[ "$sdfile" == *"$version"* ]] ||
    err 42 "upstream.sourceDist.file '$sdfile' is not the release asset of upstream.version $version (its name must carry the version)"
  [[ "$(sdg .fingerprint)" =~ ^[0-9A-F]{40}$ ]] ||
    err 42 "upstream.sourceDist.fingerprint must be the signing key's 40 hex digits (upper case), got '$(sdg .fingerprint)'"
  sdkey=$(sdg .key)
  [ -z "$sdkey" ] || [ -s "$DIR/$sdkey" ] || err 42 "upstream.sourceDist.key $sdkey is not committed in $DIR"
  printf '%s' "$SDJ" | jq -e '(.generated | type) == "array" and (.generated | length) > 0' >/dev/null ||
    err 42 "upstream.sourceDist.generated must list the files the archive adds or changes (at least its lock), each with path and reason"
  while IFS=$'\t' read -r gp gr; do
    [ -n "$gp" ] || err 42 "an upstream.sourceDist.generated entry has no path"
    [ -n "$gr" ] || err 42 "upstream.sourceDist.generated '$gp' needs a reason: why the archive may add or change it"
    case "/$gp/" in
      //* | */../* | */deps/*) err 42 "upstream.sourceDist.generated '$gp' must be a path relative to the archive, outside deps/" ;;
    esac
  done < <(printf '%s' "$SDJ" | jq -r '(.generated // [])[] | [.path // "", .reason // ""] | @tsv')
  printf '%s' "$prefetch" | jq -e '. == []' >/dev/null 2>&1 ||
    err 42 "an image with upstream.sourceDist has build.prefetch '[]': its dependencies are in the archive, checked by check-source-dist.sh"
  if [ ! -f "$GLOCK" ]; then
    err 42 "upstream.sourceDist needs artifacts.lock.yaml with $sdfile and $sdfile.asc"
  elif [ -n "${GJSON:-}" ] && [ -n "$sdfile" ]; then
    for f in "$sdfile" "$sdfile.asc"; do
      [ "$(printf '%s' "$GJSON" | jq --arg f "$f" '[.artifacts[]? | select(.filename == $f)] | length')" = 1 ] ||
        err 42 "artifacts.lock.yaml must list $f once (upstream.sourceDist's archive and its signature)"
    done
  fi
  [ -z "$sdfile" ] || awk '{ if (sub(/\\[[:space:]]*$/, "")) { buf = buf $0 " "; next } print buf $0; buf = "" }' "$CF" |
    grep -E "(^|[[:space:]])gpgv[[:space:]]" | grep -F "$sdfile.asc" | grep -qF "$sdfile " ||
    err 42 "the Containerfile must check $sdfile.asc with gpgv against the committed key before unpacking $sdfile"
fi
# build.sourcesSbom.vendorInfo: the vendor.info files (upstream's own record of
# code it vendors) the build compiles in, each a path in the source; each is
# an entry of the compiled-in sources list (ADR-008 rev 6 (b)).
if [ "$(get '.build.sourcesSbom.vendorInfo | type')" != null ]; then
  if ! printf '%s' "$JSON" | jq -e '.build.sourcesSbom.vendorInfo | type == "array" and length > 0 and all(type == "string")' >/dev/null; then
    err 42 "build.sourcesSbom.vendorInfo must list the vendor.info files the build compiles in, as paths in the source"
  else
    while IFS= read -r vi; do
      [[ "$vi" =~ ^([^/.][^/]*/)*vendor\.info$ ]] && [[ "/$vi/" != */../* ]] ||
        err 42 "build.sourcesSbom.vendorInfo '$vi' must be a relative path in the source ending in vendor.info"
    done < <(get '.build.sourcesSbom.vendorInfo[]')
  fi
fi
# upstream.purl and upstream.cpe: the main source as an entry of the
# compiled-in sources list, at the pinned version (scripts/sources-sbom.sh).
while read -r ref ref_v; do
  [ -n "$ref_v" ] || continue
  if [ "$ref" = purl ]; then
    [[ "$ref_v" =~ ^pkg:[a-z]+/[^@[:space:]]+@[^@[:space:]]+$ ]] || {
      err 42 "upstream.purl must be pkg:<type>/<name>@<version>, got '$ref_v'"
      continue
    }
    ref_at=${ref_v##*@}
    ref_at=${ref_at%%[?#]*}
  else
    [[ "$ref_v" =~ ^cpe:2\.3:a:[^:]+:[^:]+:[^:]+(:[^:]+){7}$ ]] || {
      err 42 "upstream.cpe must be cpe:2.3:a:<vendor>:<product>:<version>:..., got '$ref_v'"
      continue
    }
    ref_at=$(printf '%s' "$ref_v" | sed 's/\\:/_/g' | cut -d: -f6)
  fi
  want=$(printf '%s' "$version" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
  got=$(printf '%s' "$ref_at" | tr -cs 0-9 ' ' | sed 's/^ *//; s/ *$//')
  [ -n "$want" ] && [ "$got" = "$want" ] || err 42 "upstream.$ref '$ref_v' is not at upstream.version $version"
done < <(printf '%s' "$JSON" | jq -r '(.upstream.purl // empty | "purl \(.)"), ([.upstream.cpe // empty] | flatten[] | "cpe \(.)")')

# rule 44: test.cluster (story P.2l, ADR-007 rev 8 rule 5): namespaced, scoped
# or serial, serial with a reason, and never less careful than what the test
# does (scripts/test-scope.sh derives it).
cluster=$(get '.test.cluster')
if [ -n "$cluster" ]; then
  case "$cluster" in
    namespaced | scoped | serial)
      [ "$cluster" != serial ] || [ -n "$(get '.test.clusterReason')" ] ||
        err 44 "test.cluster: serial needs test.clusterReason: what the test touches that no other test may touch at the same time"
      scope_err=$(TEST_SCOPE_JSON="$JSON" "$(dirname "$0")/test-scope.sh" "$DIR" 2>&1 >/dev/null) ||
        err 44 "${scope_err#test-scope: }"
      ;;
    *) err 44 "test.cluster must be namespaced, scoped or serial, not '$cluster'" ;;
  esac
fi

[ "$errors" -eq 0 ] || exit 1
echo "$DIR: ok"
