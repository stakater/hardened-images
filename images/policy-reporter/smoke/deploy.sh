#!/usr/bin/env bash
# Deploy Kyverno Policy Reporter for the smoke test (scripts/smoke-test.sh),
# without Kyverno.
#
# Policy Reporter watches PolicyReport and ClusterPolicyReport resources
# (wgpolicyk8s.io/v1alpha2) and exits at start-up if the cluster serves none
# ("no valid reporting API group found in the cluster"). A policy engine
# installs those CRDs; here nothing else does, so this makes:
#   - the two wgpolicyk8s.io CRDs, from the Kubernetes policy working group's
#     repository (kubernetes-sigs/wg-policy-prototypes, Apache-2.0), pinned by
#     commit and checked by sha256, installed only where the cluster serves
#     neither (a served CRD is never touched, ADR-007 rev 6 rule 2; the CRD
#     guard, smoke/crd-groups.txt, refuses a cluster that already has them);
#   - upstream's ClusterRole, from the pinned upstream source
#     (manifests/policy-reporter/install.yaml), named <namespace>-policy-reporter,
#     without its aggregate-to-admin label, and its binding to this
#     namespace's service account; upstream's Role for Secrets in the
#     namespace (unused without targets, but upstream grants it);
#   - in TEST_NAMESPACE, Policy Reporter as one Deployment and its Service,
#     with the arguments upstream's chart gives it: the REST API and metrics
#     on, port 8080, SQLite at /sqlite (an emptyDir), /tmp an emptyDir.
#
# The pod runs under restricted pod security: non-root (TEST_RUN_AS_USER in
# group 0, or the cluster's UID), no capabilities, no privilege escalation, a
# read-only root filesystem, the default seccomp profile; and with no route to
# the internet (TEST_NO_INTERNET_INIT and the label stakater.com/no-internet).
# smoke/cleanup.sh removes what this makes outside the namespace.
#
# Passes when the Deployment is available (its readiness probe is /ready,
# which waits for the report informers to sync) and has not restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
RBAC_FILE="$SRC/manifests/policy-reporter/install.yaml"
[ -f "$RBAC_FILE" ] || die "$SRC is not Policy Reporter's source: no manifests/policy-reporter/install.yaml"

# The CRDs: kubernetes-sigs/wg-policy-prototypes at this commit (its master,
# 2025-05-21), policy-report/crd/wgpolicyk8s.io/v1alpha2/. Each file defines
# v1alpha1, v1alpha2 and v1beta1; Policy Reporter v3.11.2 reads v1alpha2.
CRD_COMMIT=ed0ca5a1c7788055074c7500915b76fc4518ed33
CRD_BASE=https://raw.githubusercontent.com/kubernetes-sigs/wg-policy-prototypes/$CRD_COMMIT/policy-report/crd/wgpolicyk8s.io/v1alpha2
crd_sha256() { # <plural>
  case "$1" in
    policyreports) echo 04cae1b4158ba59debed7c702e8dee4434d583cff9aa8ab00add54b6a63c56b5 ;;
    clusterpolicyreports) echo 8bb518a3f12e6cb199c8cc252970d9a8383f419e0b59e8312f4a2c1105710919 ;;
    *) return 1 ;;
  esac
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
crd_file() { # <plural>: the pinned CRD file, downloaded once and checked
  local plural=$1 want file got
  want=$(crd_sha256 "$plural")
  file="$ROOT/.ctx/policy-reporter-crds/$CRD_COMMIT/wgpolicyk8s.io_$plural.yaml"
  if [ ! -f "$file" ] || [ "$(sha256 "$file")" != "$want" ]; then
    mkdir -p "$(dirname "$file")"
    curl -fsSL --retry 3 -o "$file.part" "$CRD_BASE/wgpolicyk8s.io_$plural.yaml" || die "could not download the $plural CRD from $CRD_BASE"
    got=$(sha256 "$file.part")
    [ "$got" = "$want" ] || {
      rm -f "$file.part"
      die "the $plural CRD from $CRD_BASE has checksum $got, expected $want"
    }
    mv "$file.part" "$file"
  fi
  printf '%s\n' "$file"
}

missing=$(unserved wgpolicyk8s.io/v1alpha2 policyreports clusterpolicyreports) ||
  die "could not read which wgpolicyk8s.io/v1alpha2 resources the cluster serves"
[ -n "$missing" ] ||
  die "the cluster already serves wgpolicyk8s.io/v1alpha2 (a policy engine is installed): this test installs those CRDs itself and never changes a served one"
[ "$(printf '%s\n' "$missing" | grep -c .)" = 2 ] ||
  die "the cluster serves only part of wgpolicyk8s.io/v1alpha2 (missing: $(printf '%s' "$missing" | paste -sd' ' -)): this test installs all of it or none"
pr=$(crd_file policyreports)
cpr=$(crd_file clusterpolicyreports)
# Server-side: the CRDs are too large for the last-applied annotation.
kubectl apply --server-side -f "$pr" -f "$cpr" >/dev/null || die "could not install the wgpolicyk8s.io CRDs"
kubectl wait --for=condition=Established --timeout=60s \
  crd/policyreports.wgpolicyk8s.io crd/clusterpolicyreports.wgpolicyk8s.io >/dev/null ||
  die "the wgpolicyk8s.io CRDs did not become established"
