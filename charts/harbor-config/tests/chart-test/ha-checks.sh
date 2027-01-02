# shellcheck shell=bash
# The harbor-ha scenario's own cases (story C.4 step 4), sourced by Harbor's
# functional test (images/harbor-core/functional/test.sh) when CHART_NAME is
# harbor-ha, after its own cases, with its helpers (api, crane_pod,
# auth_secret, step_log, ok, fail) and its variables (NS, REG, RELEASE,
# TIMEOUT). harbor-config is the release $RELEASE-config (ha.sh).
#   h1. harbor-config's resources, applied by provider-upjet-harbor (control:
#       none is Ready before the provider has a login): the project products
#       is private, public-docs public, and the robot customer-a exists;
#   h2. the robot, with the secret from its Secret, pulls from products
#       (every blob checked); controls: it may not push there, and may not pull
#       from a project it was given nothing on (functional);
#   h3. the database archives its WAL to S3 (ContinuousArchiving) and its
#       first base backup completed, through the Barman Cloud plugin;
#   h4. the core's database is the CloudNativePG primary: a switchover to a
#       replica, and Harbor is healthy again with the image still there;
#   h5. on OpenShift, the tls-route scenario: the Routes, TLS verified against
#       the test's CA (control: no CA is refused), a pull through the Route,
#       and a login, push and pull through it (controls: a wrong password, an
#       anonymous push);
#   h6. the Valkey master killed: Sentinel promotes another, Harbor is
#       healthy, push and pull work;
#   h7. scanning with the database from a registry in the namespace (control:
#       with it empty the scan ends in Error).
CONFIG=$RELEASE-config
DB=$RELEASE-db
# The functional test runs twice on one install (the smoke test's second
# pass). The disruptive and slow cases (h4 switchover, h6 cache failover, h7
# scanning) run on the first pass only, and the second says so: with
# Crossplane and the provider, both passes of all of them did not fit in
# the re-test's time (PR #1078's run). The marker is a ConfigMap this file
# makes when the first pass ends.
first_pass=1
kubectl -n "$NS" get configmap harbor-ha-first-pass >/dev/null 2>&1 && first_pass=""

# h1. harbor-config's resources, applied by provider-upjet-harbor.
#   control: before the provider's login exists, no Project is Ready (the
#   resources are what make the projects, not something else);
#   then the login Secret (harbor-provider, JSON username and password, from
#   the admin password charts/harbor generated), and every Project and the
#   robot Account become Ready.
cr_ready() { # <kind>: every object of that kind of harbor-config's is Ready and Synced
  kubectl -n "$NS" get "$1" -l "app.kubernetes.io/instance=$CONFIG" -o json 2>/dev/null |
    jq -e '(.items | length) > 0 and all(.items[]; [.status.conditions[]? | select((.type == "Ready" or .type == "Synced") and .status == "True")] | length == 2)' >/dev/null
}
if kubectl -n "$NS" get secret harbor-provider >/dev/null 2>&1; then
  echo "skip - control: the provider's login is there from an earlier run"
elif ! cr_ready projects.harbor.m.crossplane.io; then
  ok "control: with no login for the provider, no Project of harbor-config's is Ready"
else
  fail "control: a Project is Ready before the provider has a login"
fi
admin_pw=$(kubectl -n "$NS" get secret "$RELEASE-internal" -o jsonpath='{.data.HARBOR_ADMIN_PASSWORD}' | base64 -d)
jq -n --arg pw "$admin_pw" '{ apiVersion: "v1", kind: "Secret", metadata: { name: "harbor-provider" },
  stringData: { credentials: ({ username: "admin", password: $pw } | tojson) } }' | kubectl -n "$NS" apply -f - >/dev/null
unset admin_pw
if eventually "$((TIMEOUT * 6))" cr_ready projects.harbor.m.crossplane.io && eventually "$((TIMEOUT * 4))" cr_ready accounts.robot.harbor.m.crossplane.io; then
  ok "provider-upjet-harbor applied harbor-config's Projects and robot Account (Ready and Synced)"
