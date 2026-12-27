#!/usr/bin/env bash
# An upstream's signed source archive, checked against the pinned commit and
# each bundled dependency against its origin (ADR-003 decision 20, story L.4):
#   scripts/check-source-dist.sh images/<name> <checkout> <generic dir> <work dir> [<evidence dir>]
#
# <checkout> is fetch-source.sh's tree at upstream.commit; <generic dir> is
# Hermeto's hermeto-output/deps/generic, which holds upstream.sourceDist.file
# and its .asc (artifacts.lock.yaml). The archive is unpacked into
# <work dir>/archive, which the licence gate scans next and nothing else uses.
# build-image.sh runs this after the prefetch and before the offline build.
# It fails unless every one of these holds:
#   1. the archive and its signature have the sha256 artifacts.lock.yaml pins;
#   2. the signature verifies with the committed key (upstream.sourceDist.key),
#      and the signer is upstream.sourceDist.fingerprint (gpgv, in the pinned
#      UBI_IMAGE, never a host tool);
#   3. the archive is one directory with no absolute or '..' path;
#   4. every file outside deps/<lock entry>/ is byte-identical to the commit's
#      tree, or matches a declared generated path; and every generated path
#      matches a file of the archive (a stale declaration fails);
#   5. every deps/<name>/ is in the commit's tree or in the lock, and every
#      lock entry has its directory, but hex_core: erlang.mk's own Hex client,
#      used only to download, which the archive does not carry;
#   6. each Hex entry's package, downloaded from repo.hex.pm, has the lock's
#      sha256 (a package that cannot be downloaded fails);
#   7. each lock entry's directory equals what erlang.mk itself makes of it:
#      the archive's own erlang.mk fetches every entry again, from those Hex
#      packages and from each git entry's repository at its commit, with the
#      lock, and applies its autopatch (the Makefile it generates for a rebar
#      package, the include line, the .app.src it rewrites, the mix.exs line).
#      The directories must be byte for byte the same, apart from what
#      upstream's source-dist leaves out (its rsync excludes, named one by
#      one): .git*, test/ and doc/ at any depth, and erlang.mk's sed backup,
#      Makefile.bak.
# The script is networked only to download what it compares against (the Hex
# packages, the git entries, and rebar3 for erlang.mk's autopatch); nothing it
# downloads enters the build. It writes what it compared to
# <evidence dir>/check-source-dist.txt.
#
# Tests: HEX_REPO=<url> (file:// works) takes the Hex packages from there;
# SOURCE_DIST_DEPS=<dir> uses that directory as erlang.mk's result instead of
# running it (check 7 runs in CI, in each image's build, with the network).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

