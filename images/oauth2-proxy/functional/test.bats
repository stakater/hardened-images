#!/usr/bin/env bats
# Functional test for oauth2-proxy (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has oauth2-proxy up behind the Service "oauth2-proxy"
# on 4180, in front of a Prometheus in the same pod, with our Keycloak
# (Service "keycloak") as its OpenID Connect provider, realm "functional".
#
# Proves it does its job, letting only users the provider vouches for reach
# the upstream:
#   - a request with no credentials is redirected to the provider's login
#     page, for this client and back to this proxy's callback, and does not
#     reach the upstream;
#   - a user who logs in through the provider (the browser's way: the
#     proxy's redirect, the provider's login form, the proxy's callback)
#     gets a session cookie, and with it reaches the upstream;
#   - an ID token the provider issued, sent as a bearer token, reaches the
#     upstream.
# Control: the upstream answers inside its pod and nowhere else, so a 200
# can only have come through the proxy; and these are refused, never
# reaching the upstream: the valid token with its claims changed (its
# signature no longer matches), a token signed by another realm of the same
# provider (another issuer, other keys), and a session cookie the proxy did
# not make.
#
# Requests come from a client pod (UBI minimal, curl) with a per-run name.
# Cookies and tokens go to curl on stdin, never in an argument. The client
# pod's root filesystem is read-only, so cookies are carried here, from each
# answer's Set-Cookie headers, not in a curl cookie jar.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PROXY=http://oauth2-proxy:4180
  export ISSUER=http://keycloak:8080/realms/functional
  export OTHER=http://keycloak:8080/realms/other
  # As in smoke/deploy.sh: made up for this test.
  export CLIENT_SECRET=functional-only-client-secret
  export USER_PASSWORD=functional-only-alice-password
  CLIENT=o2p-client-$(date +%s)$RANDOM
  export CLIENT
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" || {
    echo "the client pod did not start" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# req <url> [header] [form data]: from the client pod, one request, no
# redirect followed. Prints the answer's headers (CR removed) and body, then
# the HTTP status on the last line (000 if nothing answered). The header
# ("Cookie: ..." or "Authorization: ...") goes on stdin. With form data (the
# made-up user's name and password), a POST.
req() {
  local data=()
  [ -z "${3:-}" ] || data=(--data-raw "$3")
  printf '%s\n' "${2:-}" | kubectl -n "$NS" exec -i "$CLIENT" -- \
    curl -s -i -m 10 -H @- ${data[@]+"${data[@]}"} -w '\n%{http_code}' "$1" | tr -d '\r' || true
}
status() { tail -n 1 <<<"$1"; }
location() { sed -n 's/^[Ll]ocation: //p' <<<"$1" | head -n 1; }
# cookies <answer>: its Set-Cookie headers as one Cookie header's value,
# leaving out the ones it clears (an empty value). A value may end in "=".
cookies() { sed -n 's/^[Ss]et-[Cc]ookie: \([^;]*\).*/\1/p' <<<"$1" | grep -v '^[^=]*=$' | paste -sd ';' - | sed 's/;/; /g'; }
served() { [ "$(status "$1")" = 200 ] && grep -q '^prometheus_build_info' <<<"$1"; }
# token <realm URL>: an ID token for alice, from that realm's token endpoint.
token() {
  kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 10 -u "oauth2-proxy:$CLIENT_SECRET" \
    -d grant_type=password -d scope=openid -d username=alice --data-urlencode "password=$USER_PASSWORD" \
    "$1/protocol/openid-connect/token" | jq -r '.id_token // ""'
}
b64url() { base64 | tr -d '=\n' | tr '/+' '_-'; }

@test "control: the upstream answers in its pod, and outside the pod only through the proxy" {
  run kubectl -n "$NS" exec deployment/oauth2-proxy -c upstream -- /bin/prometheus --version
  assert_success
  ip=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=oauth2-proxy -o jsonpath='{.items[0].status.podIP}')
  [ -n "$ip" ] || fail "the proxy's pod has no IP"
  run kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ip:9090/metrics"
  [ "$status" -ne 0 ] || fail "the upstream answered from outside its pod ($output), so a 200 would not prove the proxy let it through"
}

@test "no credentials: redirected to the provider's login for this client, and the upstream is not reached" {
  eventually "$TIMEOUT" sh -c "[ \"\$(kubectl -n '$NS' exec '$CLIENT' -- curl -s -m 5 -o /dev/null -w '%{http_code}' '$PROXY/ping')\" = 200 ]" ||
    fail "oauth2-proxy did not answer /ping within ${TIMEOUT}s"
  out=$(req "$PROXY/metrics")
  [ "$(status "$out")" = 302 ] || fail "without credentials: HTTP $(status "$out"), not a 302 to the login"
  loc=$(location "$out")
  [[ "$loc" == "$ISSUER/protocol/openid-connect/auth?"* ]] || fail "redirected to '$loc', not to the provider's login at $ISSUER"
  [[ "$loc" == *"client_id=oauth2-proxy"* ]] || fail "the login redirect does not name the client: $loc"
  run grep -c '^prometheus_build_info' <<<"$out"
  assert_output 0
}