else
  fail "harbor-config's resources are not Ready: $(kubectl -n "$NS" get projects.harbor.m.crossplane.io,accounts.robot.harbor.m.crossplane.io -o json 2>/dev/null | jq -c '[.items[] | {(.metadata.name): [.status.conditions[]? | "\(.type)=\(.status) \(.message // "" | .[0:120])"]}]')"
fi
visibility() { api GET "/api/v2.0/projects/$1" | sed '$d' | jq -r '.metadata.public // empty' 2>/dev/null; }
if [ "$(visibility products)" = false ] && [ "$(visibility public-docs)" = true ]; then
  ok "harbor-config made the project products private and public-docs public"
else
  fail "harbor-config's projects: products public=$(visibility products), public-docs public=$(visibility public-docs)"
fi
robots=$(api GET '/api/v2.0/robots?q=name%3Dcustomer-a' | sed '$d')
if jq -e 'length == 1 and .[0].name == "robot$customer-a" and .[0].level == "system" and .[0].duration == -1' <<<"$robots" >/dev/null 2>&1; then
  ok "harbor-config made the system robot robot\$customer-a, never expiring"
else
  fail "harbor-config's robot: $(head -c 300 <<<"$robots")"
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
if [ -z "$first_pass" ]; then
  echo "skip - h4, h6, h7 ran on the first pass on this install (harbor-ha-first-pass); this second pass checks the rest"
else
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

fi

# h5. On OpenShift, the tls-route scenario (plan step 7): harbor-config's
# Routes are admitted; through the cluster's router (its internal Service,
# which a client in the cluster reaches as the outside does through the load
# balancer), Harbor answers over TLS verified against the test's own CA only;
# control: with no CA, the certificate is refused (curl's exit 60); and the
# manifest of products/hello:1 (h2's image) reads back through the Route, with
# an admin token, with the same digest as from the core's Service. kind has no router: there this says so.
if kubectl get --raw /apis/route.openshift.io/v1 >/dev/null 2>&1; then
  sel="app.kubernetes.io/instance=$RELEASE"
  HOST=$(kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)
  admitted() {
    kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o json 2>/dev/null |
      jq -e '(.items | length) >= 5 and all(.items[]; any(.status.ingress[]?.conditions[]?; .type == "Admitted" and .status == "True"))' >/dev/null
  }
  if [ -n "$HOST" ] && eventually "$((TIMEOUT * 2))" admitted; then
    ok "OpenShift: charts/harbor's Routes for $HOST (the portal and the core's paths) are admitted by the router"
  else
    fail "OpenShift: charts/harbor's Routes are not all admitted: $(kubectl -n "$NS" get routes.route.openshift.io -l "$sel" -o json 2>/dev/null | jq -c '[.items[] | {(.metadata.name): [.status.ingress[]?.conditions[]? | "\(.type)=\(.status) \(.message // "")"]}]')"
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
  if [ -n "$inside" ] && [ "$inside" = "$outside" ]; then
    ok "OpenShift: products/hello:1 pulls through the Route, over verified TLS, with the same digest as from the core ($outside)"
  else
    fail "OpenShift: products/hello:1 through the Route is '$outside', from the core '$inside'"
  fi
  # A client's whole session through the Route, as docker login, push and
  # pull do it, every request through the router over verified TLS: a token
  # from the token service with the admin login; a layer and a config pushed
  # (POST then PUT, the upload's Location rewritten to the Route's host, since
  # Harbor answers with its externalURL); the manifest put; then the manifest
  # and the layer read back, the layer compared byte for byte. Controls: a
  # wrong password gets no token (401), and an anonymous push is refused
  # (401). The layer is new each run, so a second run pushes again.
  # shellcheck disable=SC2016 # run by the client pod's shell
  session='set -eu
H=$1 AUTH=$2
c() { curl -sS --max-time 30 --cacert /ca/ca.crt --connect-to "$H:443:router-internal-default.openshift-ingress.svc:443" "$@"; }
tok=$(c -f -u "$AUTH" "https://$H/service/token?service=harbor-registry&scope=repository:products/route:push,pull" | sed -n "s/.*\"token\":\"\([^\"]*\)\".*/\1/p")
[ -n "$tok" ] || { echo "no token through the Route"; exit 1; }
put_blob() { # <content> <digest>
  loc=$(c -f -X POST -H "Authorization: Bearer $tok" -D - -o /dev/null "https://$H/v2/products/route/blobs/uploads/" | tr -d "\r" | sed -n "s/^[Ll]ocation: //p")
  loc="https://$H$(printf %s "$loc" | sed "s#^https*://[^/]*##")"
  case "$loc" in *\?*) sep="&" ;; *) sep="?" ;; esac
  printf %s "$1" | c -f -X PUT -H "Authorization: Bearer $tok" -H "Content-Type: application/octet-stream" --data-binary @- "$loc${sep}digest=$2" -o /dev/null
}
layer="route-$(date +%s)-$$"
ld="sha256:$(printf %s "$layer" | sha256sum | cut -d" " -f1)"
cfg="{\"architecture\":\"amd64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[\"$ld\"]}}"
cd_="sha256:$(printf %s "$cfg" | sha256sum | cut -d" " -f1)"
put_blob "$layer" "$ld"; put_blob "$cfg" "$cd_"
man="{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"config\":{\"mediaType\":\"application/vnd.oci.image.config.v1+json\",\"digest\":\"$cd_\",\"size\":${#cfg}},\"layers\":[{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar\",\"digest\":\"$ld\",\"size\":${#layer}}]}"
md="sha256:$(printf %s "$man" | sha256sum | cut -d" " -f1)"
printf %s "$man" | c -f -X PUT -H "Authorization: Bearer $tok" -H "Content-Type: application/vnd.oci.image.manifest.v1+json" --data-binary @- "https://$H/v2/products/route/manifests/1" -o /dev/null
got=$(c -f -D - -o /dev/null -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://$H/v2/products/route/manifests/1" | tr -d "\r" | sed -n "s/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p")
[ "$got" = "$md" ] || { echo "the manifest reads back as $got, pushed $md"; exit 1; }
[ "$(c -fL -H "Authorization: Bearer $tok" "https://$H/v2/products/route/blobs/$ld")" = "$layer" ] || { echo "the layer does not read back"; exit 1; }
echo "pushed and pulled $md"'
  if out=$(bounded "$((TIMEOUT * 2))" kubectl -n "$NS" exec harbor-route-client -- sh -c "$session" session "$HOST" "$ADMIN" 2>&1); then
    ok "OpenShift: through the Route, over verified TLS, a login (token), a push (layer, config, manifest) and a pull back (manifest digest, layer byte for byte): $(tail -n 1 <<<"$out")"
  else
    fail "OpenShift: a login, push and pull through the Route did not complete: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
  fi
  # Harbor answers a wrong password at its token service with 200 and a token
  # that grants nothing (no scope), not 401 (seen in provider-upjet-harbor's
  # test, PR #1074): the control is that the token reads nothing.
  bad=$(router --cacert /ca/ca.crt -u 'admin:not-the-password' \
    "https://$HOST/service/token?service=harbor-registry&scope=repository:products/route:pull" 2>/dev/null |
    jq -r '.token // empty' 2>/dev/null || true)
  hdr=()
  [ -z "$bad" ] || hdr=(-H "Authorization: Bearer $bad")
  code=$(router -o /dev/null -w '%{http_code}' --cacert /ca/ca.crt ${hdr[@]+"${hdr[@]}"} \
    "https://$HOST/v2/products/route/manifests/1" 2>/dev/null || true)
  unset bad hdr
  if [ "$code" = 401 ]; then
    ok "control: through the Route a wrong password gets a token that reads nothing (the manifest answers 401)"
  else
    fail "control: with a wrong password's token the manifest through the Route answered $code, not 401"
  fi
  code=$(router -o /dev/null -w '%{http_code}' --cacert /ca/ca.crt -X POST "https://$HOST/v2/products/route/blobs/uploads/" 2>/dev/null || true)
  if [ "$code" = 401 ]; then
    ok "control: through the Route an anonymous push to products is refused (401)"
  else
    fail "control: an anonymous push through the Route answered $code, not 401"
  fi
  api DELETE /api/v2.0/projects/products/repositories/route >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod harbor-route-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
else
  echo "skip - h5, the tls-route scenario: kind has no router (no Route API); it runs on OpenShift (plan step 7)"
fi

if [ -n "$first_pass" ]; then
# h6. The cache fails over under Harbor (plan, "key use cases" 4): the Valkey
# master Sentinel names stops answering (CLIENT PAUSE, longer than Sentinel's
# down-after-milliseconds, as charts/redis's own failover test does: a pod
# deleted by force comes back under its name before Sentinel acts, and may
# stay master); Sentinel must promote another, then Harbor is healthy again,
# and admin pushes and the robot pulls. The control is the promotion itself:
# a cache that never failed over fails this case.
CACHE=$RELEASE-cache
vcli() { # <pod> <container> <port> <command...>: the admin client in that pod
  local pod=$1 c=$2 port=$3
  shift 3
  # shellcheck disable=SC2016 # expanded by the pod's shell
  kubectl -n "$NS" exec "$pod" -c "$c" -- sh -c \
    'p=$1; shift; REDISCLI_AUTH=$(cat /etc/redis/users/admin) exec "${REDIS_CLI:-redis-cli}" -t 5 --no-auth-warning -p "$p" --user admin "$@"' vcli "$port" "$@"
}
cache_master() { vcli "$CACHE-sentinel-0" sentinel 26379 SENTINEL get-master-addr-by-name mymaster 2>/dev/null | head -n 1 | cut -d. -f1; }
down_ms=$(kubectl -n "$NS" get statefulset "$CACHE-sentinel" -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="sentinel-config")].env[?(@.name=="DOWN_AFTER")].value}' 2>/dev/null || true)
fo_ms=$(kubectl -n "$NS" get statefulset "$CACHE-sentinel" -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="sentinel-config")].env[?(@.name=="FAILOVER_TIMEOUT")].value}' 2>/dev/null || true)
old_master=$(cache_master || true)
case "$down_ms:$fo_ms" in *[!0-9:]* | :* | *:) down_ms="" ;; esac
if [ -n "$old_master" ] && [ -n "$down_ms" ] && [ "$(vcli "$old_master" redis 6379 ROLE 2>/dev/null | head -n 1)" = master ]; then
  bound=$(((down_ms + fo_ms) / 1000 + 10))
  vcli "$old_master" redis 6379 CLIENT PAUSE "$((down_ms + 10000))" ALL >/dev/null 2>&1 || true
  promoted() { m=$(cache_master || true); [ -n "$m" ] && [ "$m" != "$old_master" ]; }
  if eventually "$bound" promoted; then
    ok "the Valkey master $old_master stopped answering, and Sentinel promoted $m within ${bound}s"
    if eventually "$((TIMEOUT * 3))" healthy &&
      crane_pod harbor-failover-push harbor-admin-login "$(jq -cn --arg tag "$PROD:failover" '[["push", "append", "-f", "/work/layer.tar", "-t", $tag]]')" &&
      crane_pod harbor-failover-pull harbor-robot-login "$(jq -cn --arg tag "$PROD:failover" '[["pull", "validate", "--remote", $tag]]')"; then
      ok "after the cache's failover Harbor is healthy, admin pushes to products and the robot pulls it back"
    else
      fail "after the cache's failover: Harbor healthy $(healthy && echo yes || echo no); push: $(step_log harbor-failover-push push | tail -n 2 | tr '\n' ' ')"
    fi
  else
    fail "the Valkey master $old_master stopped answering, and Sentinel still names it (or none) after ${bound}s: no failover"
  fi
  kubectl -n "$NS" delete pod harbor-failover-push harbor-failover-pull --ignore-not-found --wait=false >/dev/null 2>&1 || true
