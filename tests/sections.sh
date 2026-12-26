#!/usr/bin/env bash
# Runs a test file's sections in parallel (SA-10754): tests/run.sh hands
# itself to this script, so `tests/run.sh` is all a person or make types.
#
#   tests/sections.sh <file> [--list | <section>...]
#
# A section starts at a line `# ----- <name>` (five dashes or more) and runs to
# the next one. Everything above the first is the prelude, the helpers every
# section shares. Each section runs as its own bash process: the prelude, then
# its lines, with its own TMP (TESTS_TMP), so no section sees another's
# variables, functions, files or working directory. A section that uses what
# another defines fails alone, as it would in any order.
#
# Output is each section's, in file order, printed as soon as it and every
# section above it have finished, then the one count line of the whole run.
# A failing case fails the run; a section that stops before its last line
# (an error under set -u, an exit) fails it too, and says so, as does one
# whose own shell ran a command it could not find (the prelude's
# command_not_found_handle writes $TESTS_TMP.not-found).
#
# TEST_JOBS: sections at once (default: the CPU count, at most 8).
# TEST_TIMES=1: each section's seconds, slowest first, on stderr.
# <section>: a name as written after the dashes, or its number in --list.
# The prelude must keep the case counts in `pass` and `fail`, read TESTS_ROOT
# and TESTS_TMP, and hand the run here when TESTS_SECTION is unset.
set -uo pipefail

file=${1:?usage: tests/sections.sh <file> [--list | <section>...]}
shift
[ -f "$file" ] || {
  echo "sections: no file $file" >&2
  exit 2
}
root=${TESTS_ROOT:?sections: TESTS_ROOT is not set}

# One line per section: <first line> <last line> <name>
bounds=$(awk '
  /^# -----+ / { if (n) print start, NR - 1, name; n++; start = NR; name = $0; sub(/^# -+ /, "", name) }
  END { if (n) print start, NR, name }
' "$file")
[ -n "$bounds" ] || {
  echo "sections: $file has no section (a line '# ----- <name>')" >&2
  exit 2
}
first=$(head -1 <<<"$bounds" | cut -d' ' -f1)
starts=() ends=() names=()
while read -r s e n; do
  starts+=("$s") ends+=("$e") names+=("$n")
done <<<"$bounds"
total=${#names[@]}

if [ "${1:-}" = --list ]; then
  for ((i = 0; i < total; i++)); do printf '%3d %s\n' $((i + 1)) "${names[i]}"; done
  exit 0
fi

# The sections to run: all, or those named (by name or number), in file order.
picked=()
if [ $# -eq 0 ]; then
  for ((i = 0; i < total; i++)); do picked+=("$i"); done
else
  want=" "
  for a in "$@"; do
    hit=
    for ((i = 0; i < total; i++)); do
      if [ "$a" = "${names[i]}" ] || [ "$a" = $((i + 1)) ]; then hit=$i; fi
    done
    [ -n "$hit" ] || {
      echo "sections: no section '$a' in $file (tests/run.sh --list)" >&2
      exit 2
    }
    want="$want$hit "
  done
  for ((i = 0; i < total; i++)); do
    case $want in *" $i "*) picked+=("$i") ;; esac
  done
fi

jobs=${TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}
[ -z "${TEST_JOBS:-}" ] && [ "$jobs" -gt 8 ] && jobs=8
case $jobs in '' | *[!0-9]* | 0)
  echo "sections: TEST_JOBS must be a positive number, not '$jobs'" >&2
  exit 2
  ;;
esac

base="$root/tests/.tmp"
run="$base/.sections"
# Git never searches above the test area (SA-10954): a git command in a
# throwaway directory whose .git is gone fails, instead of finding the real
# checkout around tests/.tmp and writing into its config. git(1),
# GIT_CEILING_DIRECTORIES: directories git "should not chdir up into while
# looking for a repository directory"; it still checks the current directory.
export GIT_CEILING_DIRECTORIES="$base"
rm -rf "$base"
mkdir -p "$run"
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$base"' EXIT

# Each section's script: the prelude, its lines, and its counts at the end.
# "p" is the prelude alone: it must run no case, or each would run once in
# every section.
for i in p "${picked[@]}"; do
  {
    sed -n "1,$((first - 1))p" "$file"
    [ "$i" = p ] || sed -n "${starts[i]},${ends[i]}p" "$file"
    # shellcheck disable=SC2016 # expanded by the section's own shell
    printf '\nprintf "%%s %%s\\n" "$pass" "$fail" >"%s"\n' "$run/$i.counts"
  } >"$run/$i.sh"
done
TESTS_ROOT="$root" TESTS_SECTION=p TESTS_TMP="$base/p" bash "$run/p.sh" </dev/null >"$run/p.out" 2>&1
read -r p f <"$run/p.counts" 2>/dev/null || {
  cat "$run/p.out"
  echo "sections: the prelude of $file stops before its end" >&2
  exit 1
}
[ $((p + f)) -eq 0 ] || {
  cat "$run/p.out"
  echo "sections: the prelude runs $((p + f)) case(s): move them into a section, or each runs once in every section" >&2
  exit 1
}

# Run them, at most $jobs at once; each leaves its output and exit status.
# shellcheck disable=SC2016 # expanded by the shell xargs starts
printf '%s\n' "${picked[@]}" | TESTS_ROOT="$root" xargs -P "$jobs" -n 1 sh -c '
  date +%s >"'"$run"'/$1.start"
  TESTS_SECTION=$1 TESTS_TMP="'"$base"'/$1" bash "'"$run"'/$1.sh" </dev/null >"'"$run"'/$1.out" 2>&1
  rc=$?
  date +%s >"'"$run"'/$1.end"
  echo $rc >"'"$run"'/$1.rc"
' sh &
runner=$!

pass=0 fail=0
for i in "${picked[@]}"; do
  while [ ! -f "$run/$i.rc" ] && kill -0 "$runner" 2>/dev/null; do sleep 0.2; done
  [ -f "$run/$i.out" ] && cat "$run/$i.out"
  if [ -f "$run/$i.counts" ]; then
    read -r p f <"$run/$i.counts"
    pass=$((pass + p)) fail=$((fail + f))
  else
    fail=$((fail + 1))
    echo "FAIL - section '${names[i]}' stopped before its last line (exit $(cat "$run/$i.rc" 2>/dev/null || echo 'unknown: it never ran'))"
  fi
  if [ -s "$base/$i.not-found" ]; then
    fail=$((fail + 1))
    echo "FAIL - section '${names[i]}' calls what it does not define: $(sort -u "$base/$i.not-found" | tr '\n' ' ')"
  fi
done
wait "$runner"
# TEST_TIMES=1: each section's seconds, slowest first, on stderr.
if [ -n "${TEST_TIMES:-}" ]; then
  for i in "${picked[@]}"; do
    [ -f "$run/$i.end" ] && echo "$(($(cat "$run/$i.end") - $(cat "$run/$i.start")))s ${names[i]}"
  done | sort -rn >&2
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
