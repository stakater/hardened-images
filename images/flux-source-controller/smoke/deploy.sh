#!/usr/bin/env bash
# Deploy Flux for the smoke test (scripts/smoke-test.sh), with the image under
# test as one of its controllers. Shared by the four Flux images: their own
# smoke/deploy.sh runs this one, and so does stacks/flux.
#
# Flux's controllers only work together, so this installs Flux's own
# install.yaml, v2.10.2, pinned by checksum, with:
#   - the image under test (TEST_IMAGE) as the controller named by
#     FLUX_COMPONENT (default: the image's name without "flux-", from
#     TEST_NAME);
#   - for the other three, FLUX_<CONTROLLER>_IMAGE: upstream's images, pinned
#     by digest in tools.env, unless the caller sets ours (the stack).
# Only those four controllers, their CRDs, service accounts and services are
# taken from it, and changed so a test keeps to its own namespace:
#   - everything is in TEST_NAMESPACE, and the controllers watch only it
#     (--watch-all-namespaces=false, upstream's flag);
#   - upstream's cluster role for Flux's own kinds is kept, named after the
#     namespace; its cluster-admin binding for kustomize-controller and
#     helm-controller is replaced by the namespace's admin role (what they
#     apply here stays here);
#   - not taken: the namespace, the quota for system-cluster-critical pods
#     (and that priority class), fsGroup 1337 (restricted-v2 refuses a group
#     outside the namespace's range), the aggregated view and edit roles, and
#     the network policies: one lets every pod reach anywhere, which would
#     undo the no-internet policy of the smoke test.
# The pods meet restricted pod security. The controller under test also runs
# as the arbitrary UID in group 0 (TEST_RUN_AS_USER), with no route to the
# internet: the init container handed over as TEST_NO_INTERNET_INIT and the
# label stakater.com/no-internet. smoke/cleanup.sh removes what this creates
# outside the namespace.
#
# Next to Flux it runs flux-fixture, the server the functional tests use: Git
# over HTTP (git-http-backend), a Helm chart repository and a webhook
# receiver, all in the namespace, so nothing is fetched from the internet. It
# is GO_IMAGE (tools.env), which has git, running a few lines of Go's
# standard library (no module is downloaded).
#
# Passes when the four controllers and the fixture are available and the
# controller under test runs TEST_IMAGE without restarts.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
COMPONENT=${FLUX_COMPONENT:-${TEST_NAME#flux-}}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
CONTROLLERS="source-controller kustomize-controller helm-controller notification-controller"

# Flux's install.yaml, from its release, checked against the checksum of the
# file fetched on 2026-12-13 (it matches flux_2.10.2_checksums.txt). It names
# the controllers' versions: each image's upstream.version must be the one it
# runs (checked below). Bump this with them.
FLUX_VERSION=v2.10.2
INSTALL_SHA256=428a968ef6b2bcb3c2b9b99ec03add8cf2384374c2df3fedb2e8c32e3c8fc374
INSTALL_URL=https://github.com/fluxcd/flux2/releases/download/$FLUX_VERSION/install.yaml

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
case " $CONTROLLERS " in *" $COMPONENT "*) ;; *) die "FLUX_COMPONENT must be one of: $CONTROLLERS; got '$COMPONENT'" ;; esac

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
install="$ROOT/.ctx/charts/flux-install-$FLUX_VERSION.yaml"
if [ ! -f "$install" ] || [ "$(sha256 "$install")" != "$INSTALL_SHA256" ]; then
  mkdir -p "$(dirname "$install")"
  curl -fsSL --retry 3 -o "$install.part" "$INSTALL_URL" || die "could not download $INSTALL_URL"
  got=$(sha256 "$install.part")
  [ "$got" = "$INSTALL_SHA256" ] || {
    rm -f "$install.part"
    die "$INSTALL_URL has checksum $got, expected $INSTALL_SHA256"
  }
  mv "$install.part" "$install"
fi
manifests=$(kubectl create --dry-run=client -o json -f "$install" | jq -s '[.[] | select(.kind != null)]') ||
  die "could not read Flux's install.yaml"