else
  fail "could not read the cache's master and Sentinel's timings, or the master does not report role master ('${old_master:-none}', down-after '${down_ms:-?}')"
fi

# h7. Scanning (plan, "key use cases" 2): the namespace reaches no internet,
# so Harbor's Trivy takes its database from a registry in the namespace,
# harbor-trivydb (ha-values.yaml), as registry.stakater.io will from its
# mirror. Each run starts that registry empty and restarts the scanner, so no
# database is left from an earlier run. An image (UBI minimal, by digest) is
# pushed to functional/ubi.
#   control: scanned with the registry empty, the scan ends in Error, with no
#   report;
#   then the database is mirrored in (ghcr.io/aquasecurity/trivy-db:2, pulled
#   over verified TLS, its digest printed), and the same scan ends in Success,
#   its report from Trivy.
# The Java database is not mirrored: no Java in the image, and 700 MB.
TRIVYDB=harbor-trivydb
kubectl -n "$NS" delete pod "$TRIVYDB" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
jq -n --arg crane "$CRANE" --arg uid "$UID_" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod", metadata: { name: "harbor-trivydb", labels: { "stakater.com/fixture": "trivydb" } },
    spec: { automountServiceAccountToken: false, enableServiceLinks: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      # Blobs on disk, not in memory: held in memory, the database layers
      # (hundreds of MB) killed the registry mid-push (PR #1059, its kind run),
      # and it still keeps an upload in memory until it is done: 2Gi.
      volumes: [ { name: "data", emptyDir: { sizeLimit: "2Gi" } } ],
      containers: [ { name: "registry", image: $crane, args: ["registry", "serve", "--address", ":5000", "--disk", "/data"],
        ports: [ { containerPort: 5000 } ], readinessProbe: { tcpSocket: { port: 5000 }, periodSeconds: 2 },
        volumeMounts: [ { name: "data", mountPath: "/data" } ],
        resources: { limits: { memory: "2Gi" } },
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "harbor-trivydb" },
    spec: { selector: { "stakater.com/fixture": "trivydb" }, ports: [ { port: 5000 } ] } } ] }' |
  kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready "pod/$TRIVYDB" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 ||
  fail "the scanner's database registry $TRIVYDB did not start"
