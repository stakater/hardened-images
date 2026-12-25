#!/usr/bin/env bash
# The licence of every Python package an image ships, from its own sdist
# (story Y.1, ADR-003 decision 19; Q.1 gate 6 for Python packages):
#   scripts/check-pip-licence.sh images/<name> <prefetched pip dir> [<evidence dir>]
#
# <prefetched pip dir> is Hermeto's hermeto-output/deps/pip. For each sdist
# there, the licence is what the package itself declares, read offline from
# its PKG-INFO: License-Expression (PEP 639), else a License field that names
# one licence, else its "License ::" classifiers when they name exactly one;
# for a source archive with no PKG-INFO, pyproject.toml's license. Each is
# compared with docs/licences.yaml:
#   allowed    passes;
#   never      fails, sign-off or not;
#   ask-first  fails unless the image's sign-off file,
#              docs/licences/images/<name>.yaml, lists the package under
#              packages with that licence, who and when (the owner's
#              sign-off, as rule 37 reads one for upstream.license);
#   not found  fails, unless packages lists it with the licence read by hand
#              and where (read): then that licence is checked as above.
# An expression passes when one of its OR alternatives passes as a whole;
# WITH and its exception are dropped. Only the packages of pip/requirements.txt
# are shipped, so only they are checked. Build-only packages are listed with
# their licence and not checked (owner, 2026-12-25); PIP_LICENCE_BUILD=check
# checks them too.
#
# Writes <evidence dir>/pip-licences.txt: package, version, runtime or build,
# licence, where it was read, and the result. LICENCE_POLICY=<file> and
# LICENCE_SIGNOFFS=<dir> as check-image.sh (tests).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: check-pip-licence.sh images/<name> <prefetched pip dir> [<evidence dir>]}
DIR=${DIR%/}
DEPS=${2:?usage: check-pip-licence.sh images/<name> <prefetched pip dir> [<evidence dir>]}
EV=${3:-}
NAME=$(basename "$DIR")
POLICY_FILE=${LICENCE_POLICY:-$(dirname "$0")/../docs/licences.yaml}
SIGNOFF_FILE=${LICENCE_SIGNOFFS:-$(dirname "$0")/../docs/licences/images}/$NAME.yaml

fail() {
  echo "check-pip-licence: $NAME: $*" >&2
  exit 1
}
[ -f "$DIR/pip/requirements.txt" ] || fail "no $DIR/pip/requirements.txt"
[ -d "$DEPS" ] || fail "no prefetched pip directory $DEPS: run scripts/prefetch.sh first"
POLICY=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.licences // {}' <"$POLICY_FILE") ||
  fail "could not read the licence policy $POLICY_FILE"
PACKAGES='[]'
if [ -f "$SIGNOFF_FILE" ]; then
  PACKAGES=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.packages // []' <"$SIGNOFF_FILE") ||
    fail "could not read $SIGNOFF_FILE"
fi

norm() { tr '[:upper:]' '[:lower:]' | sed -E 's/[-_.]+/-/g'; }
# The shipped packages: every requirement of the runtime lock, by name.
RUNTIME=$(awk '/^[A-Za-z0-9]/ { n = $0; sub(/[^A-Za-z0-9._-].*$/, "", n); print n }' "$DIR/pip/requirements.txt" | norm | sort -u)

