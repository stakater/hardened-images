#!/usr/bin/env bash
# Deploy Harbor for the smoke test (scripts/smoke-test.sh), with the image under
# test as one of its parts. Shared by the five Harbor images: their own
# smoke/deploy.sh runs this one, and so does stacks/harbor.
#
# Harbor's parts only work together, so this installs upstream's own chart,
# goharbor/harbor-helm 1.20.0 (Harbor v2.16.0), pinned by checksum, rendered
# with helm template (no release is stored), with:
#   - the image under test (TEST_IMAGE) as the part named by HARBOR_COMPONENT
#     (default: the image's name without "harbor-", from TEST_NAME): core,
#     jobservice, registry, registryctl or portal;
#   - for the other parts, HARBOR_<PART>_IMAGE: upstream's images, pinned by
#     digest in images/harbor-core/test-pins.env, unless the caller sets ours
#     (the stack);
#   - its database our PostgreSQL 17 (HARBOR_POSTGRESQL_IMAGE) and its cache
#     our Valkey (VALKEY_IMAGE, tools.env), each a pod in the namespace: never
#     upstream's harbor-db or Redis;
#   - no Trivy and no nginx: the chart's "ingress" exposure, with its
#     Ingress left out, so clients talk to the core's Service, harbor-core,
#     which serves the API, the token service and the registry API, and the
#     portal's Service, harbor-portal. externalURL is http://harbor-core;
#   - garbage collection may delete what was deleted just now
#     (GC_TIME_WINDOW_HOURS=0 for the core), so the functional test can run it.
# Changed so it runs the way the smoke test runs every pod: restricted pod
# security, a read-only root filesystem (each container gets an emptyDir at
# /tmp), the arbitrary UID in group 0 (TEST_RUN_AS_USER; without it, on
# OpenShift, the chart's fixed UID and fsGroup 10000 are removed and the
# cluster assigns them), and no route to the internet (the init container
# handed over as TEST_NO_INTERNET_INIT and the label stakater.com/no-internet).
# Everything is in the namespace, so there is no cleanup.sh.
#
# Passes when PostgreSQL, Valkey and Harbor's four deployments are available,
# each part runs the image it should, and nothing restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"
# The Harbor images share their test-fixture pins (images/harbor-core).
load_image_pins "$ROOT/images/harbor-core"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
COMPONENT=${HARBOR_COMPONENT:-${TEST_NAME#harbor-}}
PARTS="core jobservice registry registryctl portal exporter"
POSTGRES=${HARBOR_POSTGRESQL_IMAGE:?HARBOR_POSTGRESQL_IMAGE must be set (images/harbor-core/test-pins.env)}
VALKEY=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq helm curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
case " $PARTS " in *" $COMPONENT "*) ;; *) die "HARBOR_COMPONENT must be one of: $PARTS; got '$COMPONENT'" ;; esac

# Each part's image: the image under test for its own part, the caller's
# choice (HARBOR_<PART>_IMAGE) or upstream's pin for the rest.
images='{}'
upstream_parts='[]'
for part in $PARTS; do
  var=$(printf 'HARBOR_%s_IMAGE' "$part" | tr '[:lower:]' '[:upper:]')
  up=$(printf 'HARBOR_%s_UPSTREAM_IMAGE' "$part" | tr '[:lower:]' '[:upper:]')
  if [ "$part" = "$COMPONENT" ]; then
    ref=$IMAGE
  else
    ref=${!var:-${!up:-}}
    [ -n "${!var:-}" ] || upstream_parts=$(jq -c --arg k "$part" '. + [$k]' <<<"$upstream_parts")
  fi
  [ -n "$ref" ] || die "no image for Harbor's $part: set $var, or $up (images/harbor-core/test-pins.env)"
  images=$(jq -c --arg k "$part" --arg v "$ref" '. + { ($k): $v }' <<<"$images")
done

