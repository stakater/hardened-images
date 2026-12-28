#!/usr/bin/env bash
# Our image against upstream's published image of the same version (story T.2,
# Jira SA-10157):
#   scripts/check-parity.sh <image-ref> images/<name>
#   scripts/check-parity.sh --compare <directory>
#
# A chart written for upstream's image calls what that image provides: its
# entrypoint, its command, its binaries and scripts by path, and it may set a
# user. Where ours differs, the chart breaks on our image (SA-10156: the
# openbao chart runs /usr/local/bin/docker-entrypoint.sh, which our image did
# not have). Compared:
#   - Entrypoint and Cmd; the Entrypoint's program by name (/bin/app and app
#     are the same; whether upstream's path exists in ours is checked below);
#   - the default user, as a number (a name is looked up in the image's
#     /etc/passwd; none means root, 0);
#   - every path upstream provides that a chart may call, and ours lacks:
#     everything in /usr/local/bin and /usr/local/sbin, the executables at the
#     top of the filesystem, the programs its Entrypoint and Cmd name, and in
#     /bin, /sbin, /usr/bin and /usr/sbin the files named like one of those
#     (the project's own binaries, not every distribution tool). A path counts
#     as present in ours through a directory link (/bin -> usr/bin in UBI).
# Each difference must be recorded in image.yaml under parity, with a reason:
#   parity:
#     - difference: entrypoint        # or cmd, user, or an absolute path
#       reason: ...
# An unrecorded difference fails, and so does a record of a difference that
# is no longer there. One difference needs no record: our user 1001. It is the
# factory's rule (a numeric user that is not root, in group 0, so the image
# also runs under OpenShift's arbitrary UID), and a pod's runAsUser overrides
# it.
#
# image.yaml's upstream.image names upstream's image, with {version} for the
# number in upstream.version, so a version bump moves both; upstream.noImage
# says why there is none. It is read by tag, and the digest compared with is
# printed: nothing of it is built in or shipped. If the registry does not know
# the tag yet (upstream released the version, its image is not out: SA-10738),
# it is compared with upstream's newest earlier patch of the same major.minor
# line, on a WARN line that names both versions; test-result.sh then records
# the result as WARNED. Never another minor line, and never when the registry
# cannot be read for any other reason.
#
# Both images are read without running them: ours from the container engine
# (or the registry, if the engine does not have it), upstream's with crane
# (CRANE_IMAGE, tools.env). Upstream's is read from our mirror's copy of the
# digest its tag names (scripts/mirror-upstream.sh, story T.4) when there is
# one, else from upstream's registry; a '--- parity: upstream's image read
# from' line says which, and a copy with another digest fails. A registry that
# rate-limits (public.ecr.aws: "TOOMANYREQUESTS: Data limit exceeded", or an
# HTTP 429: SA-10785) is waited out, a read at a time, with the pauses in
# PARITY_BACKOFF (seconds, default "30 60 120 240": 7.5 minutes in all for the
# run); after the last one it fails and says so. Any other error is not waited
# on. --compare runs the comparison alone on a directory
# holding ours/ and upstream/ (each config.json, files.txt as `tar -tv` lists
# it, passwd if the image has one) and image.json (image.yaml as JSON).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

usage() {
  echo "usage: check-parity.sh <image-ref> images/<name> | --compare <directory>" >&2
  exit 2
}

# entries: a `tar -tv` listing (GNU or BSD tar) on stdin, as
# "<type> <x or -> <path> [<link target>]": type f, d or l. Paths are relative.
# shortcut: a path with a space in it is read wrong; none of the places
# compared holds one. Upgrade to a JSON listing if one ever does.
entries() {
  awk '{
    line = $0; target = ""; t = substr($1, 1, 1)
    if ((i = index(line, " -> ")) > 0) { target = substr(line, i + 4); line = substr(line, 1, i - 1) }
    else if ((i = index(line, " link to ")) > 0) { line = substr(line, 1, i - 1); t = "-" }
    n = split(line, f, " "); p = f[n]
    # "./x" (GNU tar), "x", or "/x" (the layer ko writes lists absolute paths)
    sub(/^\.\//, "", p); sub(/^\//, "", p); sub(/\/$/, "", p)
    if (p == "" || p == ".") next
    type = (t == "d") ? "d" : (t == "l") ? "l" : "f"
    print type, (f[1] ~ /x/ ? "x" : "-"), p, target
  }'
}

