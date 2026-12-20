#!/usr/bin/env bats
# Functional test for lego (ADR-010), in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has started, in the test namespace:
#   - Pebble, Let's Encrypt's ACME test server, behind the Service "pebble";
#   - lego, the image under test, as the pod "lego-http" that waits, behind
#     the Service "lego-http" on port 5002, which is where Pebble validates
#     HTTP-01 challenges.
# lego runs inside that pod, by kubectl exec, so the image under test does the
# work; the test itself uses only kubectl in its own namespace.
#
# What lego is for, each proven by its effect at the CA:
#   - it obtains a certificate for a name, solving the HTTP-01 challenge with
#     its own built-in server (Pebble connects back to lego-http:5002);
#   - the certificate is stored under --path and listed, for that name, issued
#     by Pebble's intermediate CA;
#   - it revokes it: Pebble then refuses to revoke it again (already revoked).
# Controls: a name whose challenge nobody can answer (no Service of that name)
# gets no certificate, and a name the CA's policy forbids (Pebble's
# blocked-domain.example) is refused.
# Every run uses its own --path and account email, so it can run again in the
# same namespace (scripts/smoke-test.sh does, T.2, SA-9845).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export STORE=/tmp/functional-$RUN
  export EMAIL=functional-$RUN@example.com
  export DOMAIN=lego-http.$NS.svc.cluster.local
}

# lego <args...>: lego (/lego, as in upstream's image) in the pod of the
# image under test, stopped after TEST_TIMEOUT.
lego() {
  kubectl -n "$NS" exec lego-http -c lego-http -- timeout "$TIMEOUT" /lego "$@"
}
# acme <args...>: lego with the CA and account flags. --tls-skip-verify:
# Pebble's ACME endpoint has a certificate from Pebble's own test CA, which the
# image does not carry; what lego obtains is checked against Pebble's issuer.
acme() {
  lego "$@" --server https://pebble:14000/dir --tls-skip-verify --path "$STORE" --email "$EMAIL"
}

@test "lego obtains a certificate, solving HTTP-01 with its own server" {
  run acme run --accept-tos -d "$DOMAIN" --http --http.address :5002
  echo "$output"
  [ "$status" -eq 0 ]
  run kubectl -n "$NS" exec lego-http -c lego-http -- test -s "$STORE/certificates/$DOMAIN.crt"
  [ "$status" -eq 0 ]
  run kubectl -n "$NS" exec lego-http -c lego-http -- test -s "$STORE/certificates/$DOMAIN.key"
  [ "$status" -eq 0 ]
}

@test "lego lists the certificate, for the name asked, issued by Pebble" {
  run lego certificates list --path "$STORE" --json
  echo "$output"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e --arg d "$DOMAIN" '[.[] | select(.domains | index($d))] | length == 1'
  echo "$output" | jq -e --arg d "$DOMAIN" '.[] | select(.domains | index($d)) | .issuer | contains("Pebble Intermediate CA")'
  echo "$output" | jq -e --arg d "$DOMAIN" '.[] | select(.domains | index($d)) | .expired == false'
}

@test "lego revokes it, and the CA then refuses to revoke it again" {
  run acme certificates revoke -c "$DOMAIN" --keep
  echo "$output"
  [ "$status" -eq 0 ]
  run acme certificates revoke -c "$DOMAIN" --keep
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"alreadyRevoked"* || "$output" == *"already revoked"* ]]
}

@test "control: a name whose challenge nobody answers gets no certificate" {
  local name=nobody-$RUN.$NS.svc.cluster.local
  run acme run --accept-tos -d "$name" --http --http.address :5002
  echo "$output"
  [ "$status" -ne 0 ]
  run kubectl -n "$NS" exec lego-http -c lego-http -- test -e "$STORE/certificates/$name.crt"
  [ "$status" -ne 0 ]
}

@test "control: a name the CA's policy forbids is refused" {
  run acme run --accept-tos -d blocked-domain.example --http --http.address :5002
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rejectedIdentifier"* || "$output" == *"blocked"* ]]
}
