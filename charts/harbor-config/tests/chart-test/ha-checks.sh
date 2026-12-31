# shellcheck shell=bash
# The harbor-ha scenario's own cases (story C.4 step 4), sourced by Harbor's
# functional test (images/harbor-core/functional/test.sh) when CHART_NAME is
# harbor-ha, after its own cases, with its helpers (api, crane_pod,
# auth_secret, step_log, ok, fail) and its variables (NS, REG, RELEASE,
# TIMEOUT). harbor-config is the release $RELEASE-config (ha.sh).
#   h1. the bootstrap Job ran to completion: the project products is private,
#       public-docs public, and the robot customer-a exists;
#   h2. the robot, with the secret from its Secret, pulls from products
#       (every blob checked); controls: it may not push there, and may not pull
#       from a project it was given nothing on (functional);
#   h3. the database archives its WAL to S3 (ContinuousArchiving) and its
#       first base backup completed, through the Barman Cloud plugin;
#   h4. the core's database is the CloudNativePG primary: a switchover to a
#       replica, and Harbor is healthy again with the image still there.
CONFIG=$RELEASE-config
DB=$CONFIG-db

# h1.
job=$(kubectl -n "$NS" get jobs -l "app.kubernetes.io/instance=$CONFIG,app.kubernetes.io/component=bootstrap" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -n "$job" ] && kubectl -n "$NS" wait "job/$job" --for=condition=Complete --timeout="$((TIMEOUT * 6))s" >/dev/null 2>&1; then
  ok "harbor-config's bootstrap Job $job ran to completion"
else
  fail "harbor-config's bootstrap Job ${job:-(none)} did not complete: $(kubectl -n "$NS" logs "job/${job:-none}" --tail=10 2>&1 | tr '\n' ' ')"
fi
visibility() { api GET "/api/v2.0/projects/$1" | sed '$d' | jq -r '.metadata.public // empty' 2>/dev/null; }
if [ "$(visibility products)" = false ] && [ "$(visibility public-docs)" = true ]; then
  ok "the bootstrap made the project products private and public-docs public"
else
  fail "the bootstrap's projects: products public=$(visibility products), public-docs public=$(visibility public-docs)"
fi
robots=$(api GET '/api/v2.0/robots?q=name%3Dcustomer-a' | sed '$d')
if jq -e 'length == 1 and .[0].name == "robot$customer-a" and .[0].level == "system" and .[0].duration == -1' <<<"$robots" >/dev/null 2>&1; then
  ok "the bootstrap made the system robot robot\$customer-a, never expiring"
else
  fail "the bootstrap's robot: $(head -c 300 <<<"$robots")"
fi

# h2.
robot_secret=$(kubectl -n "$NS" get secret customer-a-robot -o jsonpath='{.data.secret}' | base64 -d)
auth_secret harbor-robot-login "robot\$customer-a:$robot_secret"
unset robot_secret
PROD=$REG/products/hello
if crane_pod harbor-ha-push harbor-admin-login "$(jq -cn --arg tag "$PROD:1" '[["push", "append", "-f", "/work/layer.tar", "-t", $tag]]')"; then
  ok "admin pushed an image to products"
  if crane_pod harbor-robot-pull harbor-robot-login "$(jq -cn --arg tag "$PROD:1" '[["pull", "validate", "--remote", $tag]]')"; then
    ok "the robot, with the secret from its Secret, pulls from products and every blob matches"
  else
    fail "the robot could not pull from products: $(step_log harbor-robot-pull pull | tail -n 3)"
  fi
else
  fail "admin could not push to products: $(step_log harbor-ha-push push | tail -n 3)"
fi
denied() { # <pod> <steps>: the step failed, as unauthorized or denied
  ! crane_pod "$1" harbor-robot-login "$2" && step_log "$1" step | grep -qiE 'unauthorized|denied|401|403'
}
if denied harbor-robot-push "$(jq -cn --arg tag "$PROD:robot" '[["step", "append", "-f", "/work/layer.tar", "-t", $tag]]')"; then
  ok "control: the pull-only robot may not push to products"