@test "a user who logs in through the provider gets a session cookie, and with it reaches the upstream" {
  # 1. The proxy sends the browser to the provider, with a CSRF cookie of its own.
  out=$(req "$PROXY/metrics")
  login=$(location "$out") proxy_cookies=$(cookies "$out")
  [ -n "$login" ] && [ -n "$proxy_cookies" ] ||
    fail "no redirect to the login, or no CSRF cookie (HTTP $(status "$out"); $(grep -i '^set-cookie' <<<"$out" | cut -c1-60))"
  # 2. The provider's login form.
  out=$(req "$login")
  [ "$(status "$out")" = 200 ] || fail "the provider's login page: HTTP $(status "$out")"
  # The form posts to the realm's login-actions/authenticate, with the HTML
  # entity &amp; between its parameters.
  action=$(grep -o 'action="[^"]*/login-actions/authenticate[^"]*"' <<<"$out" | head -n 1 | sed 's/^action="//; s/"$//; s/&amp;/\&/g')
  [ -n "$action" ] || fail "no login form on the provider's page"
  # 3. The user's name and password; the provider sends the browser back to the proxy.
  out=$(req "$action" "Cookie: $(cookies "$out")" "username=alice&password=$USER_PASSWORD&credentialId=")
  callback=$(location "$out")
  [[ "$callback" == "$PROXY/oauth2/callback?"*"code="* ]] ||
    fail "the provider did not send the user back to the proxy's callback with a code (HTTP $(status "$out"), to '$callback')"
  # 4. The proxy redeems the code with the provider and sets its session cookie.
  out=$(req "$callback" "Cookie: $proxy_cookies")
  [ "$(status "$out")" = 302 ] || fail "the callback: HTTP $(status "$out"), not a redirect back: $(tail -n 5 <<<"$out")"
  session=$(cookies "$out")
  # A session too big for one cookie is split into _oauth2_proxy_0, _1, ...
  grep -Eq '(^|; )_oauth2_proxy(_0)?=' <<<"$session" || fail "the callback set no session cookie: $(grep -i '^set-cookie' <<<"$out" | cut -c1-80)"
  printf '%s' "$session" >"$BATS_FILE_TMPDIR/session"
  # 5. With the session cookie, the upstream.
  out=$(req "$PROXY/metrics" "Cookie: $session")
  served "$out" || fail "with the session cookie: HTTP $(status "$out"), not the upstream's metrics"
  # And who it is: the proxy's own userinfo endpoint names the user.
  out=$(req "$PROXY/oauth2/userinfo" "Cookie: $session")
  assert_equal "$(status "$out")" 200
  grep -q 'alice@functional.invalid' <<<"$out" || fail "the session is not alice's: $(tail -n 2 <<<"$out")"
}

@test "control: a session cookie the proxy did not make is refused" {
  [ -s "$BATS_FILE_TMPDIR/session" ] || fail "no session from the login case to forge from"
  # The real cookie's name, with a value of the same shape that the proxy's
  # secret did not sign.
  forged=$(head -c 96 /dev/urandom | b64url)
  out=$(req "$PROXY/metrics" "Cookie: _oauth2_proxy=$forged|$(date +%s)|$(head -c 32 /dev/urandom | b64url)")
  ! served "$out" || fail "the upstream was reached with a forged cookie"
  [ "$(status "$out")" = 302 ] || fail "with a forged cookie: HTTP $(status "$out"), not a 302 to the login"
}

@test "an ID token from the provider, as a bearer token, reaches the upstream" {
  id_token=$(token "$ISSUER")
  [[ "$id_token" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] || fail "the provider issued no ID token for alice"
  printf '%s\n' "$id_token" >"$BATS_FILE_TMPDIR/id_token" # read needs the newline
  out=$(req "$PROXY/metrics" "Authorization: Bearer $id_token")
  served "$out" || fail "with a valid bearer token: HTTP $(status "$out"), not the upstream's metrics"
}

@test "control: the same token with its claims changed is refused" {
  [ -s "$BATS_FILE_TMPDIR/id_token" ] || fail "no token from the case before to forge from"
  IFS=. read -r head _ sig <"$BATS_FILE_TMPDIR/id_token"
  claims=$(jq -nc --arg iss "$ISSUER" '{ iss: $iss, aud: "oauth2-proxy", sub: "mallory", email: "mallory@functional.invalid",
    email_verified: true, iat: now | floor, exp: (now + 600 | floor) }' | b64url)
  out=$(req "$PROXY/metrics" "Authorization: Bearer $head.$claims.$sig")
  ! served "$out" || fail "the upstream was reached with a token whose signature does not match its claims"
  [[ "$(status "$out")" =~ ^(302|401|403)$ ]] || fail "with a forged token: HTTP $(status "$out"), not refused"
}

@test "control: a token signed by another realm of the provider is refused" {
  other=$(token "$OTHER")
  [ -n "$other" ] || fail "the other realm issued no token, so this case would test nothing"
  out=$(req "$PROXY/metrics" "Authorization: Bearer $other")
  ! served "$out" || fail "the upstream was reached with a token from another issuer"
  [[ "$(status "$out")" =~ ^(302|401|403)$ ]] || fail "with another issuer's token: HTTP $(status "$out"), not refused"
}