# The scanner keeps a database it downloaded in an emptyDir: a new pod has none.
kubectl -n "$NS" delete pods -l "app.kubernetes.io/instance=$RELEASE,app.kubernetes.io/component=trivy" --wait=true --timeout=120s >/dev/null 2>&1 || true
kubectl -n "$NS" rollout status "deployment/$RELEASE-trivy" --timeout="$((TIMEOUT * 3))s" >/dev/null 2>&1 ||
  fail "the scanner did not come back after its restart"
SCAN=$REG/functional/ubi:1
CRANE_INSECURE=0 crane_pod harbor-scan-image harbor-admin-login \
  "$(jq -cn --arg src "$UBI" --arg dst "$SCAN" '[["pull", "pull", "--format=oci", $src, "/work/img"], ["push", "push", "--insecure", "/work/img", $dst]]')" ||
  fail "could not push $UBI to functional/ubi: $(step_log harbor-scan-image push | tail -n 2 | tr '\n' ' ')"
scan_status() { api GET "/api/v2.0/projects/functional/repositories/ubi/artifacts/1?with_scan_overview=true" | sed '$d' |
  jq -r '[.scan_overview // {} | .[] | .scan_status] | first // empty' 2>/dev/null; }
scan_done() { case "$(scan_status)" in Error | Success | Stopped) return 0 ;; *) return 1 ;; esac; }
scan() { api POST /api/v2.0/projects/functional/repositories/ubi/artifacts/1/scan >/dev/null 2>&1 || true; sleep 2; eventually "$((TIMEOUT * 4))" scan_done; }
scan || true
first=$(scan_status)
if [ "$first" = Error ]; then
  ok "control: with no vulnerability database in reach, the scan of functional/ubi ends in Error"
