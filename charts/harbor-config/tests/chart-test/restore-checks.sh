# shellcheck shell=bash
# The harbor-restore scenario's own cases (the owner's key use case 3,
# 2027-01-02), sourced by Harbor's functional test (images/harbor-core/
# functional/test.sh) when CHART_NAME is harbor-restore, after its own cases,
# with its helpers (api, crane_pod, healthy, eventually, ok, fail, step_log)
# and variables (NS, REG, REPO, RELEASE, TIMEOUT). harbor-config is the
# release $RELEASE-config (ha.sh), its database the CloudNativePG Cluster
# $RELEASE-config-db, backed up to S3 by the Barman Cloud plugin.
#   r1. a base backup taken after the functional test's push completes;
#   r2. the database is lost: the Cluster is deleted, with its volumes.
#       Control: Harbor then cannot make a project;
#   r3. a new Cluster of the same name is recovered from that backup in S3
#       (bootstrap.recovery through the plugin; its own WAL archived under a
#       new serverName, as CloudNativePG requires an empty archive), with the
#       owner's password Harbor already holds;
#   r4. Harbor is healthy again, and the image pushed before the loss pulls
#       with the same digest, every blob checked.
# The functional test's second run finds the recovered Cluster and checks
# Harbor on it, without a second recovery.
CONFIG=$RELEASE-config
DB=$CONFIG-db
PLUGIN=barman-cloud.cloudnative-pg.io

# Leave nothing a second run's garbage collection would need to delete and
# could not: restore:1 shares its layer with the functional test's image, so
# while it is there a second run's collection finds nothing to delete (as
# ha-checks.sh's products/hello, PR #1007; here PR #1059's run).
restore_tidy() {
  kubectl -n "$NS" delete pod harbor-restore-push harbor-restore-pull --ignore-not-found --wait=false >/dev/null 2>&1 || true
  api DELETE "/api/v2.0/projects/$PROJECT/repositories/restore" >/dev/null 2>&1 || true
}
# An image of its own, pushed now, so the case does not depend on what the
# functional test's earlier cases left.
RIMG=$REG/$PROJECT/restore:1
crane_pod harbor-restore-push harbor-admin-login "$(jq -cn --arg tag "$RIMG" '[["push", "append", "-f", "/work/layer.tar", "-t", $tag]]')" ||
  fail "could not push $RIMG before the restore: $(step_log harbor-restore-push push | tail -n 2 | tr '\n' ' ')"
cluster_json=$(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o json 2>/dev/null || true)
store=$(jq -r '.spec.plugins[0].parameters.barmanObjectName // empty' <<<"$cluster_json" 2>/dev/null || true)
server=$(jq -r --arg db "$DB" '.spec.plugins[0].parameters.serverName // $db' <<<"$cluster_json" 2>/dev/null || true)
before=$(api GET "/api/v2.0/projects/$PROJECT/repositories/restore/artifacts/1" | sed '$d' | jq -r '.digest // empty' 2>/dev/null || true)
if [ -z "$cluster_json" ] || [ -z "$store" ] || [ -z "$before" ]; then
  fail "the restore cannot start: Cluster $DB '${cluster_json:+found}', its object store '$store', $RIMG '$before'"
  return 0
fi
# The functional test's second run, on the same install: this namespace's
# database is already the one recovered from S3. Restoring it again would
# take the time of a second recovery, past the re-test's limit (PR #1059's
# run); the second run checks the recovered Cluster serves Harbor.
if jq -e '.spec.bootstrap.recovery != null' <<<"$cluster_json" >/dev/null 2>&1; then
  if eventually "$((TIMEOUT * 2))" healthy &&
    crane_pod harbor-restore-pull harbor-admin-login "$(jq -cn --arg tag "$RIMG" '[["pull", "validate", "--remote", $tag]]')"; then
    ok "the database here is the one recovered from S3 by the first run: Harbor is healthy on it and $RIMG pulls"
  else
    fail "on the recovered database Harbor is not healthy, or $RIMG does not pull"
  fi
  restore_tidy
  return 0
fi

# r1.
bk=$DB-before-restore-$(date +%s)
jq -n --arg n "$bk" --arg c "$DB" --arg p "$PLUGIN" \
  '{ apiVersion: "postgresql.cnpg.io/v1", kind: "Backup", metadata: { name: $n },
     spec: { cluster: { name: $c }, method: "plugin", pluginConfiguration: { name: $p } } }' |
  kubectl -n "$NS" apply -f - >/dev/null
