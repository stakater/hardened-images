#!/usr/bin/env bats
# Functional test for kubectl (ADR-010), in bats (story T.2, SA-9844). Same
# scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has made the service account "kubectl" (namespace-scoped
# rights only: its Role lists them).
#
# Proves the image does what SCO's jobs use it for. Those jobs are bash loops
# around get and patch (the install-plan approver), with grep and awk (OpenBao's
# certificate rotation). Here, as a Job under restricted pod security:
#   - a bash script finds the ConfigMaps carrying a label, counts them with
#     awk, keeps those not yet approved with grep, and patches each to approved;
#   - only those are changed.
# Controls: a ConfigMap without the label is left alone; and the same Job run
# as a service account with no permissions fails with Forbidden and changes
# nothing.
# Then what SCO's charts run ose-cli for (owner, 2026-12-04: kubectl is to
# replace ose-cli), each proven by its effect: the install-plan approver's get,
# merge patch and wait; rollout restart and rollout status of a Deployment;
# exec into a pod. On OpenShift only (else a printed skip, never a pass): the
# job lists OLM's InstallPlans and ClusterServiceVersions, and reads the
# ClusterVersion where its service account may.
# And the rest of what SCO's oc jobs and charts run (Jira SA-9806), the way
# they run it: label and annotate objects found by a selector, then overwrite
# (the machine-config-pool job); delete completed pods by label and field
# selector (clean-completed-pods); create from flags and from stdin (the
# sonarqube job); create --dry-run=client -o yaml | apply; scale. JSON patch
# is the approver's (above). Controls: the unlabelled ConfigMap gets no label
# or annotation, a running pod with the same label is not deleted, a second
# create fails: already exists, the dry run alone creates nothing, and
# scale with a wrong --current-replicas is refused.
# Every object it makes carries a suffix unique to this run, so it can run
# again in the same namespace (scripts/smoke-test.sh does, T.2, SA-9845) and
# each control checks this run's objects, not the last run's.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export LABEL=approver-$RUN
  kubectl -n "$NS" create serviceaccount "nobody-$RUN" >/dev/null
  local cm name rest label value
  for cm in pending:approver:false done:approver:true unlabelled::false plan::false; do
    name=${cm%%:*}-$RUN rest=${cm#*:} label=${rest%%:*} value=${rest#*:}
    kubectl -n "$NS" create configmap "$name" --from-literal=approved="$value" >/dev/null
    [ -z "$label" ] || kubectl -n "$NS" label configmap "$name" stakater.com/functional="$LABEL" >/dev/null
  done
  # The Deployment the job restarts and execs into: the image under test,
  # waiting, with a token only exec can read back.
  jq -n --arg name "target-$RUN" --arg image "$IMAGE" --arg token "token-$RUN" --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $name },
    spec: { replicas: 1, selector: { matchLabels: { app: $name } },
      template: { metadata: { labels: { app: $name } }, spec: {
        terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
        containers: [ { name: "target", image: $image, imagePullPolicy: "IfNotPresent",
          command: [ "/bin/bash", "-c", "trap \"exit 0\" TERM; while :; do sleep 1; done" ],
          env: [ { name: "TOKEN", value: $token } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
      } } } }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" rollout status "deployment/target-$RUN" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || true
  # Two pods carrying the label: a completed one, which the cleaner deletes,
  # and a running one, which it must not.
  test_pod "completed-$RUN" 'exit 0'
  test_pod "running-$RUN" 'trap "exit 0" TERM; while :; do sleep 1; done'
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/completed-$RUN" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || true
  kubectl -n "$NS" wait --for=condition=Ready "pod/running-$RUN" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || true
}

test_pod() { # <name> <bash script>: a bare pod of the image under test, carrying this run's label
  jq -n --arg name "$1" --arg image "$IMAGE" --arg script "$2" --arg label "$LABEL" --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: { "stakater.com/functional": $label } },
    spec: { restartPolicy: "Never", terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      containers: [ { name: "pod", image: $image, imagePullPolicy: "IfNotPresent", command: [ "/bin/bash", "-c", $script ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null
}

teardown_file() {
  kubectl -n "$NS" delete job "no-permission-$RUN" "approver-$RUN" "ops-$RUN" "olm-$RUN" "charts-$RUN" "cache-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "pending-$RUN" "done-$RUN" "unlabelled-$RUN" "plan-$RUN" "flags-$RUN" "stdin-$RUN" "applied-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "completed-$RUN" "running-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete deployment "target-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete serviceaccount "nobody-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}

on_openshift() { kubectl api-versions 2>/dev/null | grep -q '^config\.openshift\.io/'; }

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# shellcheck disable=SC2016 # expanded inside the job, not here
SCRIPT='set -euo pipefail
n=$(kubectl get configmaps -l "stakater.com/functional=$LABEL" --no-headers -o custom-columns=N:.metadata.name | awk "END { print NR }")
echo "found $n"
for cm in $(kubectl get configmaps -l "stakater.com/functional=$LABEL" -o name); do
  if kubectl get "$cm" -o jsonpath="{.data.approved}" | grep -qx false; then
    kubectl patch "$cm" --type=json -p="[{\"op\":\"replace\",\"path\":\"/data/approved\",\"value\":\"true\"}]" >/dev/null
    echo "approved $cm"
  fi
done'

approved() { kubectl -n "$NS" get configmap "$1" -o jsonpath='{.data.approved}'; }

# What SCO's ose-cli jobs do, in one job: the install-plan approver's get,
# merge patch and wait; a rollout restart and its status; exec into a pod.
# shellcheck disable=SC2016 # expanded inside the job, not here
OPS='set -euo pipefail
kubectl get configmap "plan-$RUN" -o jsonpath="{.data.approved}" | grep -qx false
kubectl patch configmap "plan-$RUN" --type merge -p "{\"data\":{\"approved\":\"true\"}}" >/dev/null
kubectl wait --for=jsonpath="{.data.approved}"=true "configmap/plan-$RUN" --timeout=30s >/dev/null
echo "approved plan-$RUN"
kubectl rollout restart "deployment/target-$RUN" >/dev/null
kubectl rollout status "deployment/target-$RUN" --timeout=90s >/dev/null
echo "restarted target-$RUN"
pod=$(kubectl get pods -l "app=target-$RUN" -o go-template="{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{\"\n\"}}{{end}}{{end}}" | head -n 1)
kubectl exec "$pod" -- printenv TOKEN'

# On OpenShift: OLM's types through API discovery, and the ClusterVersion
# where the service account may read it.
# shellcheck disable=SC2016 # expanded inside the job, not here
OLM='set -euo pipefail
kubectl get installplans.operators.coreos.com,clusterserviceversions.operators.coreos.com >/dev/null
echo "listed OLM types"
if [ "$(kubectl auth can-i get clusterversions.config.openshift.io)" = yes ]; then
  kubectl get clusterversion version -o name
else
  echo "may not read the ClusterVersion"
fi'

# The rest of what SCO's jobs and charts run, each with its control inside:
# label and annotate by selector, then overwrite (refused without
# --overwrite); delete completed pods by label and field selector; create from
# flags and from stdin, then again (already exists); render with
# create --dry-run=client (which creates nothing) and apply, twice; scale a
# Deployment (refused when --current-replicas does not match).
# shellcheck disable=SC2016 # expanded inside the job, not here
CHARTS='set -euo pipefail
sel="stakater.com/functional=$LABEL"
kubectl label configmaps -l "$sel" "pool-$RUN=worker" >/dev/null
if kubectl label configmaps -l "$sel" "pool-$RUN=infra" >/dev/null 2>&1; then echo "relabelled without --overwrite"; exit 1; fi
kubectl label configmaps -l "$sel" --overwrite "pool-$RUN=infra" >/dev/null
echo "labelled"
kubectl annotate configmaps -l "$sel" "note-$RUN=first" >/dev/null
if kubectl annotate configmaps -l "$sel" "note-$RUN=second" >/dev/null 2>&1; then echo "annotated again without --overwrite"; exit 1; fi
kubectl annotate configmaps -l "$sel" --overwrite "note-$RUN=second" >/dev/null
echo "annotated"
kubectl delete pods -l "$sel" --field-selector=status.phase==Succeeded
kubectl create configmap "flags-$RUN" --from-literal=by=flags >/dev/null
printf "{\"apiVersion\":\"v1\",\"kind\":\"ConfigMap\",\"metadata\":{\"name\":\"stdin-$RUN\"},\"data\":{\"by\":\"stdin\"}}" | kubectl create -f - >/dev/null
echo "created"
if out=$(kubectl create configmap "flags-$RUN" --from-literal=by=again 2>&1); then echo "created twice"; exit 1; fi
case $out in *"\"flags-$RUN\" already exists"*) ;; *) echo "second create: $out"; exit 1 ;; esac
echo "second create refused: already exists"
kubectl create configmap "applied-$RUN" --from-literal=v=1 --dry-run=client -o yaml | grep "name: applied-$RUN" >/dev/null
if kubectl get configmap "applied-$RUN" >/dev/null 2>&1; then echo "dry run created it"; exit 1; fi
kubectl create configmap "applied-$RUN" --from-literal=v=1 --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl create configmap "applied-$RUN" --from-literal=v=2 --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "applied twice"
if kubectl scale "deployment/target-$RUN" --current-replicas=5 --replicas=0 >/dev/null 2>&1; then echo "scaled despite the precondition"; exit 1; fi
kubectl scale "deployment/target-$RUN" --current-replicas=1 --replicas=0 >/dev/null
echo "scaled"'

run_job() { # <name> <service account> [script] [tmp]: run it; print "succeeded" or "failed"
  # With "tmp", an emptyDir on /tmp, as a chart gives a job on a read-only root.
  jq -n --arg name "$1" --arg sa "$2" --arg image "$IMAGE" --arg script "${3:-$SCRIPT}" --arg label "$LABEL" --arg run "$RUN" --arg tmp "${4:-}" '{
    apiVersion: "batch/v1", kind: "Job", metadata: { name: $name },
    spec: { backoffLimit: 0, template: { spec: ({
      restartPolicy: "Never", serviceAccountName: $sa,
      securityContext: { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } },
      containers: [ ({ name: "job", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", $script ], env: [ { name: "LABEL", value: $label }, { name: "RUN", value: $run } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } }
        + (if $tmp == "" then {} else { volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ] } end)) ]
    } + (if $tmp == "" then {} else { volumes: [ { name: "tmp", emptyDir: {} } ] } end)) } } }' | kubectl -n "$NS" apply -f - >/dev/null
  local deadline=$(($(date +%s) + TIMEOUT)) s f
  while :; do
    s=$(kubectl -n "$NS" get job "$1" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)
    f=$(kubectl -n "$NS" get job "$1" -o jsonpath='{.status.failed}' 2>/dev/null || true)
    [ "${s:-0}" -ge 1 ] && { echo succeeded; return; }
    [ "${f:-0}" -ge 1 ] && { echo failed; return; }
    [ "$(date +%s)" -ge "$deadline" ] && { echo "timed out"; return; }
    sleep 2
  done
}

@test "control: as a service account without permissions the job fails with Forbidden and changes nothing" {
  run run_job "no-permission-$RUN" "nobody-$RUN"
  assert_output failed
  run kubectl -n "$NS" logs "job/no-permission-$RUN"
  assert_output --partial Forbidden
  run approved "pending-$RUN"
  assert_output false
}

@test "a bash job lists, counts (awk), filters (grep) and patches ConfigMaps through the API: the pending one is approved" {
  run run_job "approver-$RUN" kubectl
  assert_output succeeded
  run kubectl -n "$NS" logs "job/approver-$RUN"
  assert_line 'found 2'
  assert_line "approved configmap/pending-$RUN"
  assert_equal "$(printf '%s\n' "$output" | grep -c '^approved ')" 1
  run approved "pending-$RUN"
  assert_output true
}

# SA-9927: HOME is /tmp, so on a read-only root with an emptyDir on /tmp (what
# a chart mounts) kubectl keeps its discovery cache there, with no warning.
@test "with an emptyDir on /tmp and a read-only root, kubectl writes its discovery cache under HOME" {
  run run_job "cache-$RUN" kubectl 'kubectl get configmaps -o name >/dev/null 2>"$HOME/err" || exit 1
[ ! -s "$HOME/err" ] || { cat "$HOME/err"; echo "kubectl wrote to stderr"; }
echo "home $HOME"
[ -d "$HOME/.kube/cache/discovery" ] && echo "discovery cache written"' tmp
  assert_output succeeded
  run kubectl -n "$NS" logs "job/cache-$RUN"
  assert_line "home /tmp"
  assert_line "discovery cache written"
  refute_line "kubectl wrote to stderr"
}

@test "control: the ConfigMap without the label is left alone" {
  run approved "unlabelled-$RUN"
  assert_output false
}

@test "as SCO's jobs use ose-cli: get, merge patch and wait; rollout restart and status; exec into a pod" {
  before=$(kubectl -n "$NS" get deployment "target-$RUN" -o jsonpath='{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}')
  run run_job "ops-$RUN" kubectl "$OPS"
  assert_output succeeded
  run kubectl -n "$NS" logs "job/ops-$RUN"
  assert_line "approved plan-$RUN"
  assert_line "restarted target-$RUN"
  # exec read the token from inside the pod
  assert_line "token-$RUN"
  run approved "plan-$RUN"
  assert_output true
  run kubectl -n "$NS" get deployment "target-$RUN" -o jsonpath='{.spec.template.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}'
  refute_output ""
  refute_output "$before"
}

@test "on OpenShift: lists OLM's InstallPlans and ClusterServiceVersions, and the ClusterVersion where it may" {
  on_openshift || skip "not OpenShift: OLM's types and the ClusterVersion are not served here"
  run run_job "olm-$RUN" kubectl "$OLM"
  assert_output succeeded
  run kubectl -n "$NS" logs "job/olm-$RUN"
  assert_line "listed OLM types"
  assert_output --regexp 'clusterversion\.config\.openshift\.io/version|may not read the ClusterVersion'
}

labels_and_notes() { # <configmap>: "<pool label>/<note annotation>" of this run
  kubectl -n "$NS" get configmap "$1" -o jsonpath="{.metadata.labels.pool-$RUN}/{.metadata.annotations.note-$RUN}"
}

@test "as SCO's jobs and charts use them: label, annotate, delete by selector, create, dry-run and apply, scale" {
  result=$(run_job "charts-$RUN" kubectl "$CHARTS")
  run kubectl -n "$NS" logs "job/charts-$RUN"
  printf '%s\n' "$output" # the job's log, shown if a case fails
  assert_equal "$result" succeeded
  assert_line labelled
  assert_line annotated
  assert_line --partial "pod \"completed-$RUN\" deleted"
  assert_line created
  assert_line "second create refused: already exists"
  assert_line "applied twice"
  assert_line scaled
  run labels_and_notes "pending-$RUN"
  assert_output infra/second
  run labels_and_notes "done-$RUN"
  assert_output infra/second
  run kubectl -n "$NS" get pod "completed-$RUN" --ignore-not-found -o name
  assert_output ""
  run kubectl -n "$NS" get configmap "flags-$RUN" "stdin-$RUN" "applied-$RUN" -o jsonpath='{.items[*].data.by} {.items[*].data.v}'
  assert_output "flags stdin 2"
  run kubectl -n "$NS" get deployment "target-$RUN" -o jsonpath='{.spec.replicas}'
  assert_output 0
}

@test "control: the unlabelled ConfigMap gets no label or annotation, and the running pod with the label is not deleted" {
  run labels_and_notes "unlabelled-$RUN"
  assert_output /
  run kubectl -n "$NS" get pod "running-$RUN" -o jsonpath='{.status.phase}'
  assert_output Running
}
