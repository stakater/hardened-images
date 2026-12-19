#!/usr/bin/env bash
# Deploy Argo CD for the smoke test (scripts/smoke-test.sh), story B.
#
# Upstream's own namespaced install, from the pinned source
# (manifests/namespace-install.yaml: Argo CD manages only its own namespace,
# with Roles, no cluster roles), plus its three CRDs (manifests/crds/), with
# these changes:
#   - every Argo CD component runs the image under test: the API server, the
#     repo server (and its copyutil init container), the application
#     controller, the ApplicationSet controller, the notifications controller,
#     and the init container that makes the cache's password;
#   - the cache is our Valkey (VALKEY_IMAGE, tools.env), never Redis
#     (docs/licences.md), with upstream's arguments unchanged;
#   - Dex is left out: it is images/dex, and Argo CD does not start it unless
#     an SSO connector is configured (the wrapper it runs, argocd-dex, is the
#     same binary as every other component);
#   - every pod runs under restricted pod security as an arbitrary UID in
#     group 0 (TEST_RUN_AS_USER; upstream's fixed UID 999 of the cache is
#     dropped where the cluster assigns one) with no route to the internet
#     (TEST_NO_INTERNET_INIT and the label stakater.com/no-internet);
#   - images are not pulled again when present (kind loads the image under
#     test);
#   - the cluster Argo CD deploys to is this cluster, limited to this
#     namespace, with the rights to manage it (a cluster secret and a Role,
#     as `argocd cluster add --namespace` makes).
# Next to it, a git server for the functional test: a pod of GIT_SERVER_IMAGE
# (tools.env) serving one repository, apps.git, over git's smart HTTP.
#
# Passes when every Deployment and StatefulSet is available, each Argo CD
# container runs TEST_IMAGE, nothing restarted, and the git server answers.
# smoke/cleanup.sh removes the CRDs this run installed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
VALKEY=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}
GIT=${GIT_SERVER_IMAGE:?GIT_SERVER_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
manifest="$SRC/manifests/namespace-install.yaml"
crds="$SRC/manifests/crds"
[ -f "$manifest" ] && [ -d "$crds" ] ||
  die "no $manifest or $crds (was the image built here, so that its source is in .ctx/?)"
version=$(cat "$SRC/VERSION" 2>/dev/null || true)
if [ -n "${TEST_PACKAGE_VERSION:-}" ] && [ "v$version" != "$TEST_PACKAGE_VERSION" ]; then
  die "the source in $SRC is Argo CD $version, the image is $TEST_PACKAGE_VERSION"
fi

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
container_security=$(jq -cn --arg uid "$uid" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] },
    seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')

# The CRDs first, server-side: they are too large for client-side apply's
# annotation.
for crd in application appproject applicationset; do
  kubectl apply --server-side --force-conflicts -f "$crds/$crd-crd.yaml" >/dev/null || die "could not apply the $crd CRD"
done
# Polled: kubectl wait fails at once on a CRD that has no status yet.
established() {
  local crd
  for crd in applications appprojects applicationsets; do
    [ "$(kubectl get crd "$crd.argoproj.io" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)" = True ] || return 1
  done
}
deadline=$(($(date +%s) + TIMEOUT))
until established; do
  [ "$(date +%s)" -lt "$deadline" ] || die "Argo CD's CRDs were not established within ${TIMEOUT}s"
  sleep 2
done

