#!/usr/bin/env bash
# Functional test for Forecastle (ADR-010), run by scripts/smoke-test.sh with
# TEST_NAMESPACE and TEST_TIMEOUT once smoke/deploy.sh has it up: watching
# this namespace only, refreshing every 3 seconds, behind the Service
# "forecastle" (port 80).
#
# Proves its job, listing the applications the namespace exposes, through its
# own HTTP API, from a client pod in the same namespace (UBI minimal's curl):
#   1. it is ready (/readyz), and /api/config is the configuration the deploy
#      gave it: its title, and this namespace as the only one it watches;
#   2. the web UI built into the image is served: / is the React app's page,
#      and the JavaScript bundle that page names is served too;
#   3. an Ingress annotated forecastle.stakater.com/expose "true" appears in
#      /api/apps, with the name, group and URL its annotations give, and
#      discovery source Ingress;
#   4. when that Ingress is deleted, it disappears from /api/apps.
# Controls:
#   - an Ingress with no Forecastle annotation, and one annotated
#     expose "false", never appear: checked once a second exposed Ingress,
#     made after them, has appeared, so a refresh has seen them.
# Every object carries a token unique to the run, so a second run in the same
# namespace proves itself. The Ingresses name an ingress class that no
# controller serves, so no router acts on them. Against an image that is not
# Forecastle (the do-nothing stand-in) nothing answers, and every case fails.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
RUN=$(date +%s)$RANDOM
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"
# The client's image (UBI minimal, which has curl): a pin of tools.env, which
# the smoke test hands every functional test.
UBI_MINIMAL_IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
CLIENT=forecastle-client
BASE=http://forecastle
SHOWN=fc-shown-$RUN
PLAIN=fc-plain-$RUN
OFF=fc-off-$RUN
LATER=fc-later-$RUN

