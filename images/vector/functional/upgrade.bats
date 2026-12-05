#!/usr/bin/env bats
# Upgrade test for vector (story T.2 step 2, story L.1, ADR-010): the previous
# published release (TEST_PREVIOUS_IMAGE) accepts audit events while its S3
# sink cannot be reached, and keeps them in its disk buffer on a persistent
# volume. The pod is then started from this build (TEST_IMAGE) on the same
# volume, with the store up, and must deliver those events.
# Run by scripts/smoke-test.sh after the functional test, once a previous
# release exists (the first release says "not run"). The pods come from
# smoke/deploy.sh, under their own name. Re-runnable: every name carries this
# run's number.
# Control: the store holds nothing of this run before this build starts.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export PREVIOUS=${TEST_PREVIOUS_IMAGE:?TEST_PREVIOUS_IMAGE must be set}
  export NEW=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN="up-$(date +%s)$RANDOM"
  export RUN
  export NAME="vector-$RUN"
  export CLAIM="$NAME-data"
  export WAIT=${TEST_TIMEOUT:-90}
  export DEPLOY="$BATS_TEST_DIRNAME/../smoke/deploy.sh"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $CLAIM
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML
}

teardown_file() {
  kubectl -n "$NS" delete pod "$NAME" "$NAME-s3" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$CLAIM" service "$NAME-s3" configmap "$NAME-config" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# deploy <part> <image>: part of smoke/deploy.sh under this run's name, with
# Vector's data directory on the claim. Its "ok" lines are shown only if it fails.
deploy() {
  if ! VECTOR_SMOKE_NAME="$NAME" VECTOR_DATA_CLAIM="$CLAIM" VECTOR_PART="$1" TEST_IMAGE="$2" \
    "$DEPLOY" >"$BATS_FILE_TMPDIR/deploy.log" 2>&1; then
    sed 's/^/# /' "$BATS_FILE_TMPDIR/deploy.log"
    return 1
  fi
}
vector_image() { kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'; }
delivered() { kubectl -n "$NS" exec "$NAME-s3" -- sh -c "find /data/audit -path '*/$RUN/*' -type f -exec cat {} +"; }
count() { delivered | grep -c . || true; }

@test "the previous release runs Vector with its data directory on a persistent volume, its S3 store not there" {
  run deploy vector "$PREVIOUS"
  assert_success
  run vector_image
  assert_output "$PREVIOUS"
}

@test "the previous release accepts events into its disk buffer while the store is down" {
  {
    printf '{"run":"%s","id":1,"level":"info","user":"alice"}\n' "$RUN"
    printf '{"run":"%s","id":2,"level":"info","user":"bob"}\n' "$RUN"
  } >"$BATS_FILE_TMPDIR/events.ndjson"
  # Acknowledged once the events are in the disk buffer: they cannot be sent.
  run kubectl create --raw "/api/v1/namespaces/$NS/pods/$NAME:8080/proxy/" -f "$BATS_FILE_TMPDIR/events.ndjson"
  assert_success
}

@test "control: with the store started, nothing of this run is in it before this build runs" {
  run kubectl -n "$NS" delete pod "$NAME" --wait=true --timeout=120s
  assert_success
  run deploy store "$NEW"
  assert_success
  run count
  assert_success
  assert_output 0
}

@test "started from this build on the same volume, Vector is up" {
  run deploy vector "$NEW"
  assert_success
  run vector_image
  assert_output "$NEW"
}

@test "this build delivers the events the previous release buffered" {
  local deadline=$(($(date +%s) + WAIT))
  while [ "$(date +%s)" -lt "$deadline" ] && [ "$(count)" -lt 2 ]; do sleep 2; done
  run jq -sc 'sort_by(.id) | map([.id, .user])' <<<"$(delivered)"
  assert_output '[[1,"ALICE"],[2,"BOB"]]'
}
