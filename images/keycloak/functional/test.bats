#!/usr/bin/env bats
# Functional test for keycloak (ADR-010, story L.3). Run by scripts/smoke-test.sh
# after smoke/deploy.sh started Keycloak (production mode) against PostgreSQL.
#
# Proves Keycloak does its job, an OpenID Connect provider:
#   - the admin API answers an administrator's token;
#   - it creates a realm, a confidential client and a user;
#   - it issues the user a token (password grant) and the client one (client
#     credentials), and accepts them back (userinfo, introspection);
#   - the realm is stored in PostgreSQL and survives a restart of Keycloak;
#   - the admin console built here is served.
# Controls: a wrong password and a wrong client secret are refused, userinfo
# without a token is refused, and a client a token is not meant for is told
# nothing about it. The smoke test also runs it a second
# time, then with the image replaced by one that does nothing, where it must
# fail. Names and passwords are made up for this test (smoke/deploy.sh).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export KC=http://keycloak:8080
  export REALM=functional
  export CLIENT=functional-client
  export OTHER_CLIENT=functional-other-client
  export SECRET=functional-only-client-secret
  export USER_NAME=functional-user
  export USER_PASSWORD=functional-only-user-password
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" keycloak-client "${TEST_RUN_AS_USER:-}" || {
    echo "the client pod (UBI minimal, curl) did not start" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "${TEST_NAMESPACE:?}" delete pod keycloak-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# kc <curl arguments...>: curl from inside the namespace; prints the body,
# then the HTTP status on its own last line.
kc() { kubectl -n "$NS" exec keycloak-client -- curl -sS --max-time 30 -w '\n%{http_code}' "$@"; }
status() { tail -n 1 <<<"$1"; }
body() { sed '$d' <<<"$1"; }
# token <realm> <form fields...>: the access token of a token request, or nothing.
token() {
  local realm=$1 out
  shift
  out=$(kc -X POST "$KC/realms/$realm/protocol/openid-connect/token" "$@") || return 1
  [ "$(status "$out")" = 200 ] || return 1
  body "$out" | jq -er .access_token
}
admin_token() { token master -d grant_type=password -d client_id=admin-cli -d username=functional-admin -d password=functional-only-password; }
# admin <method> <path> [json]: the admin REST API, with an administrator's token.
admin() {
  local t
  t=$(admin_token) || return 1
  kc -X "$1" "$KC/admin/realms$2" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' ${3:+-d "$3"}
}

@test "the admin API answers an administrator's token" {
  run admin GET ""
  assert_success
  assert_equal "$(status "$output")" 200
  run jq -r '.[].realm' <<<"$(body "$output")"
  assert_line master
}

@test "it creates a realm, a confidential client and a user (again on a second run)" {
  admin DELETE "/$REALM" >/dev/null || true
  run admin POST "" "$(jq -nc --arg r "$REALM" '{ realm: $r, enabled: true }')"
  assert_equal "$(status "$output")" 201
  run admin POST "/$REALM/clients" "$(jq -nc --arg c "$CLIENT" --arg s "$SECRET" '{
    clientId: $c, enabled: true, publicClient: false, secret: $s,
    directAccessGrantsEnabled: true, serviceAccountsEnabled: true, standardFlowEnabled: false,
    protocolMappers: [ { name: "audience", protocol: "openid-connect", protocolMapper: "oidc-audience-mapper",
      config: { "included.client.audience": $c, "access.token.claim": "true", "introspection.token.claim": "true" } } ] }')"
  assert_equal "$(status "$output")" 201
  # Another client, which no token is meant for.
  run admin POST "/$REALM/clients" "$(jq -nc --arg c "$OTHER_CLIENT" --arg s "$SECRET" '{
    clientId: $c, enabled: true, publicClient: false, secret: $s, standardFlowEnabled: false }')"
  assert_equal "$(status "$output")" 201
  run admin POST "/$REALM/users" "$(jq -nc --arg u "$USER_NAME" --arg p "$USER_PASSWORD" '{
    username: $u, enabled: true, email: ($u + "@example.invalid"), emailVerified: true,
    firstName: "Functional", lastName: "User", requiredActions: [],
    credentials: [ { type: "password", value: $p, temporary: false } ] }')"
  assert_equal "$(status "$output")" 201
}

