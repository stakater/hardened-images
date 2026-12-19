#!/usr/bin/env bash
# ADR-007 revision 6, rule 3: never read a secret outside the test's own
# project. On the dedicated OpenShift test cluster the runner is
# cluster-admin, so it can read every secret there, its own included; a test
# may use only kubectl and its own namespace (ADR-010).
#   scripts/check-secret-reads.sh <file>...
#
# Refuses, by file and line, a `kubectl` (or `oc`) `get` or `describe` of
# secrets that:
#   - has -A or --all-namespaces;
#   - has no -n/--namespace (that is the current context's namespace: on the
#     runner, the runner's own);
#   - has a -n other than "$TEST_NAMESPACE", or "$NS" in a file that sets NS
#     from TEST_NAMESPACE;
# and any `kubectl get --raw` of a path with "secrets" in it.
#
# What it cannot catch, and does not claim to: a kind or a namespace held in
# a variable or built at run time, kubectl called through a function or
# another name, a client other than kubectl or oc (curl, helm, a Go test), a
# command split over lines with a backslash and a quoted value, and what the
# software under test or the operators a test installs read with their own
# service accounts' rights. tests/run.sh runs it on every functional test,
# smoke script and stack test (make verify).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

[ "$#" -gt 0 ] || {
  echo "usage: check-secret-reads.sh <file>..." >&2
  exit 2
}
bad=0
for f in "$@"; do
  [ -f "$f" ] || {
    echo "$f: not a file" >&2
    bad=1
    continue
  }
  # NS counts as the test namespace only where it is set from TEST_NAMESPACE.
  ns_ok=0
  grep -qE '(^|[^A-Za-z0-9_])NS="?\$\{?TEST_NAMESPACE' "$f" && ns_ok=1
  awk -v file="$f" -v ns_ok="$ns_ok" '
    function report(why) { printf "%s:%d: %s\n", file, start, why; found = 1 }
    function check(cmd,   t, n, i, tok, verb, res, ns, all, r, m, j, sec) {
      n = split(cmd, t, /[ \t]+/)
      for (i = 1; i <= n; i++) if (t[i] ~ /^(.*\/)?(kubectl|oc)$/) break
      if (i > n) return
      verb = ""; res = ""; ns = ""; all = 0
      for (i = i + 1; i <= n; i++) {
        tok = t[i]; gsub(/["\047]/, "", tok)
        if (tok == "-A" || tok == "--all-namespaces" || tok == "--all-namespaces=true") { all = 1; continue }
        if (tok == "-n" || tok == "--namespace") { i++; ns = t[i]; gsub(/["\047]/, "", ns); continue }
        if (tok ~ /^--namespace=/ || tok ~ /^-n=/) { ns = tok; sub(/^[^=]*=/, "", ns); continue }
        if (tok == "--raw") { i++; if (t[i] ~ /secrets/) report("reads secrets through the raw API"); continue }
        if (tok ~ /^--raw=/) { if (tok ~ /secrets/) report("reads secrets through the raw API"); continue }
        # Flags that take the next word as their value.
        if (tok ~ /^(-o|-l|-f|-c|-p|--output|--selector|--context|--kubeconfig|--field-selector|--sort-by|--template|--type|--timeout|--for)$/) { i++; continue }
        if (tok ~ /^-/) continue
        if (verb == "") { verb = tok; continue }
        if (res == "") res = tok
      }
      if (verb != "get" && verb != "describe") return
      m = split(res, r, ","); sec = 0
      for (j = 1; j <= m; j++) if (r[j] ~ /^secrets?($|[.\/])/) sec = 1
      if (!sec) return
      if (all) { report("reads secrets in every namespace (-A)"); return }
      if (ns == "") { report("reads secrets without -n, so in the current context'"'"'s namespace (on the runner, its own)"); return }
      if (ns ~ /^\$[{]?TEST_NAMESPACE[}]?$/) return
      if (ns ~ /^\$[{]?NS[}]?$/ && ns_ok) return
      if (ns ~ /^\$[{]?NS[}]?$/) { report("reads secrets in $NS, which this file does not set from TEST_NAMESPACE"); return }
      report("reads secrets in " ns ", not the test'"'"'s own namespace ($TEST_NAMESPACE)")
    }
    {
      line = $0
      if (cont == "") start = FNR
      if (line ~ /\\$/) { cont = cont substr(line, 1, length(line) - 1) " "; next }
      line = cont line; cont = ""
      if (line ~ /^[ \t]*#/) next
      # One command at a time: split at pipes, lists and command substitutions.
      gsub(/\$\(|`|\|\||&&|[|;()]/, "\n", line)
      k = split(line, parts, "\n")
      for (p = 1; p <= k; p++) check(parts[p])
    }
    END { exit found }
  ' "$f" || bad=1
done
if [ "$bad" = 0 ]; then
  echo "check-secret-reads: no secret is read outside the test namespace ($# file(s))"
else
  echo "check-secret-reads: a test may read secrets only in its own namespace (ADR-007 rev 6, rule 3)" >&2
fi
exit "$bad"