# Upstream's chart, from its repository, checked against the digest its index
# gave on 2026-12-26 (https://helm.goharbor.io/index.yaml, harbor 1.20.0,
# appVersion 2.16.0). Bump it with upstream.version.
CHART_VERSION=1.20.0
CHART_SHA256=6b7caf06c86ea94ef00aa6519769b48f634ecc3375ac68db4af724638bd03ae2
CHART_URL=https://helm.goharbor.io/harbor-$CHART_VERSION.tgz
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
chart="$ROOT/.ctx/charts/harbor-$CHART_VERSION.tgz"
if [ ! -f "$chart" ] || [ "$(sha256 "$chart")" != "$CHART_SHA256" ]; then
  mkdir -p "$(dirname "$chart")"
  curl -fsSL --retry 3 -o "$chart.part" "$CHART_URL" || die "could not download $CHART_URL"
  got=$(sha256 "$chart.part")
  [ "$got" = "$CHART_SHA256" ] || {
    rm -f "$chart.part"
    die "$CHART_URL has checksum $got, expected $CHART_SHA256"
  }
  mv "$chart.part" "$chart"
fi

uid=${TEST_RUN_AS_USER:-}
init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)

# PostgreSQL: our image, a database "registry" owned by "harbor", password
# authentication over TCP (as Harbor's external database). PostgreSQL needs
# a passwd entry for an arbitrary UID: nss_wrapper, in the image for this,
# gives it one (as images/pgbouncer).
# shellcheck disable=SC2016 # expanded by the pod's shell, not this one
start='set -e
echo "postgres:x:$(id -u):0:PostgreSQL:/data:/bin/bash" >/tmp/passwd
export NSS_WRAPPER_PASSWD=/tmp/passwd NSS_WRAPPER_GROUP=/etc/group LD_PRELOAD=libnss_wrapper.so
initdb -D /data/pgdata -U postgres --auth-local=trust --auth-host=scram-sha-256 >/dev/null
echo "host all all all scram-sha-256" >>/data/pgdata/pg_hba.conf
printf "%s\n" "create role harbor login password '"'stack-test-only'"'" "create database registry owner harbor" |
  postgres --single -D /data/pgdata postgres >/dev/null
exec postgres -D /data/pgdata -c listen_addresses="*" -c unix_socket_directories=/tmp'
jq -n --arg image "$POSTGRES" --arg start "$start" --arg uid "$uid" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Service", metadata: { name: "harbor-database" },
      spec: { selector: { "stakater.com/functional": "harbor-database" }, ports: [ { port: 5432 } ] } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "harbor-valkey" },
      spec: { selector: { "stakater.com/functional": "harbor-valkey" }, ports: [ { port: 6379 } ] } },
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "harbor-database", labels: { "stakater.com/functional": "harbor-database", "stakater.com/no-internet": "true" } },
      spec: {
        restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false, terminationGracePeriodSeconds: 5,
        securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
        initContainers: $init,
        volumes: [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ],
        containers: [ { name: "postgres", image: $image, imagePullPolicy: "IfNotPresent", command: [ "/bin/bash", "-c", $start ],
          volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { exec: { command: [ "pg_isready", "-h", "/tmp", "-U", "postgres" ] }, periodSeconds: 2, failureThreshold: 90 } } ]
      } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null || die "could not start PostgreSQL"
# Valkey: our image, no persistence, reachable from the other pods (no
# password, as Harbor's external Redis in the chart's defaults).
valkey_pod "$NS" harbor-valkey harbor-valkey "$VALKEY" --protected-mode no --save "" --appendonly no ||
  die "Valkey did not start"
kubectl -n "$NS" wait --for=condition=Ready pod/harbor-database --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  kubectl -n "$NS" logs harbor-database --all-containers --tail=20 >&2 || true
  die "PostgreSQL did not become Ready"
}
echo "ok   - PostgreSQL 17 ($POSTGRES) and Valkey ($VALKEY) are up in the namespace"