USAGE="usage: check-source-dist.sh images/<name> <checkout> <generic dir> <work dir> [<evidence dir>]"
DIR=${1:?$USAGE}
DIR=${DIR%/}
SRC=${2:?$USAGE}
GEN=${3:?$USAGE}
WORK=${4:?$USAGE}
EV=${5:-}
NAME=$(basename "$DIR")
HEX_REPO=${HEX_REPO:-https://repo.hex.pm}

die() {
  echo "check-source-dist: $NAME: $*" >&2
  exit 1
}
errors=0
err() {
  echo "check-source-dist: $NAME: $*" >&2
  errors=$((errors + 1))
}
REPORT=""
note() { REPORT="$REPORT$*"$'\n'; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.upstream.sourceDist // {}' <"$DIR/image.yaml") ||
  die "could not read $DIR/image.yaml (is $ENGINE running?)"
sd() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }
FILE=$(sd .file) KEY=$(sd .key) FPR=$(sd .fingerprint) LOCKNAME=$(sd .lock)
[ -n "$FILE" ] && [ -n "$KEY" ] && [ -n "$FPR" ] && [ -n "$LOCKNAME" ] ||
  die "upstream.sourceDist needs file, key, fingerprint and lock (check-image rule 42)"
[ -d "$SRC" ] || die "no checkout at $SRC"
[ -s "$DIR/$KEY" ] || die "the key $KEY is not committed in $DIR"

# 1. The sha256 the lock pins.
LJSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/artifacts.lock.yaml") ||
  die "could not read $DIR/artifacts.lock.yaml"
for f in "$FILE" "$FILE.asc"; do
  [ -f "$GEN/$f" ] || die "$f is not in $GEN: was the archive prefetched (artifacts.lock.yaml)?"
  want=$(printf '%s' "$LJSON" | jq -r --arg f "$f" '[.artifacts[]? | select(.filename == $f) | .checksum] | first // ""')
  got="sha256:$(sha256 "$GEN/$f")"
  [ "$got" = "$want" ] || die "$f has $got, but artifacts.lock.yaml pins '${want:-nothing}'"
done
note "ok   - $FILE and $FILE.asc have the sha256 artifacts.lock.yaml pins"

# 2. The signature, with the committed key, by the declared signer.
key_dir=$(cd "$(dirname "$DIR/$KEY")" && pwd)
gen_dir=$(cd "$GEN" && pwd)
# shellcheck disable=SC2016 # $1 and $2 are the container shell's arguments
status=$("$ENGINE" run --rm --network=none -v "$key_dir:/key:ro" -v "$gen_dir:/a:ro" "$UBI_IMAGE" sh -c \
  'gpg --batch --quiet --homedir /tmp --dearmor -o /tmp/k.gpg "/key/$1" && gpgv --status-fd 1 --keyring /tmp/k.gpg "/a/$2.asc" "/a/$2" 2>/dev/null' \
  sh "$(basename "$KEY")" "$FILE") || die "the signature $FILE.asc does not verify with $KEY (gpgv)"
signers=$(printf '%s\n' "$status" | awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print $3; print $NF }')
grep -qxF "$FPR" <<<"$signers" ||
  die "$FILE is signed by $(printf '%s' "$signers" | paste -sd' ' -), not by the declared $FPR"
note "ok   - $FILE.asc verifies with $KEY, signed by $FPR"

# 3. Unpack: one top directory, no absolute or '..' path.
rm -rf "$WORK/archive" && mkdir -p "$WORK/archive"
entries=$(tar -tJf "$GEN/$FILE") || die "$FILE is not an xz tar archive"
! grep -qE '^/|(^|/)\.\.(/|$)' <<<"$entries" || die "$FILE has an absolute or '..' path"
[ "$(cut -d/ -f1 <<<"$entries" | sort -u | wc -l | tr -d ' ')" = 1 ] || die "$FILE does not hold exactly one top directory"
tar -xJf "$GEN/$FILE" -C "$WORK/archive" --strip-components 1
A="$WORK/archive"
[ -f "$A/$LOCKNAME" ] || die "the archive has no $LOCKNAME (upstream.sourceDist.lock)"

# The lock: name, method, version or repository, commit, checksum, Hex package.
lock_tsv=$(awk '
  $1 ~ /^dep_[a-z0-9_]+$/ && $2 == ":=" && ($3 == "hex" || $3 == "git") { n = substr($1, 5); m[n] = $3; a[n] = $4; p[n] = ($5 == "" ? n : $5); order[++k] = n }
  $1 ~ /^dep_[a-z0-9_]+_checksum$/ && $2 == ":=" { n = substr($1, 5); sub(/_checksum$/, "", n); c[n] = $3 }
  END { for (i = 1; i <= k; i++) { n = order[i]; print n "\t" m[n] "\t" a[n] "\t" c[n] "\t" p[n] } }' "$A/$LOCKNAME")
[ -n "$lock_tsv" ] || die "$LOCKNAME lists no hex or git entry"
in_lock() { cut -f1 <<<"$lock_tsv" | grep -qxF "$1"; }
note "ok   - $LOCKNAME: $(grep -c $'\thex\t' <<<"$lock_tsv" || true) Hex and $(grep -c $'\tgit\t' <<<"$lock_tsv" || true) git entries"

# 4. Outside the lock's directories: the commit's tree, or a generated path.
generated=$(printf '%s' "$JSON" | jq -r '(.generated // [])[] | .path // ""')
matched=" "
same=0
while IFS= read -r p; do
  p=${p#./}
  if [[ "$p" == deps/* ]]; then
    d=${p#deps/}
    d=${d%%/*}
    if in_lock "$d"; then continue; fi
  fi
  g_hit=""
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    # shellcheck disable=SC2053 # $g is a glob on purpose ('LICENSE-*')
    if [[ "$p" == $g ]]; then
      g_hit=$g
      break
    fi
  done <<<"$generated"
  if [ -n "$g_hit" ]; then
    matched="$matched$g_hit "
    note "ok   - generated ($g_hit): $p"
  elif [ -L "$A/$p" ]; then
    if [ -L "$SRC/$p" ] && [ "$(readlink "$A/$p")" = "$(readlink "$SRC/$p")" ]; then same=$((same + 1)); else err "$p is a link that is not the commit's"; fi
  elif [ ! -e "$SRC/$p" ] && [ ! -L "$SRC/$p" ]; then
    err "$p is in the archive, not in the commit's tree, and not a declared generated path (upstream.sourceDist.generated)"
  elif cmp -s "$A/$p" "$SRC/$p"; then
    same=$((same + 1))
  else
    err "$p differs from the commit's tree and is not a declared generated path (upstream.sourceDist.generated)"
  fi
done < <(cd "$A" && find . \( -type f -o -type l \) | LC_ALL=C sort)
note "ok   - $same files outside the lock's directories are byte-identical to the commit's tree"
while IFS= read -r g; do
  [ -n "$g" ] || continue
  [[ "$matched" == *" $g "* ]] || err "the generated path '$g' matches no file of the archive: a stale declaration"
done <<<"$generated"

# 5. deps/: in the tree or in the lock, and every lock entry present.
if [ -d "$A/deps" ]; then
  for d in "$A"/deps/*/; do
    [ -d "$d" ] || continue
    d=$(basename "$d")
    in_lock "$d" || [ -d "$SRC/deps/$d" ] || err "deps/$d is neither in the commit's tree nor in $LOCKNAME"
  done
fi
while IFS=$'\t' read -r n _; do
  [ -d "$A/deps/$n" ] || [ "$n" = hex_core ] || err "$LOCKNAME lists $n, but the archive has no deps/$n"
done <<<"$lock_tsv"

# 6. Each Hex package, from repo.hex.pm, with the lock's sha256.
mkdir -p "$WORK/cache/hex"
while IFS=$'\t' read -r n m v c pkg; do
  [ "$m" = hex ] || continue
  t="$WORK/cache/hex/$pkg-$v.tar"
  if [ ! -s "$t" ]; then
    if ! curl -fsSL --retry 3 --retry-all-errors -o "$t.part" "$HEX_REPO/tarballs/$pkg-$v.tar"; then
      rm -f "$t.part"
      err "could not download the Hex package $pkg-$v from $HEX_REPO: nothing to compare deps/$n with"
      continue
    fi
    mv "$t.part" "$t"
  fi
  got=$(sha256 "$t")
  if [ "$got" = "$(tr 'A-F' 'a-f' <<<"$c")" ]; then
    note "ok   - Hex $pkg $v has the sha256 of $LOCKNAME ($got)"
  else
    err "the Hex package $pkg-$v has sha256 $got, but $LOCKNAME says '${c:-nothing}'"
  fi
done <<<"$lock_tsv"
[ "$errors" -eq 0 ] || die "$errors check(s) failed before erlang.mk's own fetch; nothing compared with it"

# 7. What erlang.mk makes of each entry, against the archive's directory.
if [ -n "${SOURCE_DIST_DEPS:-}" ]; then
  R=$SOURCE_DIST_DEPS
else
  R="$WORK/regen"
  rm -rf "$R" "$WORK/project" && mkdir -p "$R" "$WORK/project"
  cp "$A/erlang.mk" "$A/$LOCKNAME" "$WORK/project/"
  # shellcheck disable=SC2016 # $(CURDIR) is make's
  printf 'PROJECT = sourcedistcheck\nELIXIR = system\nERLANG_MK_LOCK_FILE = $(CURDIR)/%s\nDEPS = %s\ninclude erlang.mk\n' \
    "$LOCKNAME" "$(cut -f1 <<<"$lock_tsv" | grep -vxF hex_core | paste -sd' ' -)" >"$WORK/project/Makefile"
  proj=$(cd "$WORK/project" && pwd)
  cache=$(cd "$WORK/cache" && pwd)
  # In the container's own filesystem: erlang.mk's include-line sed loops over
  # Makefile, makefile and GNUmakefile, which a case-insensitive host mount
  # would make one file.
  "$ENGINE" run --rm -v "$proj:/in:ro" -v "$cache:/cache-in:ro" "$ELIXIR_IMAGE" sh -c \
    'cp -R /in /p && cp -R /cache-in /cache && cd /p && make ERLANG_MK_LOCK=1 CACHE_DEPS=1 CACHE_DIR=/cache fetch-deps >/tmp/log 2>&1 || { tail -n 40 /tmp/log >&2; exit 1; }; tar -C /p/deps -cf - .' |
    tar -C "$R" -xf - || die "erlang.mk could not fetch the lock's entries again ($ELIXIR_IMAGE): nothing to compare with"
fi
# Left out by upstream's source-dist (its rsync excludes), never added.
left_out() { # <relative path>
  case "/$1/" in
    */.git*/* | */test/* | */doc/*) return 0 ;;
  esac
  [ "$1" = Makefile.bak ]
}
while IFS=$'\t' read -r n m _; do
  [ -d "$A/deps/$n" ] || continue
  if [ ! -d "$R/$n" ]; then
    err "erlang.mk made no $n from $LOCKNAME: nothing to compare deps/$n with"
    continue
  fi
  bad=0
  files=$({ (cd "$A/deps/$n" && find . \( -type f -o -type l \)) && (cd "$R/$n" && find . \( -type f -o -type l \)); } | sed 's#^\./##' | LC_ALL=C sort -u)
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ ! -e "$R/$n/$p" ] && [ ! -L "$R/$n/$p" ]; then
      err "deps/$n/$p is in the archive, but not in what erlang.mk makes of $n ($m)"
      bad=1
    elif [ ! -e "$A/deps/$n/$p" ] && [ ! -L "$A/deps/$n/$p" ]; then
      left_out "$p" || {
        err "deps/$n/$p is missing from the archive, and is not one of the files upstream's source-dist leaves out (.git*, test/, doc/, Makefile.bak)"
        bad=1
      }
    elif [ -L "$A/deps/$n/$p" ] || [ -L "$R/$n/$p" ]; then
      [ "$(readlink "$A/deps/$n/$p" 2>/dev/null)" = "$(readlink "$R/$n/$p" 2>/dev/null)" ] || {
        err "deps/$n/$p is a link that is not erlang.mk's"
        bad=1
      }
    elif ! cmp -s "$A/deps/$n/$p" "$R/$n/$p"; then
      err "deps/$n/$p differs from what erlang.mk makes of $n ($m)"
      bad=1
    fi
  done <<<"$files"
  [ "$bad" = 1 ] || note "ok   - deps/$n equals what erlang.mk makes of $n ($m), apart from what source-dist leaves out"
done <<<"$lock_tsv"

if [ -n "$EV" ]; then
  mkdir -p "$EV"
  printf '%s' "$REPORT" >"$EV/check-source-dist.txt"
fi
[ "$errors" -eq 0 ] || die "$errors check(s) failed"
printf '%s' "$REPORT"
echo "check-source-dist: $NAME: $FILE is signed by $FPR, equals the commit's tree outside its declared generated paths, and every bundled dependency equals its origin"