# meta <sdist>: prints name, version, then the licence fields, one per line:
#   E <License-Expression> | L <License> | C <classifier> | P <pyproject license>
meta() {
  local f=$1 top pkginfo pyproject
  case "$f" in
    *.zip) top=$(unzip -Z1 "$f" | awk -F/ 'NR == 1 { print $1 }')
      pkginfo=$(unzip -p "$f" "$top/PKG-INFO" 2>/dev/null | tr -d '\r' || true)
      pyproject=$(unzip -p "$f" "$top/pyproject.toml" 2>/dev/null || true) ;;
    *) top=$(tar -tzf "$f" | awk -F/ 'NR == 1 { print $1 }')
      pkginfo=$(tar -xzOf "$f" "$top/PKG-INFO" 2>/dev/null | tr -d '\r' || true)
      pyproject=$(tar -xzOf "$f" "$top/pyproject.toml" 2>/dev/null || true) ;;
  esac
  if [ -n "$pkginfo" ]; then
    printf '%s\n' "$pkginfo" | awk '
      /^$/ { body = 1 }  # the body (the long description) starts after a blank line
      body { next }      # read to the end: an early exit would break the pipe (pipefail)
      /^Name: / { sub(/^Name: /, ""); name = $0 }
      /^Version: / { sub(/^Version: /, ""); ver = $0 }
      /^License-Expression: / { sub(/^License-Expression: /, ""); e = $0 }
      /^License: / { sub(/^License: /, ""); l = $0; lic = 1; next }
      lic && /^[ \t]/ { multi = 1; next }   # a License field that runs on: a licence text, not a name
      { lic = 0 }
      /^Classifier: License :: / { sub(/^Classifier: License :: (OSI Approved :: )?/, ""); c[++nc] = $0 }
      END { print name; print ver; if (e != "") print "E " e; if (l != "" && !multi) print "L " l
            for (i = 1; i <= nc; i++) print "C " c[i] }'
  else
    printf '%s\n' "$pyproject" | awk -v top="$top" '
      /^\[project\]/ { p = 1; next } /^\[/ { p = 0 }
      p && /^name *= *"/ { n = $0; sub(/^name *= *"/, "", n); sub(/".*/, "", n) }
      p && /^version *= *"/ { v = $0; sub(/^version *= *"/, "", v); sub(/".*/, "", v) }
      p && /^license *= *"/ { l = $0; sub(/^license *= *"/, "", l); sub(/".*/, "", l) }
      p && /^license *= *\{ *text *= *"/ { l = $0; sub(/^license *= *\{ *text *= *"/, "", l); sub(/".*/, "", l) }
      END { if (n == "") { n = top; sub(/-[^-]*$/, "", n) } ; if (v == "") { v = top; sub(/^.*-/, "", v) }
            print n; print v; if (l != "") print "P " l }'
  fi
}
# spdx <text>: one SPDX identifier for a licence name or classifier, or nothing.
spdx() {
  case "$1" in
    MIT | "MIT License" | "MIT license") echo MIT ;;
    MIT-0 | "MIT No Attribution License (MIT-0)") echo MIT-0 ;;
    Apache-2.0 | "Apache 2.0" | "Apache License 2.0" | "Apache License, Version 2.0" | "Apache Software License" | "Apache Software License 2.0") echo Apache-2.0 ;;
    BSD-2-Clause | "BSD 2-Clause" | "BSD-2-Clause License") echo BSD-2-Clause ;;
    BSD-3-Clause | "BSD 3-Clause" | "BSD-3-Clause License" | "3-Clause BSD License" | "New BSD License" | "Modified BSD License") echo BSD-3-Clause ;;
    ISC | "ISC License" | "ISC License (ISCL)") echo ISC ;;
    PSF-2.0 | "PSF" | "PSF License" | "Python Software Foundation License") echo PSF-2.0 ;;
    MPL-2.0 | "MPL 2.0" | "Mozilla Public License 2.0 (MPL 2.0)") echo MPL-2.0 ;;
    *)
      # An identifier the policy already lists is taken as it is.
      if [ "$(printf '%s' "$POLICY" | jq -r --arg l "$1" 'has($l)')" = true ]; then echo "$1"; fi ;;
  esac
}
group() { printf '%s' "$POLICY" | jq -r --arg l "$1" '.[$l] // "unknown"'; }
# verdict <expression> <signed-off licence or "">: allowed, never, ask-first,
# signed, or unknown, for the best OR alternative.
verdict() {
  local expr=$1 signed=$2 best=unknown alt v id ok
  expr=$(printf '%s' "$expr" | sed -E 's/[()]/ /g; s/ WITH [^ ]+//g')
  while IFS= read -r alt; do
    [ -n "$alt" ] || continue
    v=allowed
    for id in $(printf '%s' "$alt" | sed 's/ AND / /g'); do
      case "$(group "$id")" in
        allowed) ;;
        never) v=never; break ;;
        ask-first) ok=no; [ "$signed" = "$expr" ] || [ "$signed" = "$id" ] && ok=yes
          if [ "$ok" = yes ]; then [ "$v" = allowed ] && v=signed; else v=ask-first; fi ;;
        *) [ "$v" = never ] || v=unknown ;;
      esac
    done
    case "$v" in
      allowed) best=allowed; break ;;
      signed) best=signed ;;
      ask-first) [ "$best" = signed ] || best=ask-first ;;
      never) [ "$best" != unknown ] || best=never ;;
    esac
  done < <(printf '%s\n' "$expr" | awk '{ gsub(/ OR /, "\n"); print }')
  echo "$best"
}