# kubectl prints one JSON object per manifest, not a List: gather them into one,
# without the namespace the dry run filled in (default). Upstream's
# RoleBindings name their service accounts without a namespace (kubectl -n
# fills in the object's, not the subject's): they get this one.
rendered=$(kubectl create --dry-run=client -o json -f "$manifest" |
  jq -s --arg ns "$NS" --arg image "$IMAGE" --arg valkey "$VALKEY" --arg uid "$uid" \
    --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '
    def run(c): c | if (.image | startswith("quay.io/argoproj/argocd:")) then .image = $image
      elif (.image | test("(^|/)redis:")) then .image = $valkey
      else error("an image this test does not replace: " + .image) end
      | .imagePullPolicy = "IfNotPresent"
      | .securityContext = ((.securityContext // {}) | del(.runAsUser) + $sc);
    { apiVersion: "v1", kind: "List", items: [ .[] | (.items // [.])[]
      | del(.metadata.namespace)
      | if .kind == "RoleBinding" then .subjects |= map(if .kind == "ServiceAccount" then .namespace = $ns else . end) else . end
      | select((.kind == "Deployment" and .metadata.name == "argocd-dex-server") | not)
      | if (.kind == "Deployment" or .kind == "StatefulSet") then
          .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
          | .spec.template.spec.securityContext = ((.spec.template.spec.securityContext // {}) | del(.runAsUser) + $pod)
          | .spec.template.spec.containers |= map(run(.))
          | .spec.template.spec.initContainers = ($init + ((.spec.template.spec.initContainers // []) | map(run(.))))
        else . end ] }') || die "could not render upstream's $manifest"
[ "$(jq '[.items[] | select(.kind == "Deployment" or .kind == "StatefulSet")] | length' <<<"$rendered")" = 6 ] ||
  die "expected six workloads in upstream's namespaced install without Dex (server, repo server, Valkey, ApplicationSet controller, notifications controller, application controller)"
kubectl -n "$NS" apply -f - <<<"$rendered" >/dev/null || die "could not apply upstream's namespaced install"

# This cluster, limited to this namespace: a cluster secret, and the rights
# to manage this namespace's objects for the application controller and the
# API server (upstream's namespaced Roles let them read Argo CD's own
# configuration only; `argocd cluster add --namespace` grants the rest the
# same way, with a Role in the managed namespace).
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not register the cluster"
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: argocd-manage-namespace
rules:
- apiGroups: ["*"]
  resources: ["*"]
  verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-manage-namespace
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: argocd-manage-namespace
subjects:
- kind: ServiceAccount
  name: argocd-application-controller
  namespace: $NS
- kind: ServiceAccount
  name: argocd-server
  namespace: $NS
---
apiVersion: v1
kind: Secret
metadata:
  name: cluster-in-namespace
  labels:
    argocd.argoproj.io/secret-type: cluster
stringData:
  name: in-namespace
  server: https://kubernetes.default.svc
  namespaces: $NS
  config: '{"tlsClientConfig":{"insecure":false}}'
YAML

# The git server: one bare repository, apps.git, with a first commit, served
# over git's smart HTTP by git http-backend under Python's CGI server. The
# functional test commits to it with kubectl exec (a work tree in /srv/work).
git_script='set -eu
mkdir -p /srv/www/cgi-bin /srv/git /srv/work
printf "#!/bin/sh\nGIT_PROJECT_ROOT=/srv/git GIT_HTTP_EXPORT_ALL=1 exec git http-backend\n" >/srv/www/cgi-bin/git
chmod 0755 /srv/www/cgi-bin/git
git init -q --bare -b main /srv/git/apps.git
git clone -q /srv/git/apps.git /srv/work/apps 2>/dev/null
cd /srv/work/apps
echo "Argo CD functional test repository" >README.md
git add README.md && git commit -q -m "first commit" && git push -q origin HEAD:main
cd /srv/www && exec python3 -W ignore -m http.server --cgi 8080'
jq -n --arg image "$GIT" --arg script "$git_script" --argjson pod "$pod_security" --argjson sc "$container_security" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Service", metadata: { name: "git" },
      spec: { selector: { app: "git-server" }, ports: [ { port: 8080, targetPort: 8080 } ] } },
    { apiVersion: "v1", kind: "Pod", metadata: { name: "git", labels: { app: "git-server" } },
      spec: { securityContext: $pod, containers: [ {
        name: "git", image: $image, imagePullPolicy: "IfNotPresent",
        command: ["sh", "-c", $script],
        env: [ { name: "HOME", value: "/srv" },
          { name: "GIT_AUTHOR_NAME", value: "functional test" }, { name: "GIT_AUTHOR_EMAIL", value: "test@example.invalid" },
          { name: "GIT_COMMITTER_NAME", value: "functional test" }, { name: "GIT_COMMITTER_EMAIL", value: "test@example.invalid" } ],
        ports: [ { containerPort: 8080 } ],
        readinessProbe: { tcpSocket: { port: 8080 }, periodSeconds: 2 },
        securityContext: $sc,
        volumeMounts: [ { name: "srv", mountPath: "/srv" }, { name: "tmp", mountPath: "/tmp" } ] } ],
        volumes: [ { name: "srv", emptyDir: {} }, { name: "tmp", emptyDir: {} } ] } } ] }' |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not start the git server"

for w in $(kubectl -n "$NS" get deployments,statefulsets -o name); do
  kubectl -n "$NS" rollout status "$w" --timeout="$((TIMEOUT * 3))s" >/dev/null || {
    kubectl -n "$NS" describe "$w" | tail -n 15 >&2 || true
    kubectl -n "$NS" logs "$w" --all-containers --tail=20 >&2 || true
    die "$w did not become available within $((TIMEOUT * 3))s"
  }
done
kubectl -n "$NS" wait --for=condition=Ready pod/git --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" logs git --tail=20 >&2 || true
  die "the git server did not become ready"
}

pods=$(kubectl -n "$NS" get pods -o json)
others=$(jq -r --arg image "$IMAGE" --arg valkey "$VALKEY" '[ .items[] | select(.metadata.name != "git")
  | .spec.containers[], (.spec.initContainers // [])[] | select(.name != "wait-for-no-internet")
  | select(.image != $image and .image != $valkey) | .image ] | unique | join(" ")' <<<"$pods")
[ -z "$others" ] || die "containers run images other than the one under test and Valkey: $others"
restarts=$(jq -r '[ .items[].status.containerStatuses[]?.restartCount ] | add // 0' <<<"$pods")
[ "$restarts" = 0 ] || die "a container restarted ($restarts restarts)"
echo "ok   - Argo CD ${version:+v$version }is up from upstream's namespaced install: its server, repo server, application controller, ApplicationSet and notifications controllers run the image under test, its cache runs our Valkey (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet}); no restarts"
