#!/usr/bin/env bats
# Functional test for Velero's plugin for Microsoft Azure (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has velero server up with this image as its init
# container (which copied the plugin into its plugin directory), and the
# backup location "default", provider velero.io/azure, in the blob container
# "velero" of Azurite (Microsoft's Azure Storage emulator), all in this
# namespace.
#
# Proves the plugin's main job, Velero's object store on Azure Blob storage,
# from inside Velero:
#   - velero server has loaded the plugin: a ServerStatusRequest lists
#     velero.io/azure as an ObjectStore and a VolumeSnapshotter;
#   - the backup location is Available, validated after this run started;
#   - a backup of this namespace's ConfigMap and Secret (picked by the run's
#     label) completes, with both items, and is in the container (the Azure
#     CLI lists it, from the client pod smoke/deploy.sh started);
#   - with both deleted, a restore from that backup completes and both are
#     back, with their data: the plugin read the backup back from the blob
#     store.
# Controls: a backup location with the wrong account key becomes
# Unavailable (Azurite refuses its signature), and a restore from a backup that does not exist
# fails validation. The image under test replaced by one that does nothing,
# Velero has no plugin, and the cases above fail (the smoke test's mutation
# check).
#
# Only this namespace: Velero's Role covers it alone (smoke/deploy.sh), and
# the backup includes no cluster-scoped resource. Re-runnable in the same
# namespace (the smoke test runs it twice, then on a do-nothing stand-in):
# every name carries the run's number, and teardown_file removes what the run
# made, without waiting for finalizers a stand-in would never remove.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  # The velero server this run tests: once a change to its pod (the smoke
  # test's stand-in for the image under test) has rolled out, and the old
  # pod is gone, so that nothing below is answered by the pod before it.
  kubectl -n "$NS" rollout status deployment/velero --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || true
  RUN=$(date +%s)$RANDOM
  STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  export RUN STARTED BACKUP="fn-backup-$RUN" RESTORE="fn-restore-$RUN" MISSING="fn-missing-$RUN"
  export CM="fn-cm-$RUN" SEC="fn-secret-$RUN" STATUS="fn-status-$RUN" BADBSL="fn-badcreds-$RUN"
  # The plugin under test, as Velero names it
  # (velero-plugin-for-microsoft-azure/main.go).
  export PLUGIN=velero.io/azure
  # The backup location smoke/deploy.sh made: its account and Azurite's
  # endpoint, for a second location with the wrong key.
  ACCOUNT=$(kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.spec.config.storageAccount}')
  ENDPOINT=$(kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.spec.config.storageAccountURI}')
  export ACCOUNT ENDPOINT
}

teardown_file() {
  kubectl -n "$NS" delete restores.velero.io "$RESTORE" "$MISSING" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete serverstatusrequests.velero.io "$STATUS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete backupstoragelocations.velero.io "$BADBSL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete secret "$BADBSL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$CM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete secret "$SEC" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# until_phase <kind> <name> <phase>: wait until the Velero object reaches the
# phase; stop early, and say why, on another final phase.
until_phase() {
  local deadline=$(($(date +%s) + TIMEOUT * 2)) got=""
  while :; do
    got=$(kubectl -n "$NS" get "$1" "$2" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$got" = "$3" ] && return 0
    case "$got" in Completed | PartiallyFailed | Failed | FailedValidation)
      echo "$1 $2 is $got, expected $3: $(kubectl -n "$NS" get "$1" "$2" -o jsonpath='{.status}' 2>/dev/null)" >&2
      return 1
      ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "$1 $2 is '${got:-no phase}' after $((TIMEOUT * 2))s, expected $3 (is velero server running?)" >&2
      return 1
    }
    sleep 2
  done
}

# validated <location> <phase>: the backup location has that phase, from a
# validation made since this run started (a phase left by an earlier run, or
# by velero server before the image under test was replaced, does not count).
validated() {
  local status
  status=$(kubectl -n "$NS" get backupstoragelocations.velero.io "$1" -o json 2>/dev/null | jq -c '.status // {}') || return 1
  [ "$(jq -r '.phase // ""' <<<"$status")" = "$2" ] &&
    [ "$(jq -r --arg t "$STARTED" '(.lastValidationTime // "") >= $t' <<<"$status")" = true ]
}

restore() { # <name> <backup>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: velero.io/v1
kind: Restore
metadata:
  name: $1
spec:
  backupName: $2
  includedNamespaces: ["$NS"]
  includedResources: [configmaps, secrets]
  labelSelector:
    matchLabels: { fn-run: "$RUN" }
YAML
}

@test "velero server has loaded the plugin: velero.io/azure as an ObjectStore and a VolumeSnapshotter" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: velero.io/v1
kind: ServerStatusRequest
metadata:
  name: $STATUS