shopt -s nullglob
files=("$DEPS"/*.tar.gz "$DEPS"/*.tgz "$DEPS"/*.zip "$DEPS"/*/*.tar.gz "$DEPS"/*/*.zip)
shopt -u nullglob
[ "${#files[@]}" -gt 0 ] || fail "no sdist in $DEPS"
report="" errors=0 seen=""
for f in "${files[@]}"; do
  m=$(meta "$f") || fail "could not read $(basename "$f")"
  name=$(printf '%s\n' "$m" | sed -n 1p)
  ver=$(printf '%s\n' "$m" | sed -n 2p)
  [ -n "$name" ] || fail "$(basename "$f") names no package"
  key=$(printf '%s' "$name" | norm)
  role=build
  grep -qxF "$key" <<<"$RUNTIME" && role=runtime
  seen="$seen$key"$'\n'
  lic="" from=""
  e=$(printf '%s\n' "$m" | sed -n 's/^E //p' | head -n 1)
  l=$(printf '%s\n' "$m" | sed -n 's/^L //p' | head -n 1)
  p=$(printf '%s\n' "$m" | sed -n 's/^P //p' | head -n 1)
  if [ -n "$e" ]; then
    lic=$e from="PKG-INFO License-Expression"
  elif [ -n "$l" ] && [ -n "$(spdx "$l")" ]; then
    lic=$(spdx "$l") from="PKG-INFO License: $l"
  else
    cl=$(printf '%s\n' "$m" | sed -n 's/^C //p' | while IFS= read -r c; do spdx "$c"; done | sort -u)
    if [ -n "$cl" ] && [ "$(printf '%s\n' "$cl" | wc -l | tr -d ' ')" = 1 ]; then
      lic=$cl from="PKG-INFO classifier"
    elif [ -n "$p" ] && [ -n "$(spdx "$p")" ]; then
      lic=$(spdx "$p") from="pyproject.toml license"
    fi
  fi
  entry=$(printf '%s' "$PACKAGES" | jq -c --arg k "$key" '[.[] | select(((.name // "") | ascii_downcase | gsub("[-_.]+"; "-")) == $k)][0] // {}')
  elic=$(printf '%s' "$entry" | jq -r '.license // ""')
  if [ -z "$lic" ] && [ -n "$elic" ] && [ -n "$(printf '%s' "$entry" | jq -r '.read // ""')" ]; then
    lic=$elic from="read by hand: $(printf '%s' "$entry" | jq -r '.read')"
  fi
  signed=""
  if [ -n "$elic" ] && [ -n "$(printf '%s' "$entry" | jq -r '.by // ""')" ] &&
    [[ "$(printf '%s' "$entry" | jq -r '.date // ""')" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    signed=$elic
  fi
  if [ -z "$lic" ]; then
    v=unknown lic="(not found)" from="PKG-INFO, pyproject.toml"
  else
    v=$(verdict "$lic" "$signed")
  fi
  result=ok
  case "$v" in
    allowed) ;;
    signed) result="ok, signed off ($(printf '%s' "$entry" | jq -r '.by'), $(printf '%s' "$entry" | jq -r '.date'))" ;;
    *)
      if [ "$role" = build ] && [ "${PIP_LICENCE_BUILD:-list}" != check ]; then
        result="listed, not checked (build only): $v"
      else
        result="FAIL: $v"
        case "$v" in
          never) echo "check-pip-licence: $NAME: $name $ver is $lic, which docs/licences.yaml puts in 'never': not admitted" >&2 ;;
          ask-first) echo "check-pip-licence: $NAME: $name $ver is $lic, 'ask-first': it needs the owner's sign-off in docs/licences/images/$NAME.yaml (packages: name, license, by, date, version)" >&2 ;;
          *) echo "check-pip-licence: $NAME: $name $ver: licence $lic is not in docs/licences.yaml or not found ($from): read it from the package's LICENSE and record it under packages in docs/licences/images/$NAME.yaml (name, license, read, by, date)" >&2 ;;
        esac
        errors=$((errors + 1))
      fi ;;
  esac
  report="$report$name"$'\t'"$ver"$'\t'"$role"$'\t'"$lic"$'\t'"$from"$'\t'"$result"$'\n'
done
# Every shipped package must have had its sdist checked.
while IFS= read -r k; do
  [ -n "$k" ] || continue
  grep -qxF "$k" <<<"$seen" || {
    echo "check-pip-licence: $NAME: $k is in pip/requirements.txt but no sdist of it is in $DEPS" >&2
    errors=$((errors + 1))
  }
done <<<"$RUNTIME"

if [ -n "$EV" ]; then
  mkdir -p "$EV"
  { printf 'package\tversion\trole\tlicence\tread from\tresult\n'; printf '%s' "$report" | sort -f; } >"$EV/pip-licences.txt"
fi
[ "$errors" -eq 0 ] || exit 1
nrun=$(printf '%s' "$report" | awk -F'\t' '$3 == "runtime"' | wc -l | tr -d ' ')
nbuild=$(printf '%s' "$report" | awk -F'\t' '$3 == "build"' | wc -l | tr -d ' ')
echo "check-pip-licence: $NAME: every shipped Python package's licence is allowed or signed off ($nrun shipped, $nbuild build-only listed)"
