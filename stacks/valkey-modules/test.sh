#!/usr/bin/env bash
# The Valkey modules stack, end to end (scripts/stack-test.sh, story L.2): our
# valkey-json and our valkey-search, both copied into Red Hat's Valkey
# (VALKEY_IMAGE in tools.env) by their init containers, in one pod under
# restricted pod security, JSON loaded first. This is the gateway's use:
#   - FT.CREATE indexes JSON documents with a prefix, three JSON.SETs are
#     indexed, FT.SEARCH returns them in timestamp order, and JSON.GET reads
#     one back.
# Control: with only valkey-search loaded, FT.CREATE ... ON JSON fails: the
# index over JSON needs our JSON module, not just any search.
set -euo pipefail

JSON=${TEST_IMAGE_VALKEY_JSON:?} SEARCH=${TEST_IMAGE_VALKEY_SEARCH:?} ROOT=${TEST_ROOT:?}
export TEST_TIMEOUT=${TEST_TIMEOUT:-90}
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"
NS=stack-valkey
fail() {
  echo "FAIL - $*" >&2
  exit 1
}

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
export TEST_RUN_AS_USER=1000680000

valkey_pod "$NS" both valkey-modules libjson.so,libsearch.so "$JSON" "$SEARCH" ||
  fail "Valkey did not start with both modules"
echo "ok   - Red Hat's Valkey loaded our valkey-json and valkey-search together"

[ "$(valkey_cli "$NS" both FT.CREATE idx ON JSON PREFIX 1 doc: SCHEMA '$.name' AS name TAG '$.ts' AS ts NUMERIC SORTABLE)" = OK ] ||
  fail "FT.CREATE ON JSON was refused"
valkey_cli "$NS" both JSON.SET doc:a '$' '{"name":"a","ts":20}' >/dev/null
valkey_cli "$NS" both JSON.SET doc:b '$' '{"name":"b","ts":30}' >/dev/null
valkey_cli "$NS" both JSON.SET doc:c '$' '{"name":"c","ts":10}' >/dev/null
out=$(valkey_cli "$NS" both FT.SEARCH idx '@ts:[0 +inf]' SORTBY ts ASC)
keys=$(printf '%s\n' "$out" | grep -E '^doc:' | tr '\n' ' ')
[ "$keys" = "doc:c doc:a doc:b " ] || fail "FT.SEARCH over JSON returned, in order: '$keys' (want doc:c doc:a doc:b)
$out"
echo "ok   - FT.SEARCH over JSON documents returns them in timestamp order"
[ "$(valkey_cli "$NS" both JSON.GET doc:a '$.name')" = '["a"]' ] || fail "JSON.GET of an indexed document"
echo "ok   - JSON.GET reads an indexed document back"

# Control: the index over JSON needs the JSON module.
valkey_pod "$NS" search-only valkey-modules libsearch.so "$SEARCH" ||
  fail "Valkey did not start with valkey-search alone"
if [ "$(valkey_cli "$NS" search-only FT.CREATE idx ON JSON PREFIX 1 doc: SCHEMA '$.name' AS name TAG 2>&1)" = OK ]; then
  fail "control: FT.CREATE ON JSON succeeded without the JSON module, so the stack test does not test it"
fi
echo "ok   - control: without valkey-json, FT.CREATE ON JSON fails"