YAML
  run until_phase serverstatusrequests.velero.io "$STATUS" Processed
  assert_success
  run kubectl -n "$NS" get serverstatusrequests.velero.io "$STATUS" -o json
  assert_success
  plugins=$output
  run jq -r --arg p "$PLUGIN" '[.status.plugins[]? | select(.name == $p) | .kind] | sort | join(",")' <<<"$plugins"
  assert_success
  assert_output "ObjectStore,VolumeSnapshotter"
}

@test "the backup location is Available through the plugin, validated since this run started" {
  run eventually "$((TIMEOUT * 2))" validated default Available
  assert_success
}

@test "control: a backup location with the wrong account key becomes Unavailable" {
  [ -n "$ACCOUNT" ] && [ -n "$ENDPOINT" ]
  # A well-formed key (base64), not the account's.
  wrong=$(printf '%s' "not-the-key-$RUN" | base64)
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: $BADBSL
type: Opaque
stringData:
  cloud: |
    AZURE_STORAGE_ACCOUNT_ACCESS_KEY=$wrong
    AZURE_CLOUD_NAME=AzurePublicCloud
---
apiVersion: velero.io/v1
kind: BackupStorageLocation
metadata:
  name: $BADBSL
spec:
  provider: velero.io/azure
  validationFrequency: 5s
  credential: { name: $BADBSL, key: cloud }
  objectStorage: { bucket: velero }
  config:
    storageAccount: $ACCOUNT
    storageAccountKeyEnvVar: AZURE_STORAGE_ACCOUNT_ACCESS_KEY
    storageAccountURI: $ENDPOINT
YAML
  run eventually "$((TIMEOUT * 2))" validated "$BADBSL" Unavailable
  assert_success
}

@test "control: a restore from a backup that does not exist fails validation" {
  run restore "$MISSING" "fn-never-made-$RUN"
  assert_success
  run until_phase restores.velero.io "$MISSING" FailedValidation
  assert_success
  run kubectl -n "$NS" get restores.velero.io "$MISSING" -o jsonpath='{.status.validationErrors}'
  assert_success
  assert_output --partial "fn-never-made-$RUN"
}

@test "a backup of the namespace's ConfigMap and Secret completes, with both" {
  run kubectl -n "$NS" create configmap "$CM" --from-literal=greeting="hello from $RUN"
  assert_success
  run kubectl -n "$NS" create secret generic "$SEC" --from-literal=password="secret-$RUN"
  assert_success
  run kubectl -n "$NS" label configmap "$CM" fn-run="$RUN"
  assert_success
  run kubectl -n "$NS" label secret "$SEC" fn-run="$RUN"
  assert_success
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: $BACKUP
spec:
  storageLocation: default
  includedNamespaces: ["$NS"]
  includedResources: [configmaps, secrets]
  includeClusterResources: false
  labelSelector:
    matchLabels: { fn-run: "$RUN" }
  snapshotVolumes: false
  ttl: 1h0m0s
YAML
  run until_phase backups.velero.io "$BACKUP" Completed
  assert_success
  run kubectl -n "$NS" get backups.velero.io "$BACKUP" -o jsonpath='{.status.progress.itemsBackedUp}'
  assert_success
  assert_output 2
}

@test "the backup is in Azurite's blob container" {
  # The client pod has Azurite's connection string (smoke/deploy.sh).
  run bounded 90 kubectl -n "$NS" exec velero-azure-client -- \
    az storage blob list --container-name velero --prefix "backups/$BACKUP/" --only-show-errors --query "[].name" -o tsv
  assert_success
  assert_output --partial "backups/$BACKUP/$BACKUP.tar.gz"
}

@test "deleted, then restored from the backup: the ConfigMap and the Secret are back, with their data" {
  run kubectl -n "$NS" delete configmap "$CM" --wait=true --timeout=60s
  assert_success
  run kubectl -n "$NS" delete secret "$SEC" --wait=true --timeout=60s
  assert_success
  run kubectl -n "$NS" get configmap "$CM"
  assert_failure
  run restore "$RESTORE" "$BACKUP"
  assert_success
  run until_phase restores.velero.io "$RESTORE" Completed
  assert_success
  run kubectl -n "$NS" get configmap "$CM" -o jsonpath='{.data.greeting}'
  assert_success
  assert_output "hello from $RUN"
  run kubectl -n "$NS" get secret "$SEC" -o jsonpath='{.data.password}'
  assert_success
  assert_output "$(printf '%s' "secret-$RUN" | base64)"
  run kubectl -n "$NS" get configmap "$CM" -o jsonpath='{.metadata.labels.velero\.io/restore-name}'
  assert_success
  assert_output "$RESTORE"
}