failures=0
ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  failures=$((failures + 1))
}
cleanup() {
  kubectl -n "$NS" delete ingress "$SHOWN" "$PLAIN" "$OFF" "$LATER" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

client_pod "$NS" "$CLIENT" "$UID_" || {
  echo "FAIL - the client pod did not start" >&2
  exit 1
}

# get <path>: the body, from the client; empty if nothing answered. Every exec
# is bounded: kubectl exec has no deadline of its own.
get() {
  bounded 30 kubectl -n "$NS" exec "$CLIENT" -c client -- curl -sf -m 10 "$BASE$1" 2>/dev/null || true
}
# apps: Forecastle's list, as JSON ([] if nothing answered or it is not JSON).
apps() {
  local body
  body=$(get /api/apps)
  jq -e 'type == "array"' <<<"$body" >/dev/null 2>&1 && printf '%s' "$body" || echo '[]'
}
listed() { apps | jq -e --arg n "$1" 'any(.[]; .name == $n)' >/dev/null; }
not_listed() { ! listed "$1"; }

# ingress <name> <annotations as a JSON object>
ingress() {
  jq -n --arg name "$1" --argjson ann "$2" '{
    apiVersion: "networking.k8s.io/v1", kind: "Ingress",
    metadata: { name: $name, annotations: $ann },
    spec: {
      ingressClassName: "forecastle-functional-test-none",
      rules: [ { host: ($name + ".forecastle.invalid"), http: { paths: [ {
        path: "/", pathType: "Prefix",
        backend: { service: { name: "forecastle", port: { number: 80 } } } } ] } } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null
}

# 1. Ready, with the configuration the deploy gave it.
is_ready() { [ "$(get /readyz)" = ready ]; }
eventually "$TIMEOUT" is_ready || true
ready=$(get /readyz)
if [ "$ready" = ready ]; then ok "/readyz answers ready"; else fail "/readyz answered '${ready:-nothing}', not ready"; fi
cfg=$(get /api/config)
if jq -e --arg ns "$NS" '.title == "Forecastle smoke test" and .namespaceSelector.MatchNames == [$ns]' <<<"$cfg" >/dev/null 2>&1; then
  ok "/api/config is the configuration given: its title, and namespace $NS as the only one watched"
else
  fail "/api/config is not the configuration given: $(printf '%s' "$cfg" | head -c 300)"
fi

# 2. The web UI built into the image.
page=$(get /)
if grep -q '<div id="root">' <<<"$page"; then
  ok "/ serves the React app's page"
else
  fail "/ does not serve the web UI's page: $(printf '%s' "$page" | head -c 200)"
fi
bundle=$(grep -oE '(\./|/)?static/js/main\.[0-9a-f]+\.js' <<<"$page" | head -n1 || true)
bundle=${bundle#./}
bundle=${bundle#/}
# A path that is not a file gets the page itself (upstream's single-page
# fallback), so the bundle must be something else, not just something.
js=""
[ -z "$bundle" ] || js=$(get "/$bundle")
if [ -n "$js" ] && ! grep -q '<div id="root">' <<<"$js"; then
  ok "the page's JavaScript bundle is served ($bundle)"
else
  fail "the page names no JavaScript bundle, or it is not served ('${bundle:-none}')"
fi

# 3. An exposed Ingress appears, as its annotations describe it; the two
# that are not exposed are made first.
ingress "$PLAIN" '{}'
ingress "$OFF" '{"forecastle.stakater.com/expose": "false"}'
ingress "$SHOWN" "$(jq -cn --arg r "$RUN" '{
  "forecastle.stakater.com/expose": "true",
  "forecastle.stakater.com/appName": ("fc-app-" + $r),
  "forecastle.stakater.com/group": ("fc-group-" + $r),
  "forecastle.stakater.com/url": ("https://fc-" + $r + ".forecastle.invalid/home") }')"
if eventually "$((TIMEOUT * 2))" listed "fc-app-$RUN"; then
  app=$(apps | jq -c --arg n "fc-app-$RUN" '[.[] | select(.name == $n)][0]')
  if jq -e --arg r "$RUN" '.group == ("fc-group-" + $r) and .url == ("https://fc-" + $r + ".forecastle.invalid/home") and .discoverySource == "Ingress"' <<<"$app" >/dev/null; then
    ok "the exposed Ingress is listed with the name, group and URL its annotations give, from discovery source Ingress"
  else
    fail "the exposed Ingress is listed, but not as its annotations describe it: $app"
  fi
else
  fail "the exposed Ingress $SHOWN never appeared in /api/apps within $((TIMEOUT * 2))s: $(apps | head -c 300)"
fi

# Control: a refresh that saw the two unexposed Ingresses has happened once
# an Ingress made after them is listed; neither may be.
ingress "$LATER" "$(jq -cn --arg r "$RUN" '{"forecastle.stakater.com/expose": "true", "forecastle.stakater.com/appName": ("fc-later-" + $r)}')"
if eventually "$((TIMEOUT * 2))" listed "fc-later-$RUN"; then
  list=$(apps)
  if jq -e --arg a "$PLAIN" --arg b "$OFF" 'all(.[]; .name != $a and .name != $b)' <<<"$list" >/dev/null; then
    ok "control: an Ingress with no annotation, and one annotated expose \"false\", are not listed"
  else
    fail "control: an unexposed Ingress is listed: $(jq -c --arg a "$PLAIN" --arg b "$OFF" '[.[] | select(.name == $a or .name == $b)]' <<<"$list")"
  fi
else
  fail "the second exposed Ingress $LATER never appeared, so the control could not be checked"
fi

# 4. Deleted, it disappears.
kubectl -n "$NS" delete ingress "$SHOWN" --wait=true --timeout=60s >/dev/null
if eventually "$((TIMEOUT * 2))" not_listed "fc-app-$RUN" && listed "fc-later-$RUN"; then
  ok "the deleted Ingress is no longer listed (and the other still is)"
else
  fail "the deleted Ingress $SHOWN is still listed, or the list went away: $(apps | head -c 300)"
fi

if [ "$failures" -eq 0 ]; then
  echo "functional: forecastle passed"
else
  echo "functional: forecastle failed $failures case(s)" >&2
  exit 1
fi
