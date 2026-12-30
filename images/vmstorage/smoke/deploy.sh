#!/usr/bin/env bash
# Deploy a VictoriaMetrics cluster for the smoke test (scripts/smoke-test.sh),
# with the image under test as one of its components. Shared by the five
# VictoriaMetrics images of SA-10933: the smoke/deploy.sh of vminsert,
# vmselect, vmagent and vmalert runs this one, and so does
# stacks/victoriametrics-cluster.
#
# vmstorage, vminsert and vmselect only work together, and vmagent and vmalert
# need a storage to write to and read from. So this always deploys the three
# cluster components, and vmagent or vmalert when one of them is under test:
#   - the image under test (TEST_IMAGE) as the component VM_COMPONENT
#     (default: the image's name, TEST_NAME);
#   - for the others, VM<COMPONENT>_IMAGE (VMSTORAGE_IMAGE, ...) if the caller
#     sets it (the stack sets ours), else upstream's build, pinned by digest in
#     the image's test-pins.env (VMSTORAGE_UPSTREAM_IMAGE, ...).
# VM_COMPONENTS replaces the list of components to deploy (the stack deploys
# all five); vmagent and vmalert then need VMAGENT_IMAGE and VMALERT_IMAGE.
#
# Each component is a Deployment of one pod and a Service of its own name, as
# upstream's victoria-metrics-cluster chart names them, under restricted pod
# security: the arbitrary UID in group 0 (TEST_RUN_AS_USER; on OpenShift the
# cluster assigns it), a read-only root filesystem with an empty volume where
# the component writes, no capabilities, and no route to the internet (the
# init container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet). The wiring is upstream's documented one:
#   vminsert -storageNode=vmstorage:8400, vmselect -storageNode=vmstorage:8401;
#   vmagent scrapes vmstorage's own metrics every 5s (job functional-scrape)
#     and writes to vminsert by Prometheus remote write, tenant 0;
#   vmalert evaluates two alerting rules every 5s against vmselect, tenant 0,
#     with no Alertmanager (-notifier.blackhole). The rules are what the
#     functional test of vmalert reads: FunctionalInputHigh fires for each
#     run whose functional_alert_input is above 100, FunctionalInputImpossible
#     only above 1e12, which no test writes.
#
# Passes when every deployment is available and the component under test
# runs TEST_IMAGE. Nothing is made outside the namespace: no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
COMPONENT=${VM_COMPONENT:-${TEST_NAME:-}}
RUN_AS=${TEST_RUN_AS_USER:-}
INIT=${TEST_NO_INTERNET_INIT:-}

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
case "$COMPONENT" in vmstorage | vminsert | vmselect | vmagent | vmalert) ;;
  *) die "VM_COMPONENT must be vmstorage, vminsert, vmselect, vmagent or vmalert, got '$COMPONENT'" ;;
esac
components=${VM_COMPONENTS:-"vmstorage vminsert vmselect"}
case " $components " in *" $COMPONENT "*) ;; *) components="$components $COMPONENT" ;; esac

# image_of <component>: the image it runs here.
image_of() {
  local upper own pinned
  if [ "$1" = "$COMPONENT" ]; then
    printf '%s' "$IMAGE"
    return
  fi
  upper=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')
  own="${upper}_IMAGE" pinned="${upper}_UPSTREAM_IMAGE"
  if [ -n "${!own:-}" ]; then
    printf '%s' "${!own}"
  elif [ -n "${!pinned:-}" ]; then
    printf '%s' "${!pinned}"
  else
    die "no image for $1: set $own, or $pinned in the image's test-pins.env"
  fi
}

SCRAPE='global:
  scrape_interval: 5s
scrape_configs:
  - job_name: functional-scrape
    static_configs:
      - targets: ["vmstorage:8482"]
'
# shellcheck disable=SC2016 # vmalert's own templates, not shell expansions
RULES='groups:
  - name: functional
    interval: 5s
    rules:
      - alert: FunctionalInputHigh
        expr: max by (run) (functional_alert_input) > 100
        labels:
          severity: test
        annotations:
          summary: "functional_alert_input of run {{ $labels.run }} is {{ $value }}"
      - alert: FunctionalInputImpossible
        expr: max by (run) (functional_alert_input) > 1e12
        labels:
          severity: test
'