backup_done() { [ "$(kubectl -n "$NS" get "backups.postgresql.cnpg.io/$bk" -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
if eventually "$((TIMEOUT * 6))" backup_done; then
  ok "a base backup of $DB taken after $RIMG was pushed completed ($bk, server $server)"
else
  fail "the backup $bk did not complete: $(kubectl -n "$NS" get "backups.postgresql.cnpg.io/$bk" -o jsonpath='{.status.phase} {.status.error}' 2>&1)"
  return 0
fi

# r2. The owner's Secret is the Cluster's and goes with it: keep its password.
app=$(kubectl -n "$NS" get secret "$DB-app" -o json 2>/dev/null |
  jq -c '{ apiVersion: "v1", kind: "Secret", type: .type, metadata: { name: .metadata.name }, data: .data }' 2>/dev/null || true)
kubectl -n "$NS" delete "clusters.postgresql.cnpg.io/$DB" --wait=true --timeout="$((TIMEOUT * 3))s" >/dev/null 2>&1 ||
  fail "the Cluster $DB could not be deleted"
# Harbor serves its project list from its cache, so a read can still answer
# with the database gone (PR #1059's run); a write cannot.
probe=restore-probe-$(date +%s)
no_db() {
  out=$(api POST /api/v2.0/projects "{\"project_name\": \"$probe\", \"metadata\": {\"public\": \"false\"}}" 2>/dev/null) || return 0
  [ "$(status_of "$out")" != 201 ]
}
if eventually "$((TIMEOUT * 2))" no_db; then
  ok "control: with the Cluster $DB deleted, Harbor cannot make a project (no database)"
else
  fail "control: with the Cluster $DB deleted, Harbor still made the project $probe"
fi

# r3.
[ -z "$app" ] || kubectl -n "$NS" apply -f - <<<"$app" >/dev/null
new_server=$DB-restore-$(date +%s)
jq --arg s "$server" --arg ns "$new_server" --arg p "$PLUGIN" --arg store "$store" '
  { apiVersion, kind, metadata: { name: .metadata.name, labels: .metadata.labels },
    spec: (.spec
      | .bootstrap = { recovery: { source: "origin", database: (.bootstrap.initdb.database // .bootstrap.recovery.database),
                                   owner: (.bootstrap.initdb.owner // .bootstrap.recovery.owner) } }
      | .externalClusters = [ { name: "origin", plugin: { name: $p, parameters: { barmanObjectName: $store, serverName: $s } } } ]
      | .plugins[0].parameters.serverName = $ns) }
  | .spec.bootstrap.recovery.secret.name = (.metadata.name + "-app")' <<<"$cluster_json" |
  kubectl -n "$NS" apply -f - >/dev/null || fail "the recovered Cluster $DB was refused"
db_ready() { kubectl -n "$NS" wait "clusters.postgresql.cnpg.io/$DB" --for=condition=Ready --timeout=5s >/dev/null 2>&1; }
if eventually "$((TIMEOUT * 10))" db_ready; then
  ok "a new Cluster $DB recovered from the backup in S3 (server $server) is Ready, its own WAL archived as $new_server"
else
  fail "the recovered Cluster $DB did not become Ready: $(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o jsonpath='{.status.phase}: {.status.phaseReason}' 2>&1)"
fi

# r4.
if eventually "$((TIMEOUT * 3))" healthy &&
  [ "$(api GET "/api/v2.0/projects/$PROJECT/repositories/restore/artifacts/1" | sed '$d' | jq -r '.digest // empty' 2>/dev/null)" = "$before" ] &&
  crane_pod harbor-restore-pull harbor-admin-login "$(jq -cn --arg tag "$RIMG" '[["pull", "validate", "--remote", $tag]]')"; then
  ok "after the restore Harbor is healthy, lists $RIMG with the digest it had ($before), and it pulls with every blob matching"
else
  fail "after the restore: Harbor healthy $(healthy && echo yes || echo no), $RIMG now '$(api GET "/api/v2.0/projects/$PROJECT/repositories/restore/artifacts/1" | sed '$d' | jq -r '.digest // empty' 2>/dev/null)', was '$before'"
fi
kubectl -n "$NS" delete "backups.postgresql.cnpg.io/$bk" --ignore-not-found --wait=false >/dev/null 2>&1 || true
restore_tidy