else
  fail "control: the pull-only robot's push to products was not refused: $(step_log harbor-robot-push step | tail -n 3)"
fi
if denied harbor-robot-other "$(jq -cn --arg tag "$REG/functional/hello:1" '[["step", "validate", "--remote", $tag]]')"; then
  ok "control: the robot may not pull from a project it was given nothing on (functional)"
else
  fail "control: the robot's pull from functional was not refused: $(step_log harbor-robot-other step | tail -n 3)"
fi
kubectl -n "$NS" delete pod harbor-ha-push harbor-robot-pull harbor-robot-push harbor-robot-other --ignore-not-found --wait=false >/dev/null 2>&1 || true

# h3.
archiving() {
  kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o json 2>/dev/null |
    jq -e '.status.conditions // [] | any(.type == "ContinuousArchiving" and .status == "True")' >/dev/null
}
backed_up() {
  kubectl -n "$NS" get backups.postgresql.cnpg.io -o json 2>/dev/null |
    jq -e --arg c "$DB" '.items | any(.spec.cluster.name == $c and .status.phase == "completed")' >/dev/null
}
if eventually "$((TIMEOUT * 4))" archiving; then
  ok "the database archives its WAL to S3 through the Barman Cloud plugin (ContinuousArchiving)"
else
  fail "the database does not archive its WAL: $(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o json | jq -c '[.status.conditions[]? | {(.type): .status}] | add')"
fi
if eventually "$((TIMEOUT * 6))" backed_up; then
  ok "the first base backup of the database completed (ScheduledBackup, immediate)"
else
  fail "no completed backup of $DB: $(kubectl -n "$NS" get backups.postgresql.cnpg.io -o json | jq -c '[.items[] | {name: .metadata.name, phase: .status.phase, error: .status.error}]')"
fi

# h4. A switchover: the primary moves to a replica; Harbor follows the -rw Service.
primary=$(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o jsonpath='{.status.currentPrimary}' 2>/dev/null || true)
target=$(kubectl -n "$NS" get pods -l "cnpg.io/cluster=$DB,cnpg.io/instanceRole=replica" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -n "$primary" ] && [ -n "$target" ] &&
  kubectl -n "$NS" patch "clusters.postgresql.cnpg.io/$DB" --subresource=status --type=merge -p "{\"status\":{\"targetPrimary\":\"$target\",\"phase\":\"Switchover in progress\",\"phaseReason\":\"Switching over to $target\"}}" >/dev/null 2>&1; then
  switched() { [ "$(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)" = "$target" ]; }
  if eventually "$((TIMEOUT * 3))" switched && eventually "$((TIMEOUT * 3))" healthy &&
    crane_pod harbor-robot-pull harbor-robot-login "$(jq -cn --arg tag "$PROD:1" '[["pull", "validate", "--remote", $tag]]')"; then
    ok "after a switchover of the database from $primary to $target, Harbor is healthy and the robot still pulls"
  else
    fail "after a switchover of the database from $primary to $target: primary $(kubectl -n "$NS" get "clusters.postgresql.cnpg.io/$DB" -o jsonpath='{.status.currentPrimary}'), Harbor healthy: $(healthy && echo yes || echo no)"
  fi
  kubectl -n "$NS" delete pod harbor-robot-pull --ignore-not-found --wait=false >/dev/null 2>&1 || true
else
  fail "could not ask for a switchover of $DB (primary '${primary:-?}', replica '${target:-?}')"
fi

# Leave nothing behind that the next run's garbage collection would need to
# delete and could not: products/hello shares its blobs and manifest with the
# functional test's image (the same layer), so while it is there a second
# run's collection finds nothing to delete (PR #1007's run, its second pass).
out=$(api DELETE /api/v2.0/projects/products/repositories/hello) || true
case "$(status_of "$out")" in
  200 | 404) ok "products/hello deleted, so a second run starts as the first did" ;;
  *) fail "deleting products/hello answered $(status_of "$out")" ;;
esac
