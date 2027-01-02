# shellcheck shell=bash
# Scanning (the owner's key use case 2), sourced by Harbor's functional test
# (images/harbor-core/functional/test.sh) in harbor-trivy-adapter's chart
# test (TEST_NAME harbor-trivy-adapter: the image it tests is the scanner's),
# with its helpers (api, crane_pod, step_log, eventually, ok, fail) and
# variables (NS, REG, RELEASE, TIMEOUT, UBI, CRANE, UID_). Moved here from
# the harbor-ha scenario, which with Crossplane and a provider no longer fit
# the re-test's 1200 s (PR #1078). The first pass only, as the scenario's
# other slow cases: a ConfigMap marks it done.
if kubectl -n "$NS" get configmap harbor-scan-first-pass >/dev/null 2>&1; then
  echo "skip - scanning ran on the first pass on this install (harbor-scan-first-pass)"
  return 0
fi
# Scanning (plan, "key use cases" 2): the namespace reaches no internet,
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

kubectl -n "$NS" create configmap harbor-scan-first-pass >/dev/null 2>&1 || true