values=$(mktemp)
trap 'rm -f "$values"' EXIT
cat >"$values" <<'VALUES'
expose:
  type: ingress
  tls:
    enabled: false
  ingress:
    hosts:
      core: harbor-core
externalURL: http://harbor-core
ipFamily:
  ipv6:
    enabled: false
persistence:
  enabled: false
# A test-only password, as images/pgbouncer's: nothing outside the namespace
# reaches this Harbor.
harborAdminPassword: stack-test-only-admin
database:
  type: external
  external:
    host: harbor-database
    port: "5432"
    username: harbor
    password: stack-test-only
    coreDatabase: registry
    sslmode: disable
redis:
  type: external
  external:
    addr: harbor-valkey:6379
trivy:
  enabled: false
# The exporter, Harbor's Prometheus metrics (harbor-exporter), on: it reads
# the database and the core, so it is proven here, with Harbor running.
metrics:
  enabled: true
core:
  extraEnvVars:
    - name: GC_TIME_WINDOW_HOURS
      value: "0"
VALUES
manifests=$(helm template harbor "$chart" --namespace "$NS" --values "$values" |
  kubectl create --dry-run=client -o json -f - | jq -s '[.[] | select(.kind != null)]') ||
  die "could not render upstream's chart"

# Upstream's images, as peers (fixtures, never the image under test), start
# their binary directly, as their entrypoint does last: the entrypoint
# scripts (0764, owned by 10000:10000) cannot be run by an arbitrary UID in
# group 0, and the install_cert.sh they run first copies into /harbor and
# /etc/pki, which a read-only root filesystem refuses (checked on upstream's
# v2.16.0 images, 2026-12-27). install_cert.sh only adds the CAs of Harbor's
# internal TLS (/etc/harbor/ssl), which this deployment does not use. So
# every part, ours or upstream's, runs as the same UID with a read-only root
# filesystem; the registry and the registry controller share /storage.
# Upstream's portal (nginx) needs no change.
rendered=$(jq --arg ns "$NS" --arg uid "$uid" --argjson init "$init_list" --argjson images "$images" \
  --argjson upstream "$upstream_parts" '
  def secure: (.securityContext // {}) | del(.privileged)
    + { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true,
        capabilities: { drop: ["ALL"] }, seccompProfile: { type: "RuntimeDefault" } };
  def upstream_command: {
    core: ["/harbor/harbor_core"],
    jobservice: ["/harbor/harbor_jobservice", "-c", "/etc/jobservice/config.yml"],
    registry: ["/usr/bin/registry_DO_NOT_USE_GC", "serve", "/etc/registry/config.yml"],
    registryctl: ["/home/harbor/harbor_registryctl", "-c", "/etc/registryctl/config.yml"],
    exporter: ["/harbor/harbor_exporter"] };
  { apiVersion: "v1", kind: "List", items: [ .[]
    | select(.kind != "Ingress")
    | .metadata.namespace = $ns
    | if .kind == "Deployment" then
        .spec.strategy = { type: "Recreate" }
        | .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
        | .spec.template.spec |= (
            .securityContext = ((.securityContext // {}) | del(.runAsUser, .runAsGroup, .fsGroup, .fsGroupChangePolicy)
              + { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
              + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: ($uid | tonumber) } end))
            | .initContainers = ($init + (.initContainers // []))
            | .volumes = ((.volumes // []) + [ { name: "stakater-tmp", emptyDir: {} } ])
            | .containers |= map(
                .image = ($images[.name] // error("a container of the chart this test does not know: " + .name))
                | .imagePullPolicy = "IfNotPresent"
                | .name as $c
                | if ($upstream | index($c)) != null and upstream_command[$c] != null
                  then .command = upstream_command[$c] else . end
                | .securityContext = secure
                | .volumeMounts = ((.volumeMounts // []) + [ { name: "stakater-tmp", mountPath: "/tmp" } ])))
      elif .kind == "Pod" or .kind == "Job" or .kind == "StatefulSet" or .kind == "DaemonSet" or .kind == "CronJob" then
        error("upstream'"'"'s chart now renders a " + .kind + " (" + .metadata.name + "), which this test does not secure")
      else . end ] }' <<<"$manifests") || die "could not adapt upstream's chart"
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$rendered")" = 5 ] ||
  die "expected five deployments from upstream's chart (core, job service, registry with the registry controller, portal, exporter)"
# The job service reads its configuration from the core when it starts, and
# exits if the core is not up yet: the core first, then the rest, so that a
# restart below means something.
show_failure() {
  kubectl -n "$NS" get pods -o wide >&2 || true
  for d in $(kubectl -n "$NS" get deployments -o name); do
    echo "--- $d" >&2
    kubectl -n "$NS" logs "$d" --all-containers --tail=30 >&2 || true
  done
}
jq '.items |= map(select(.kind != "Deployment" or .metadata.name != "harbor-jobservice"))' <<<"$rendered" |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not apply upstream's chart"
if ! kubectl -n "$NS" wait --for=condition=Available deployment/harbor-core --timeout="$((TIMEOUT * 4))s" >/dev/null 2>&1; then
  show_failure
  die "Harbor's core did not become available within $((TIMEOUT * 4))s"
fi
# The core being Available is not its Service answering yet: the job service
# still exited once at start (stack harbor, PRs #932 and #933, 2026-12-28,
# SA-11041). So it waits, in an init container, until the core answers its
# ping through the Service, as the job service will ask it.
wait_core=$(jq -n --arg image "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" '{
  name: "wait-for-core", image: $image, imagePullPolicy: "IfNotPresent",
  command: [ "sh", "-c", "until curl -fsS -m 3 -o /dev/null http://harbor-core/api/v2.0/ping; do sleep 2; done" ],
  securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true,
    capabilities: { drop: ["ALL"] }, seccompProfile: { type: "RuntimeDefault" } } }')
jq --argjson w "$wait_core" '.items |= map(select(.kind == "Deployment" and .metadata.name == "harbor-jobservice")
    | .spec.template.spec.initContainers = ((.spec.template.spec.initContainers // []) + [ $w ]))' <<<"$rendered" |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not apply the job service of upstream's chart"

if ! kubectl -n "$NS" wait --for=condition=Available deployment --all --timeout="$((TIMEOUT * 4))s" >/dev/null 2>&1; then
  show_failure
  die "Harbor's deployments did not become available within $((TIMEOUT * 4))s"
fi

pods=$(kubectl -n "$NS" get pods -l app=harbor -o json)
for part in $PARTS; do
  want=$(jq -r --arg k "$part" '.[$k]' <<<"$images")
  got=$(jq -r --arg c "$part" '[.items[] | select(.metadata.deletionTimestamp == null) | .spec.containers[] | select(.name == $c) | .image] | unique | join(" ")' <<<"$pods")
  [ "$got" = "$want" ] || die "Harbor's $part runs '$got', expected $want"
done
restarts=$(jq -r '[.items[].status.containerStatuses[]?.restartCount] | add // 0' <<<"$pods")
[ "$restarts" = 0 ] || {
  kubectl -n "$NS" get pods -l app=harbor >&2 || true
  # Why: the log of each container that restarted, before its restart.
  jq -r '.items[] | .metadata.name as $p | .status.containerStatuses[]? | select(.restartCount > 0) | "\($p) \(.name)"' <<<"$pods" |
    while read -r p c; do
      echo "--- $p $c, before its restart" >&2
      kubectl -n "$NS" logs "$p" -c "$c" --previous --tail=30 >&2 || true
    done
  die "a Harbor container restarted ($restarts restarts)"
}
echo "ok   - Harbor is up from upstream's chart ($CHART_VERSION): its $COMPONENT runs the image under test, the other parts $([ -n "${HARBOR_CORE_IMAGE:-}" ] && echo "the images the caller set" || echo "upstream's images, by digest"); UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet, no restarts"