# manifest <component> <image>: its Deployment and Service (and ConfigMap).
manifest() {
  jq -n --arg c "$1" --arg image "$2" --arg uid "$RUN_AS" --arg init "$INIT" \
    --arg scrape "$SCRAPE" --arg rules "$RULES" '
    {
      vmstorage: { ports: [8482, 8400, 8401], args: ["-storageDataPath=/vmstorage-data"],
        writable: ["/vmstorage-data"] },
      vminsert: { ports: [8480], args: ["-storageNode=vmstorage:8400"], writable: [] },
      vmselect: { ports: [8481], args: ["-storageNode=vmstorage:8401"], writable: ["/tmp"] },
      vmagent: { ports: [8429], args: ["-promscrape.config=/etc/vmagent/scrape.yml",
          "-remoteWrite.url=http://vminsert:8480/insert/0/prometheus/api/v1/write",
          "-remoteWrite.tmpDataPath=/vmagent-remotewrite-data"],
        writable: ["/vmagent-remotewrite-data"], config: { name: "vmagent-config", path: "/etc/vmagent", key: "scrape.yml", data: $scrape } },
      vmalert: { ports: [8880], args: ["-datasource.url=http://vmselect:8481/select/0/prometheus",
          "-rule=/etc/vmalert/rules.yml", "-notifier.blackhole", "-evaluationInterval=5s"],
        writable: [], config: { name: "vmalert-rules", path: "/etc/vmalert", key: "rules.yml", data: $rules } }
    }[$c] as $s
    | { "app.kubernetes.io/name": $c, "app.kubernetes.io/part-of": "victoriametrics-smoke" } as $sel
    | { apiVersion: "v1", kind: "List", items: ([
      (if $s.config then { apiVersion: "v1", kind: "ConfigMap", metadata: { name: $s.config.name },
        data: { ($s.config.key): $s.config.data } } else empty end),
      { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $c, labels: $sel },
        spec: { replicas: 1, strategy: { type: "Recreate" }, selector: { matchLabels: $sel },
          template: { metadata: { labels: ($sel + { "stakater.com/no-internet": "true" }) },
            spec: ({
              automountServiceAccountToken: false,
              securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
                + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
              initContainers: (if $init == "" then [] else [ ($init | fromjson) ] end),
              containers: [ {
                name: $c, image: $image, imagePullPolicy: "IfNotPresent", args: $s.args,
                ports: [ $s.ports[] | { containerPort: . } ],
                readinessProbe: { httpGet: { path: "/health", port: $s.ports[0] }, periodSeconds: 2, failureThreshold: 3 },
                securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
                volumeMounts: ([ $s.writable | to_entries[] | { name: "writable-\(.key)", mountPath: .value } ]
                  + (if $s.config then [ { name: "config", mountPath: $s.config.path, readOnly: true } ] else [] end))
              } ],
              volumes: ([ $s.writable | to_entries[] | { name: "writable-\(.key)", emptyDir: {} } ]
                + (if $s.config then [ { name: "config", configMap: { name: $s.config.name } } ] else [] end))
            }) } } },
      { apiVersion: "v1", kind: "Service", metadata: { name: $c, labels: $sel },
        spec: { selector: $sel, ports: [ $s.ports[] | { name: "p\(.)", port: ., targetPort: . } ] } }
    ]) }'
}

for c in $components; do
  ref=$(image_of "$c")
  echo "deploy: $c $ref" >&2
  manifest "$c" "$ref" | kubectl -n "$NS" apply -f - >/dev/null || die "could not apply $c"
done

diagnose() {
  {
    kubectl -n "$NS" get deployments,pods -o wide || true
    echo "--- events"
    kubectl -n "$NS" get events --sort-by=.lastTimestamp | tail -n 20 || true
    for c in $components; do
      echo "--- logs: $c"
      kubectl -n "$NS" logs "deployment/$c" --all-containers --tail=20 | cut -c1-400 || true
    done
  } >&2 2>&1
}
for c in $components; do
  if ! kubectl -n "$NS" rollout status "deployment/$c" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
    diagnose
    die "$c did not become available within $((TIMEOUT * 2))s"
  fi
done
echo "deploy: $components available" >&2

running=$(kubectl -n "$NS" get deployment "$COMPONENT" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$running" = "$IMAGE" ] || die "$COMPONENT runs '$running', not the image under test $IMAGE"
