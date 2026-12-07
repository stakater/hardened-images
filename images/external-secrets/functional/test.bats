#!/usr/bin/env bats
# Functional test for External Secrets Operator (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has it up with this image as its
# controller, webhook and cert-controller.
#
# Proves the image's jobs, with a store that needs no network (the fake
# provider, whose secrets are in the SecretStore itself):
#   - the controller syncs: an ExternalSecret makes a Secret holding the
#     store's value, and a value rendered from it by a template;
#   - it keeps syncing: when the value in the store changes, the Secret
#     follows;
#   - a generator runs: a Password generator fills a Secret with a password;
#   - the webhook validates: an ExternalSecret with a duplicate key is refused
#     with the webhook's own message (the CRD schema has no such rule).
# Control: the Secret does not exist before it is asked for.
#
# Re-runnable in the same namespace (the smoke test runs it twice, then on a
# do-nothing stand-in): every name and value carries the run's number, and
# teardown_file removes what the run made, without waiting for finalizers a
# stand-in would never remove.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN STORE="fn-store-$RUN" ES="fn-sync-$RUN" GEN="fn-password-$RUN" PW="fn-pw-$RUN" BAD="fn-bad-$RUN"
}

teardown_file() {
  kubectl -n "$NS" delete externalsecrets.external-secrets.io "$ES" "$PW" "$BAD" --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl -n "$NS" delete secretstores.external-secrets.io "$STORE" --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl -n "$NS" delete passwords.generators.external-secrets.io "$GEN" --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl -n "$NS" delete secret "$ES" "$PW" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

ready() { # <kind/name>: wait until Ready; on failure say why
  if ! kubectl -n "$NS" wait "$1" --for=condition=Ready --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
    kubectl -n "$NS" get "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
    return 1
  fi
}

secret_value() { # <secret> <key>: the decoded value, empty if none
  kubectl -n "$NS" get secret "$1" -o json 2>/dev/null | jq -r --arg k "$2" '.data[$k] // empty | @base64d'
}

until_value() { # <secret> <key> <expected>: wait until the Secret holds it
  local deadline=$(($(date +%s) + TIMEOUT)) got=""
  while :; do
    got=$(secret_value "$1" "$2")
    [ "$got" = "$3" ] && return 0
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "secret $1 key $2 is '$got', expected '$3'" >&2
      return 1
    }
    sleep 2
  done
}

store() { # <value>: the fake store, holding <value> under the run's key
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: $STORE
spec:
  provider:
    fake:
      data:
        - key: fn-key-$RUN
          value: $1
YAML
}

@test "control: the Secret does not exist yet" {
  run kubectl -n "$NS" get secret "$ES"
  assert_failure
}

@test "an ExternalSecret makes a Secret with the store's value, and a value templated from it" {
  run store "first-$RUN"
  assert_success
  run ready "secretstore.external-secrets.io/$STORE"
  assert_success
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: $ES
spec:
  refreshInterval: 2s
  secretStoreRef:
    kind: SecretStore
    name: $STORE
  target:
    name: $ES
    template:
      mergePolicy: Merge
      data:
        greeting: "hello {{ .value }}"
  data:
    - secretKey: value
      remoteRef:
        key: fn-key-$RUN
YAML
  run ready "externalsecret.external-secrets.io/$ES"
  assert_success
  run until_value "$ES" value "first-$RUN"
  assert_success
  run until_value "$ES" greeting "hello first-$RUN"
  assert_success
}

@test "when the value in the store changes, the Secret follows" {
  run store "second-$RUN"
  assert_success
  run until_value "$ES" value "second-$RUN"
  assert_success
  run until_value "$ES" greeting "hello second-$RUN"
  assert_success
}

@test "a Password generator fills a Secret with a password of the asked length" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: $GEN
spec:
  length: 37
  digits: 5
  symbols: 0
  noUpper: false
  allowRepeat: true
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: $PW
spec:
  refreshInterval: "0"
  target:
    name: $PW
  dataFrom:
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: Password
          name: $GEN
YAML
  run ready "externalsecret.external-secrets.io/$PW"
  assert_success
  password=$(secret_value "$PW" password)
  [ "${#password}" -eq 37 ] || {
    echo "password has length ${#password}, expected 37" >&2
    false
  }
}

@test "the webhook refuses an ExternalSecret with a duplicate key" {
  run kubectl -n "$NS" apply -f - <<YAML
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: $BAD
spec:
  secretStoreRef:
    kind: SecretStore
    name: $STORE
  data:
    - secretKey: same
      remoteRef:
        key: fn-key-$RUN
    - secretKey: same
      remoteRef:
        key: fn-key-$RUN
YAML
  assert_failure
  assert_output --partial "duplicate secretKey found: same"
}