# uid <config.json> <passwd or "">: the default user as a number
uid() {
  local user name
  user=$(jq -r '.User // ""' "$1")
  name=${user%%:*}
  if [ -z "$name" ]; then
    echo 0
  elif [[ "$name" =~ ^[0-9]+$ ]]; then
    echo "$name"
  elif [ -n "$2" ] && [ -f "$2" ] && awk -F: -v n="$name" '$1 == n { print $3; found = 1; exit } END { exit !found }' "$2"; then
    :
  else
    echo "unknown ($name, not in /etc/passwd)"
  fi
}

compare() {
  local dir=$1 failures=0 recorded seen="" id up ours reason
  for f in ours/config.json ours/files.txt upstream/config.json upstream/files.txt image.json; do
    [ -s "$dir/$f" ] || {
      echo "check-parity: $dir/$f is missing or empty" >&2
      exit 1
    }
  done
  recorded=$(jq -c '[(.parity // [])[] | {key: .difference, value: (.reason // "")}] | from_entries' "$dir/image.json")
  # A record with no reason is no record.
  for id in $(jq -r 'to_entries[] | select(.value | test("^\\s*$")) | .key' <<<"$recorded"); do
    failures=$((failures + 1))
    echo "FAIL - parity: the recorded difference '$id' has no reason"
  done

  differ() { # <id> <what upstream has> <what ours has>
    seen="$seen $1 "
    reason=$(jq -r --arg id "$1" '.[$id] // ""' <<<"$recorded")
    if [ -n "$reason" ]; then
      echo "ok   - parity: $1 differs from upstream's (upstream $2, ours $3), recorded: $(printf '%s' "$reason" | tr -s ' \n' ' ' | cut -c1-160)"
    else
      failures=$((failures + 1))
      echo "FAIL - parity: $1 differs from upstream's (upstream $2, ours $3); fix it, or record it in image.yaml under parity with a reason"
    fi
  }

  local by_name='if length > 0 then .[0] |= sub(".*/"; "") else . end'
  for key in Entrypoint Cmd; do
    id=$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')
    up=$(jq -c ".$key // []" "$dir/upstream/config.json")
    ours=$(jq -c ".$key // []" "$dir/ours/config.json")
    if [ "$up" = "$ours" ]; then
      echo "ok   - parity: $id as upstream's ($up)"
    elif [ "$id" = entrypoint ] && [ "$(jq -c "$by_name" <<<"$up")" = "$(jq -c "$by_name" <<<"$ours")" ]; then
      echo "ok   - parity: entrypoint runs the same program as upstream's (upstream $up, ours $ours)"
    else
      differ "$id" "$up" "$ours"
    fi
  done

  up=$(uid "$dir/upstream/config.json" "$dir/upstream/passwd")
  ours=$(uid "$dir/ours/config.json" "$dir/ours/passwd")
  case "$up$ours" in
    *unknown*)
      seen="$seen user "
      failures=$((failures + 1))
      echo "FAIL - parity: cannot tell the user as a number (upstream $up, ours $ours)"
      ;;
    *)
      if [ "$up" = "$ours" ]; then
        echo "ok   - parity: user as upstream's ($up)"
      elif [ "$ours" = 1001 ]; then
        echo "ok   - parity: user 1001, the factory's rule (upstream $up)"
      else
        differ user "$up" "$ours"
      fi
      ;;
  esac

  # The programs Entrypoint and Cmd start: the first word, or every absolute
  # path among the words; a bare name is found on upstream's PATH.
  local up_entries ours_entries programs path_dirs
  up_entries=$(entries <"$dir/upstream/files.txt")
  ours_entries=$(entries <"$dir/ours/files.txt")
  path_dirs=$(jq -r '(.Env // [])[] | select(startswith("PATH=")) | sub("^PATH="; "")' "$dir/upstream/config.json" | head -n 1)
  programs=$(for side in upstream ours; do
    jq -r '((.Entrypoint // []) + (.Cmd // [])) as $w | ($w[0] // empty), ($w[] | select(startswith("/")))' "$dir/$side/config.json"
  done | sort -u)
  # Upstream's paths a chart may call, then which of them ours lacks.
  missing=$(
    {
      echo "PATH ${path_dirs:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
      echo "name $(jq -r '.name // ""' "$dir/image.json")"
      printf '%s\n' "$programs" | sed '/^$/d; s/^/program /'
      printf '%s\n' "$up_entries" | sed 's/^/up /'
      printf '%s\n' "$ours_entries" | sed 's/^/ours /'
    } | awk '
      function base(p) { sub(/.*\//, "", p); return p }
      function norm(p,   n, i, out, part, k) {
        n = split(p, part, "/"); k = 0
        for (i = 1; i <= n; i++) {
          if (part[i] == "" || part[i] == ".") continue
          if (part[i] == "..") { if (k > 0) k--; continue }
          out[++k] = part[i]
        }
        p = ""
        for (i = 1; i <= k; i++) p = p (i > 1 ? "/" : "") out[i]
        return p
      }
      # resolve(p): p in ours with every link followed, or "" if it is not there
      function resolve(p,   hops, n, i, part, pre, rest, t, changed) {
        p = norm(p)
        for (hops = 0; hops < 20; hops++) {
          n = split(p, part, "/"); pre = ""; changed = 0
          for (i = 1; i <= n; i++) {
            pre = pre (i > 1 ? "/" : "") part[i]
            # A directory the listing leaves out is a plain directory.
            if (!(pre in otype)) { if (i == n) return ""; continue }
            if (otype[pre] == "l") {
              t = otarget[pre]
              rest = substr(p, length(pre) + 2)
              if (t ~ /^\//) t = substr(t, 2); else t = (pre ~ /\//) ? substr(pre, 1, length(pre) - length(base(pre))) t : t
              p = norm(t (rest == "" ? "" : "/" rest)); changed = 1; break
            }
          }
          if (!changed) return p
        }
        return ""
      }
      $1 == "PATH" { npath = split($2, pathdir, ":"); next }
      $1 == "program" { prog[++nprog] = $2; next }
      $1 == "name" { if ($2 != "") names[$2] = 1; next }
      $1 == "up" { utype[$4] = $2; uexec[$4] = $3; order[++nu] = $4; next }
      $1 == "ours" { otype[$4] = $2; otarget[$4] = $5; next }
      END {
        for (i = 1; i <= nprog; i++) {
          p = prog[i]
          if (p !~ /^\//) {
            for (j = 1; j <= npath; j++) { c = norm(pathdir[j] "/" p); if (c in utype) { p = "/" c; break } }
          }
          # Only programs: a configuration file named on the command line is not one.
          if (p ~ /^\//) { p = norm(p); if (uexec[p] == "x" || utype[p] == "l") want[p] = 1 }
          names[base(p)] = 1
        }
        for (i = 1; i <= nu; i++) {
          p = order[i]
          if (utype[p] == "d") continue
          if (p ~ /^usr\/local\/s?bin\/[^\/]+$/) { want[p] = 1; names[base(p)] = 1 }
          if (p !~ /\// && uexec[p] == "x") { want[p] = 1; names[base(p)] = 1 }
        }
        for (i = 1; i <= nu; i++) {
          p = order[i]
          if (utype[p] != "d" && p ~ /^(usr\/)?s?bin\/[^\/]+$/ && (base(p) in names)) want[p] = 1
        }
        for (p in want) if ((p in utype) && resolve(p) == "") print "/" p
      }' | sort
  )
  for p in $missing; do differ "$p" "has it" "has no such file"; done
  [ -n "$missing" ] || echo "ok   - parity: every binary and script upstream's image provides is at the same path in ours"

  # A record of a difference that is no longer there is stale.
  for id in $(jq -r 'keys[]' <<<"$recorded"); do
    case "$seen" in *" $id "*) ;; *)
      failures=$((failures + 1))
      echo "FAIL - parity: '$id' is recorded as a difference, but ours is the same as upstream's now: remove the record"
      ;;
    esac
  done
  [ "$failures" -eq 0 ]
}

[ $# -eq 2 ] || usage
if [ "$1" = --compare ]; then
  compare "$2"
  exit
fi

REF=$1
DIR=${2%/}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/ours" "$work/upstream"
"$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" >"$work/image.json" || {
  echo "check-parity: could not read $DIR/image.yaml" >&2
  exit 1
}
UP=$(jq -r '.upstream.image // ""' "$work/image.json")
if [ -z "$UP" ]; then
  why=$(jq -r '.upstream.noImage // ""' "$work/image.json")
  if [ -n "$why" ]; then
    echo "ok   - parity: upstream publishes no image to compare with: $why"
    exit 0
  fi
  echo "FAIL - parity: image.yaml names no upstream image (upstream.image) and does not say why there is none (upstream.noImage)"
  exit 1
fi
TEMPLATE=$UP
VERSION=$(jq -r '.upstream.version | sub("^[^0-9]*"; "")' "$work/image.json")
UP=${TEMPLATE//'{version}'/$VERSION}

# earlier_patch: upstream's newest image of our major.minor line older than
# our patch, as a reference by tag, or nothing. Only for a version that is
# major.minor.patch and a template with {version} in its tag; the rest of the
# tag must match as it is (haproxy:{version}-alpine never compares with a
# plain tag). Fails if the tags cannot be listed.
earlier_patch() {
  local repo=${TEMPLATE%:*} tagt=${TEMPLATE##*:} prefix suffix tags tag mid best=-1
  [[ "$VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 0
  local major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
  case "$tagt" in *'{version}'*) ;; *) return 0 ;; esac
  prefix=${tagt%%'{version}'*}
  suffix=${tagt#*'{version}'}
  tags=$("$ROOT/scripts/list-tags.sh" "$repo") || return 1
  while IFS= read -r tag; do
    [[ "$tag" == "$prefix"* && "$tag" == *"$suffix" ]] || continue
    mid=${tag#"$prefix"}
    mid=${mid%"$suffix"}
    [[ "$mid" =~ ^$major\.$minor\.([0-9]+)$ ]] || continue
    if [ $((10#${BASH_REMATCH[1]})) -lt $((10#$patch)) ] && [ $((10#${BASH_REMATCH[1]})) -gt "$best" ]; then
      best=$((10#${BASH_REMATCH[1]}))
    fi
  done <<<"$tags"
  [ "$best" -lt 0 ] || echo "$repo:$prefix$major.$minor.$best$suffix"
}

# A registry that rate-limits anonymous reads (SA-10785: public.ecr.aws
# answered "TOOMANYREQUESTS: Data limit exceeded" to most image jobs of a pull
# request that rebuilt every image) answers again a few minutes later. Only
# such an answer is waited out, with the pauses of PARITY_BACKOFF, shared by
# every read of the run; any other error is not. The patterns are what crane
# prints: the registry's error code (TOOMANYREQUESTS; Docker Hub's reads
# "toomanyrequests: You have reached your pull rate limit"), or the HTTP
# status when it sends none. Matched ignoring case.
RATE_LIMITED='toomanyrequests|status code 429|429 too many requests|rate limit|data limit exceeded'
read -r -a backoff <<<"${PARITY_BACKOFF-30 60 120 240}" || true
next_wait=0 waited=0
# rate_wait <stderr file> <what>: the read failed. If the registry rate-limited
# it and a pause is left, say so, wait, and return 0 (try again); else 1.
rate_wait() {
  grep -Eiq -- "$RATE_LIMITED" "$1" || return 1
  [ "$next_wait" -lt "${#backoff[@]}" ] || return 1
  local s=${backoff[$next_wait]}
  next_wait=$((next_wait + 1))
  echo "parity: the registry rate-limited reading $2; waiting ${s}s before try $((next_wait + 1)) of $((${#backoff[@]} + 1))" >&2
  sleep "$s"
  waited=$((waited + s))
}
# rate_note <stderr file>: ", the registry rate-limited ..." when it did
rate_note() {
  if grep -Eiq -- "$RATE_LIMITED" "$1"; then
    printf ': the registry rate-limited every try, after waiting %ss in all (PARITY_BACKOFF: %s)' "$waited" "${backoff[*]-none}"
  fi
}
# digest_of <ref>: its digest, a rate limit waited out; crane's errors of
# the last try in $work/crane.err
digest_of() {
  while ! crane digest "$1" 2>"$work/crane.err"; do
    rate_wait "$work/crane.err" "$1" || return 1
  done
}

# Upstream's image of our exact version. When the registry answers that the
# tag is unknown (upstream has released the version, its image is not out yet:
# SA-10738, haproxy 3.4.11 a day before Docker Hub had it), compare with
# upstream's newest earlier patch of the same major.minor line, and say so:
# a WARN line, which test-result.sh records under warnedTests. Never another
# minor line; any other failure to read (network, login, a missing
# repository) fails, as before.
if digest_of "$UP" >"$work/digest"; then
  digest=$(cat "$work/digest")
else
  err=$(cat "$work/crane.err")
  case "$err" in
    *MANIFEST_UNKNOWN*) ;;
    *)
      printf '%s\n' "$err" >&2
      echo "FAIL - parity: could not read upstream's image $UP$(rate_note "$work/crane.err")"
      exit 1
      ;;
  esac
  earlier=$(earlier_patch) || {
    echo "FAIL - parity: could not read upstream's image $UP (the registry does not know the tag), and could not list upstream's tags of ${TEMPLATE%:*}"
    exit 1
  }
  [ -n "$earlier" ] || {
    echo "FAIL - parity: could not read upstream's image $UP (the registry does not know the tag), and upstream has no earlier image of the ${VERSION%.*} line to compare with"
    exit 1
  }
  digest_of "$earlier" >"$work/digest" || {
    cat "$work/crane.err" >&2
    echo "FAIL - parity: could not read upstream's image $earlier$(rate_note "$work/crane.err")"
    exit 1
  }
  digest=$(cat "$work/digest")
  echo "WARN - parity: compared with upstream's $earlier, not $VERSION: upstream has not published $VERSION yet ($UP: the registry does not know the tag); compare again once it has"
  UP=$earlier
fi
UP_TAG=$UP
UP=${UP%:*}@$digest

# Where upstream's image is read from (story T.4, SA-10785): our mirror's copy
# of this exact digest (scripts/mirror-upstream.sh), if it has one, else
# upstream's registry. public.ecr.aws limits what one IP address may download
# anonymously, and GitHub's shared runners use that up ("TOOMANYREQUESTS:
# Data limit exceeded"); asking for the digest above downloads no image.
# The copy is read by the digest upstream gave for the tag, and its digest
# must be that one: any other is refused. Either way the source is said.
MIRROR=$(mirror_of "$UP")
SOURCE=$UP
if mirror_digest=$(crane digest "$MIRROR" 2>"$work/mirror.err"); then
  [ "$mirror_digest" = "$digest" ] || {
    echo "FAIL - parity: our mirror's copy $MIRROR has digest $mirror_digest, not upstream's $digest ($UP_TAG): it is not upstream's image; copy it again (scripts/mirror-upstream.sh)"
    exit 1
  }
  SOURCE=$MIRROR
  echo "--- parity: upstream's image read from our mirror $MIRROR, the same digest as upstream's $UP_TAG"
else
  echo "--- parity: upstream's image read from upstream, $UP: no copy in our mirror ($(head -n 1 "$work/mirror.err" | cut -c1-160)); scripts/mirror-upstream.sh makes one"
fi

# read_image <side> <ref>: its config, the listing of its files and its
# /etc/passwd, from the engine if it has the image, else from the registry.
# A download that breaks off (a large image, a network blip) is tried once
# more; a listing from a cut-off archive is never compared: it fails. A rate
# limit is waited out (rate_wait), and does not use up that one more try.
read_image() {
  local side=$1 ref=$2 dir="$work/$1" again=1 cid inspect err="$work/read.err"
  while :; do
    : >"$err"
    if [ "$side" = ours ] && inspect=$("$ENGINE" image inspect "$ref" 2>/dev/null); then
      printf '%s' "$inspect" | jq '.[0].Config' >"$dir/config.json" &&
        cid=$("$ENGINE" create --platform linux/amd64 "$ref") &&
        { "$ENGINE" export "$cid" >"$dir/rootfs.tar"; local rc=$?; "$ENGINE" rm -f "$cid" >/dev/null; [ "$rc" -eq 0 ]; }
    else
      crane config --platform linux/amd64 "$ref" 2>>"$err" | jq -e '.config' >"$dir/config.json" &&
        crane export --platform linux/amd64 "$ref" - 2>>"$err" >"$dir/rootfs.tar"
    fi && tar -tvf "$dir/rootfs.tar" >"$dir/files.txt" 2>/dev/null && break
    cat "$err" >&2
    rate_wait "$err" "$ref ($side)" && continue
    if grep -Eiq -- "$RATE_LIMITED" "$err"; then
      echo "FAIL - parity: could not read the image $ref ($side)$(rate_note "$err")"
      exit 1
    fi
    [ "$again" = 1 ] || {
      echo "FAIL - parity: could not read the image $ref ($side), twice"
      exit 1
    }
    again=0
    echo "parity: reading $ref ($side) broke off; once more" >&2
  done
  tar -xOf "$dir/rootfs.tar" etc/passwd >"$dir/passwd" 2>/dev/null || rm -f "$dir/passwd"
  rm -f "$dir/rootfs.tar"
}
read_image ours "$REF"
read_image upstream "$SOURCE"
echo "--- parity with upstream's image $UP_TAG, $digest"
# PARITY_KEEP=<dir>: keep what was read, for --compare (scripts/check-sweep.sh
# compares an old and a new version of this check on the same read).
[ -z "${PARITY_KEEP:-}" ] || { mkdir -p "$PARITY_KEEP" && cp -R "$work/." "$PARITY_KEEP/"; }
compare "$work"
