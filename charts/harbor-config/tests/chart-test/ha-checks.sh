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
#       replica, and Harbor is healthy again with the image still there;
#   h5. on OpenShift, the tls-route scenario: the Routes, TLS verified against
#       the test's CA (control: no CA is refused), a pull through the Route.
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

# h5. On OpenShift, the tls-route scenario (plan step 7): harbor-config's
# Routes are admitted; through the cluster's router (its internal Service,
# which a client in the cluster reaches as the outside does through the load
# balancer), Harbor answers over TLS verified against the test's own CA only;
# control: with no CA, the certificate is refused (curl's exit 60); and the
# manifest of products/hello:1 (h2's image) reads back through the Route, with
# an admin token, with the same digest as from the core's Service. kind has no router: there this says so.
if kubectl get --raw /apis/route.openshift.io/v1 >/dev/null 2>&1; then
  sel="app.kubernetes.io/instance=$CONFIG"
  HOST=$(kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)
  admitted() {
    kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o json 2>/dev/null |
      jq -e '(.items | length) >= 5 and all(.items[]; any(.status.ingress[]?.conditions[]?; .type == "Admitted" and .status == "True"))' >/dev/null
  }
  if [ -n "$HOST" ] && eventually "$((TIMEOUT * 2))" admitted; then
    ok "OpenShift: harbor-config's Routes for $HOST (the portal and the core's paths) are admitted by the router"
  else
    fail "OpenShift: harbor-config's Routes are not all admitted: $(kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o json 2>/dev/null | jq -c '[.items[] | {(.metadata.name): [.status.ingress[]?.conditions[]? | "\(.type)=\(.status) \(.message // "")"]}]')"
  fi
  # A client with the test's CA mounted (its Secret, key ca.crt), under the
  # same restrictions as the functional test's own client. One left by a
  # first run may still be terminating: wait until it is gone.
  kubectl -n "$NS" delete pod harbor-route-client --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  jq -n --arg image "$UBI" --arg uid "$UID_" --arg ca "$RELEASE-test-ca" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: "harbor-route-client" },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      volumes: [ { name: "ca", secret: { secretName: $ca, items: [ { key: "ca.crt", path: "ca.crt" } ] } } ],
      containers: [ { name: "client", image: $image, command: [ "sleep", "3600" ],
        volumeMounts: [ { name: "ca", mountPath: "/ca", readOnly: true } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null 2>&1 || true
  kubectl -n "$NS" wait --for=condition=Ready pod/harbor-route-client --timeout=120s >/dev/null 2>&1 ||
    fail "OpenShift: the client with the test's CA did not start: $(kubectl -n "$NS" get pod harbor-route-client -o jsonpath='{.status.containerStatuses[0].state}' 2>&1)"
  router() { # <curl args...>: curl from the client to $HOST through the cluster's router
    bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-route-client -- curl -sS --max-time 20 \
      --connect-to "$HOST:443:router-internal-default.openshift-ingress.svc:443" "$@"
  }
  pong() { router --cacert /ca/ca.crt -f "https://$HOST/api/v2.0/ping" 2>/dev/null | grep -q Pong; }
  if eventually "$((TIMEOUT * 2))" pong; then
    ok "OpenShift: through the Route, over TLS verified against the test's own CA only, Harbor answers (https://$HOST/api/v2.0/ping)"
  else
    fail "OpenShift: no answer through the Route with the test's CA: $(router --cacert /ca/ca.crt "https://$HOST/api/v2.0/ping" 2>&1 | tail -n 2 | tr '\n' ' ')"
  fi
  rc=0
  router -o /dev/null "https://$HOST/api/v2.0/ping" >/dev/null 2>&1 || rc=$?
  if [ "$rc" = 60 ]; then
    ok "control: a client that does not trust the test's CA is refused the Route's certificate (curl exit 60)"
  else
    fail "control: a client with no CA got exit $rc through the Route, not 60 (certificate refused)"
  fi
  token=$(bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -fsS --max-time 20 -u "$ADMIN" \
    "$CORE/service/token?service=harbor-registry&scope=repository:products/hello:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null || true)
  accept='application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  digest_of() { tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'; }
  inside=$(bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -fsS --max-time 20 -o /dev/null -D - \
    -H "Authorization: Bearer $token" -H "Accept: $accept" "$CORE/v2/products/hello/manifests/1" 2>/dev/null | digest_of || true)
  outside=$(router --cacert /ca/ca.crt -fsS -o /dev/null -D - -H "Authorization: Bearer $token" -H "Accept: $accept" \
    "https://$HOST/v2/products/hello/manifests/1" 2>/dev/null | digest_of || true)
  unset token
  kubectl -n "$NS" delete pod harbor-route-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ -n "$inside" ] && [ "$inside" = "$outside" ]; then
    ok "OpenShift: products/hello:1 pulls through the Route, over verified TLS, with the same digest as from the core ($outside)"
  else
    fail "OpenShift: products/hello:1 through the Route is '$outside', from the core '$inside'"
  fi
else
  echo "skip - h5, the tls-route scenario: kind has no router (no Route API); it runs on OpenShift (plan step 7)"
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