else
  fail "control: with the database registry empty the scan ended '${first:-never}', not Error"
fi
# By the Service's cluster IP: crane speaks plain HTTP to a private address
# of its own accord, so no --insecure weakens the pull from ghcr.io.
dbip=$(kubectl -n "$NS" get service "$TRIVYDB" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
CRANE_INSECURE=0 crane_pod harbor-trivydb-copy "" \
  "$(jq -cn --arg dst "$dbip:5000/trivy-db:2" '[["digest", "digest", "ghcr.io/aquasecurity/trivy-db:2"], ["copy", "copy", "ghcr.io/aquasecurity/trivy-db:2", $dst]]')" ||
  fail "could not mirror the vulnerability database to $dbip: $(step_log harbor-trivydb-copy copy | tail -n 3 | tr '\n' ' ')"
db=$(step_log harbor-trivydb-copy digest | grep -o 'sha256:[0-9a-f]\{64\}' | tail -n 1)
scan || true
second=$(scan_status)
report=$(api GET "/api/v2.0/projects/functional/repositories/ubi/artifacts/1?with_scan_overview=true" | sed '$d' |
  jq -c '[.scan_overview // {} | .[] | {scanner: .scanner.name, total: .summary.total}] | first' 2>/dev/null || true)
if [ "$second" = Success ] && jq -e '.scanner == "Trivy" and (.total | type) == "number"' <<<"$report" >/dev/null 2>&1; then
  ok "with the database mirrored into the namespace (trivy-db ${db:-?}), the scan of functional/ubi succeeds and Trivy reports $(jq -r .total <<<"$report") vulnerabilities"
else
  fail "with the database mirrored (trivy-db ${db:-?}) the scan ended '${second:-never}': $report"
fi
api DELETE /api/v2.0/projects/functional/repositories/ubi >/dev/null 2>&1 || true
kubectl -n "$NS" delete pod harbor-scan-image harbor-trivydb-copy --ignore-not-found --wait=false >/dev/null 2>&1 || true

fi
kubectl -n "$NS" create configmap harbor-ha-first-pass >/dev/null 2>&1 || true

# Leave nothing behind that the next run's garbage collection would need to
# delete and could not: products/hello shares its blobs and manifest with the
# functional test's image (the same layer), so while it is there a second
# run's collection finds nothing to delete (PR #1007's run, its second pass).
out=$(api DELETE /api/v2.0/projects/products/repositories/hello) || true
case "$(status_of "$out")" in
  200 | 404) ok "products/hello deleted, so a second run starts as the first did" ;;
  *) fail "deleting products/hello answered $(status_of "$out")" ;;
esac