# upstream_tag <controller>: the version install.yaml runs it at.
upstream_tag() {
  jq -r --arg c "$1" '.[] | select(.kind == "Deployment" and .metadata.name == $c)
    | .spec.template.spec.containers[0].image | sub("^.*:"; "")' <<<"$manifests"
}
want=$(upstream_tag "$COMPONENT")
if [ -n "${TEST_PACKAGE_VERSION:-}" ] && [ "$TEST_PACKAGE_VERSION" != "$want" ]; then
  die "the image is $COMPONENT $TEST_PACKAGE_VERSION, but Flux $FLUX_VERSION runs $want: update FLUX_VERSION and INSTALL_SHA256 to the Flux release that runs it"
fi

images='{}'
for c in $CONTROLLERS; do
  if [ "$c" = "$COMPONENT" ]; then
    ref=$IMAGE
  else
    var=FLUX_$(printf '%s' "$c" | tr 'a-z-' 'A-Z_')_IMAGE
    ref=${!var:?$var must be set (tools.env)}
    # A pinned upstream image must be the version install.yaml runs.
    case "$ref" in ghcr.io/fluxcd/*@*)
      tag=$(upstream_tag "$c")
      case "$ref" in *":$tag@"*) ;; *) die "$var is $ref, not $c $tag, the version Flux $FLUX_VERSION runs" ;; esac
      ;;
    esac
  fi
  images=$(jq -c --arg c "$c" --arg ref "$ref" '. + { ($c): $ref }' <<<"$images")
done

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
manifests=$(jq --arg ns "$NS" --arg c "$COMPONENT" --arg uid "$uid" --arg init "$init" --argjson images "$images" '
  def ours: (.metadata.labels["app.kubernetes.io/component"] // "") as $x | $images | has($x);
  def sa($n): { kind: "ServiceAccount", name: $n, namespace: $ns };
  { apiVersion: "v1", kind: "List", items: ([ .[]
    | select((.kind == "CustomResourceDefinition" and ours)
        or ((.kind == "ServiceAccount" or .kind == "Service" or .kind == "Deployment") and ours)
        or ((.kind == "ClusterRole" or .kind == "ClusterRoleBinding") and .metadata.name == "crd-controller"))
    | if .kind == "CustomResourceDefinition" then .
      elif .kind == "ClusterRole" then .metadata.name = "flux-crd-controller-" + $ns
      elif .kind == "ClusterRoleBinding" then
        .metadata.name = "flux-crd-controller-" + $ns
        | .roleRef.name = "flux-crd-controller-" + $ns
        | .subjects = [ $images | keys[] | sa(.) ]
      else .metadata.namespace = $ns end
    | if .kind == "Deployment" then
        .metadata.name as $d
        | .spec.template.spec |= (
            del(.priorityClassName)
            | .securityContext = { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            | .containers[0].image = $images[$d]
            | .containers[0].args |= map(sub("flux-system"; $ns) | if . == "--watch-all-namespaces" then "--watch-all-namespaces=false" else . end))
        | if $d == $c then
            .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
            | .spec.template.spec.securityContext += (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)
            | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end)
          else . end
      else . end ]
    # kustomize-controller and helm-controller apply what they reconcile in
    # this namespace only: its admin role, not upstream'"'"'s cluster-admin.
    + [ { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
          metadata: { name: "flux-reconciler", namespace: $ns },
          roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "admin" },
          subjects: [ sa("kustomize-controller"), sa("helm-controller") ] } ]) }' <<<"$manifests") ||
  die "could not render Flux's install.yaml"
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$manifests")" = 4 ] ||
  die "Flux's install.yaml did not give the four controllers"

# The fixture: Git, charts and webhooks over HTTP, from the namespace.
fixture=$(jq -n --arg ns "$NS" --arg image "${GO_IMAGE:?GO_IMAGE must be set (tools.env)}" --arg uid "$uid" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "flux-fixture", namespace: $ns },
      data: { "server.go": "package main

import (
\t\"io\"
\t\"log\"
\t\"net/http\"
\t\"net/http/cgi\"
\t\"os\"
\t\"path/filepath\"
)

func main() {
\t// Git over smart HTTP: /git/<name>.git is /srv/git/<name>.git.
\thttp.Handle(\"/git/\", &cgi.Handler{
\t\tPath: \"/usr/lib/git-core/git-http-backend\",
\t\tRoot: \"/git\",
\t\tEnv:  []string{\"GIT_PROJECT_ROOT=/srv/git\", \"GIT_HTTP_EXPORT_ALL=1\"},
\t})
\t// Helm chart repositories: /charts/<name>/index.yaml and its charts.
\thttp.Handle(\"/charts/\", http.StripPrefix(\"/charts/\", http.FileServer(http.Dir(\"/srv/charts\"))))
\t// Webhooks: every request to /hook/<name> is kept in /srv/hooks/<name>/.
\thttp.HandleFunc(\"/hook/\", func(w http.ResponseWriter, r *http.Request) {
\t\tdir := filepath.Join(\"/srv/hooks\", filepath.Base(r.URL.Path))
\t\tf, err := os.CreateTemp(dir, \"*.json\")
\t\tif err == nil {
\t\t\t_, err = io.Copy(f, r.Body)
\t\t\tf.Close()
\t\t}
\t\tif err != nil {
\t\t\thttp.Error(w, err.Error(), http.StatusInternalServerError)
\t\t}
\t})
\tlog.Fatal(http.ListenAndServe(\":8080\", nil))
}
" } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "flux-fixture", namespace: $ns },
      spec: { selector: { app: "flux-fixture" }, ports: [ { name: "http", port: 8080, targetPort: 8080 } ] } },
    { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "flux-fixture", namespace: $ns },
      spec: { replicas: 1, selector: { matchLabels: { app: "flux-fixture" } },
        template: { metadata: { labels: { app: "flux-fixture" } },
          spec: {
            automountServiceAccountToken: false,
            securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
              + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
            containers: [ {
              name: "server", image: $image,
              command: [ "sh", "-c", "mkdir -p /srv/git /srv/charts /srv/hooks /srv/work && exec go run /etc/fixture/server.go" ],
              env: [
                { name: "HOME", value: "/tmp" }, { name: "GOCACHE", value: "/tmp/go-cache" }, { name: "GOPATH", value: "/tmp/go" },
                { name: "GOTOOLCHAIN", value: "local" }, { name: "GOPROXY", value: "off" }, { name: "CGO_ENABLED", value: "0" },
                { name: "GIT_AUTHOR_NAME", value: "flux test" }, { name: "GIT_AUTHOR_EMAIL", value: "flux-test@example.invalid" },
                { name: "GIT_COMMITTER_NAME", value: "flux test" }, { name: "GIT_COMMITTER_EMAIL", value: "flux-test@example.invalid" } ],
              ports: [ { name: "http", containerPort: 8080 } ],
              readinessProbe: { httpGet: { path: "/charts/", port: 8080 }, periodSeconds: 2 },
              securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
              volumeMounts: [ { name: "srv", mountPath: "/srv" }, { name: "tmp", mountPath: "/tmp" },
                { name: "server", mountPath: "/etc/fixture", readOnly: true } ] } ],
            volumes: [ { name: "srv", emptyDir: {} }, { name: "tmp", emptyDir: {} },
              { name: "server", configMap: { name: "flux-fixture" } } ] } } } } ] }')

# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply Flux's install.yaml"
kubectl apply -f - <<<"$fixture" >/dev/null || die "could not apply the fixture server"

for c in $CONTROLLERS; do
  kubectl -n "$NS" rollout status "deployment/$c" --timeout="$((TIMEOUT * 2))s" >/dev/null || die "$c did not become available"
done
# The fixture compiles its server first: give it longer.
kubectl -n "$NS" rollout status deployment/flux-fixture --timeout="$((TIMEOUT * 4))s" >/dev/null ||
  die "the fixture server did not become available"

image=$(kubectl -n "$NS" get "deployment/$COMPONENT" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "the $COMPONENT runs $image, not the image under test ($IMAGE)"
echo "ok   - Flux $FLUX_VERSION is up from its install.yaml; its $COMPONENT runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
echo "ok   - the Git, chart and webhook server is up in the namespace"

restarts=$(kubectl -n "$NS" get pods -l "app=$COMPONENT" -o jsonpath='{.items[*].status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || die "the $COMPONENT restarted ($restarts)"
echo "ok   - no restarts"