@test "control: a wrong password and a wrong client secret are refused" {
  run kc -X POST "$KC/realms/$REALM/protocol/openid-connect/token" -d grant_type=password -d client_id="$CLIENT" \
    -d client_secret="$SECRET" -d username="$USER_NAME" -d password=not-the-password
  # 400, not 401, since 26.6.0 (its upgrading guide; OAuth 2.0, RFC 6749 5.2).
  assert_equal "$(status "$output")" 400
  assert_equal "$(body "$output" | jq -r .error)" invalid_grant
  run kc -X POST "$KC/realms/$REALM/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id="$CLIENT" \
    -d client_secret=not-the-secret
  assert_equal "$(status "$output")" 401
  run kc "$KC/realms/$REALM/protocol/openid-connect/userinfo"
  assert_equal "$(status "$output")" 401
}

@test "it issues the user a token, and accepts it back (userinfo, introspection)" {
  t=$(token "$REALM" -d grant_type=password -d client_id="$CLIENT" -d client_secret="$SECRET" \
    -d username="$USER_NAME" -d password="$USER_PASSWORD" -d scope=openid)
  [ -n "$t" ] || fail "no token for the user with the right password"
  run kc "$KC/realms/$REALM/protocol/openid-connect/userinfo" -H "Authorization: Bearer $t"
  assert_equal "$(status "$output")" 200
  assert_equal "$(body "$output" | jq -r .preferred_username)" "$USER_NAME"
  run kc -X POST "$KC/realms/$REALM/protocol/openid-connect/token/introspect" -u "$CLIENT:$SECRET" -d token="$t"
  assert_equal "$(status "$output")" 200
  assert_equal "$(body "$output" | jq -r .active)" true
  assert_equal "$(body "$output" | jq -r .username)" "$USER_NAME"
  # Control: since 26.6.2 only a client in the token's audience may introspect it.
  run kc -X POST "$KC/realms/$REALM/protocol/openid-connect/token/introspect" -u "$OTHER_CLIENT:$SECRET" -d token="$t"
  assert_equal "$(status "$output")" 200
  assert_equal "$(body "$output" | jq -r .active)" false
}

@test "it issues the client a token (client credentials)" {
  t=$(token "$REALM" -d grant_type=client_credentials -d client_id="$CLIENT" -d client_secret="$SECRET")
  [ -n "$t" ] || fail "no token for the client with its secret"
  run kc -X POST "$KC/realms/$REALM/protocol/openid-connect/token/introspect" -u "$CLIENT:$SECRET" -d token="$t"
  assert_equal "$(body "$output" | jq -r .active)" true
}

@test "the realm is stored in PostgreSQL, and survives a restart of Keycloak" {
  run kubectl -n "$NS" exec postgres -- psql -U keycloak -d keycloak -tAc "select name from realm where name = '$REALM'"
  assert_output "$REALM"
  restart_pod "$NS" keycloak "$((TIMEOUT * 5))" || fail "Keycloak did not become ready again within $((TIMEOUT * 5))s of a restart"
  eventually "$TIMEOUT" token "$REALM" -d grant_type=password -d client_id="$CLIENT" -d client_secret="$SECRET" \
    -d username="$USER_NAME" -d password="$USER_PASSWORD" >/dev/null ||
    fail "after a restart, the user's password no longer gives a token"
}

@test "the admin console built here is served" {
  run kc "$KC/admin/master/console/"
  assert_equal "$(status "$output")" 200
  script=$(body "$output" | grep -o 'src="[^"]*\.js"' | head -n 1 | sed 's/^src="//; s/"$//')
  [ -n "$script" ] || fail "the admin console page names no script"
  case "$script" in http*) url=$script ;; *) url="$KC$script" ;; esac
  run kc -o /dev/null "$url"
  assert_equal "$(status "$output")" 200
}