listable() { kubectl get policyreports.wgpolicyk8s.io -n "$NS" >/dev/null 2>&1; }
eventually 30 listable ||
  die "the API server does not serve policyreports.wgpolicyk8s.io after the CRD was established"
echo "ok   - wgpolicyk8s.io CRDs (PolicyReport, ClusterPolicyReport) installed from kubernetes-sigs/wg-policy-prototypes at $CRD_COMMIT, checksums checked"

# Upstream's RBAC, from the pinned source, for this run only. kubectl prints
# a multi-document file as one JSON object per document, so the stream is
# slurped (-s) into one array first (CI run 52017456532: without it each
# document was checked alone, and none held both roles).
rbac=$(kubectl create --dry-run=client -o json -f "$RBAC_FILE") || die "could not read upstream's RBAC in $RBAC_FILE"
rbac=$(jq -s --arg ns "$NS" '
  [ .[] | (if .kind == "List" then .items[] else . end) | select(.kind == "ClusterRole" or .kind == "Role") ] as $roles
  | ($roles | map(select(.kind == "ClusterRole"))) as $cr
  | ($roles | map(select(.kind == "Role"))) as $r
  | if ($cr | length) != 1 or ($r | length) != 1 then error("expected one ClusterRole and one Role in upstream'"'"'s install.yaml") else . end
  | { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole",
        metadata: { name: ($ns + "-policy-reporter") }, rules: $cr[0].rules },
      { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding",
        metadata: { name: ($ns + "-policy-reporter") },
        roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: ($ns + "-policy-reporter") },
        subjects: [ { kind: "ServiceAccount", name: "policy-reporter", namespace: $ns } ] },
      { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role",
        metadata: { name: "policy-reporter-secret-reader", namespace: $ns }, rules: $r[0].rules },
      { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
        metadata: { name: "policy-reporter-secret-reader", namespace: $ns },
        roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "policy-reporter-secret-reader" },
        subjects: [ { kind: "ServiceAccount", name: "policy-reporter", namespace: $ns } ] } ] }' <<<"$rbac") ||
  die "upstream's install.yaml did not give the ClusterRole and Role expected"
kubectl -n "$NS" create serviceaccount policy-reporter --dry-run=client -o json | kubectl -n "$NS" apply -f - >/dev/null ||
  die "could not create the service account"
kubectl apply -f - <<<"$rbac" >/dev/null || die "could not apply upstream's RBAC"
echo "ok   - upstream's ClusterRole (as $NS-policy-reporter, not aggregated to admin) and Role, bound to $NS's service account"

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
jq -n --arg image "$IMAGE" --arg uid "$uid" --arg init "$init" '{
  apiVersion: "v1", kind: "List", items: [
  { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "policy-reporter" },
    spec: {
      replicas: 1, strategy: { type: "Recreate" },
      selector: { matchLabels: { "app.kubernetes.io/name": "policy-reporter" } },
      template: {
        metadata: { labels: { "app.kubernetes.io/name": "policy-reporter", "stakater.com/no-internet": "true" } },
        spec: {
          serviceAccountName: "policy-reporter",
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          initContainers: (if $init == "" then [] else [ $init | fromjson ] end),
          containers: [ {
            name: "policy-reporter", image: $image,
            args: [ "--port=8080", "--dbfile=/sqlite/database.db", "--metrics-enabled=true",
              "--rest-enabled=true", "--lease-name=policy-reporter", "--template-dir=/app/templates" ],
            env: [ { name: "POD_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } } ],
            ports: [ { name: "http", containerPort: 8080, protocol: "TCP" } ],
            readinessProbe: { httpGet: { path: "/ready", port: "http" }, periodSeconds: 3 },
            livenessProbe: { httpGet: { path: "/healthz", port: "http" } },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ "ALL" ] } },
            volumeMounts: [ { name: "sqlite", mountPath: "/sqlite" }, { name: "tmp", mountPath: "/tmp" } ] } ],
          volumes: [ { name: "sqlite", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
        } } } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "policy-reporter" },
    spec: { selector: { "app.kubernetes.io/name": "policy-reporter" },
      ports: [ { name: "http", port: 8080, targetPort: "http" } ] } } ] }' |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not create the Deployment and Service"

kubectl -n "$NS" rollout status deployment/policy-reporter --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -l app.kubernetes.io/name=policy-reporter -o wide >&2 || true
  kubectl -n "$NS" logs deployment/policy-reporter --all-containers --tail=50 >&2 || true
  die "Policy Reporter did not become available"
}
echo "ok   - Policy Reporter is up and ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

sleep 5
restarts=$(kubectl -n "$NS" get pods -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)
  | .status.containerStatuses[]? | select(.restartCount > 0) | "\(.name) (\(.restartCount))"] | join(", ")')
[ -z "$restarts" ] || die "containers restarted: $restarts"
echo "ok   - no restarts"
