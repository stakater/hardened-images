#!/usr/bin/env bash
# Every script says where it failed (story Q.1, gate 3):
#   scripts/check-scripts.sh [<file or directory>...]
#
# Default: scripts/*.sh and images/*/smoke/*.sh. A script must have
#   set -Eeuo pipefail          (-E: functions and subshells inherit the trap)
#   trap '... $LINENO ... $BASH_COMMAND ...' ERR
# so that a command that stops it under errexit prints the script, the line,
# the command and its exit status, instead of ending silently (two new scripts
# did, 2026-12-18). Exempt:
#   - a library that is sourced, never run (lib.sh, *-lib.sh): setting shell
#     options there would change its caller's;
#   - a wrapper whose only command is one `exec`: the script it runs carries
#     the trap;
#   - a script that runs without errexit on purpose (best-effort cleanup,
#     retries that read each exit status): `set -uo pipefail` and a line
#     `# errexit off: <reason>`. Without errexit it cannot stop silently.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
files=()
if [ $# -eq 0 ]; then
  for f in scripts/*.sh images/*/smoke/*.sh; do [ -f "$f" ] && files+=("$f"); done
else
  for a in "$@"; do
    if [ -d "$a" ]; then
      for f in "$a"/*.sh; do [ -f "$f" ] && files+=("$f"); done
    else
      files+=("$a")
    fi
  done
fi
[ ${#files[@]} -gt 0 ] || {
  echo "check-scripts: no scripts to check" >&2
  exit 1
}

bad=0 n=0
for f in "${files[@]}"; do
  n=$((n + 1))
  case "$(basename "$f")" in lib.sh | *-lib.sh) continue ;; esac
  # Commands: lines that are not blank and not comments.
  cmds=$(grep -vE '^[[:space:]]*(#|$)' "$f" || true)
  if [ "$(printf '%s\n' "$cmds" | grep -c .)" = 1 ] && printf '%s' "$cmds" | grep -qE '^[[:space:]]*exec[[:space:]]'; then
    continue
  fi
  first_set=$(printf '%s\n' "$cmds" | grep -m1 -E '^[[:space:]]*set[[:space:]]+-' || true)
  if printf '%s' "$first_set" | grep -qE '^[[:space:]]*set[[:space:]]+-uo[[:space:]]+pipefail[[:space:]]*$'; then
    grep -qE '^[[:space:]]*#[[:space:]]*errexit off:[[:space:]]*[^[:space:]]' "$f" || {
      echo "FAIL - $f: runs without errexit (set -uo pipefail) but says not why: add '# errexit off: <reason>'"
      bad=$((bad + 1))
    }
    continue
  fi
  if ! printf '%s' "$first_set" | grep -qE '^[[:space:]]*set[[:space:]]+-Eeuo[[:space:]]+pipefail[[:space:]]*$'; then
    echo "FAIL - $f: its first set line must be 'set -Eeuo pipefail' (found: '${first_set:-none}')"
    bad=$((bad + 1))
    continue
  fi
  if ! grep -qE "^[[:space:]]*trap[[:space:]].*LINENO.*BASH_COMMAND.*[[:space:]]ERR[[:space:]]*$" "$f"; then
    echo "FAIL - $f: no ERR trap that prints the line and the command (trap '... \$LINENO ... \$BASH_COMMAND ...' ERR)"
    bad=$((bad + 1))
  fi
done
[ "$bad" -eq 0 ] || {
  echo "check-scripts: $bad of $n script(s) can stop without saying where (story Q.1, gate 3)"
  exit 1
}
echo "check-scripts: all $n script(s) say where they fail, or run without errexit on purpose"
