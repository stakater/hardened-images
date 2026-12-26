#!/usr/bin/env bash
# Smoke test for a Crossplane package (kind: xpkg): a real Crossplane installs it.
# Run by scripts/smoke-test.sh in place of the generic pod, with TEST_NAMESPACE,
# TEST_IMAGE, TEST_NAME, TEST_PACKAGE_TYPE (provider or function),
# TEST_PACKAGE_VERSION, TEST_TIMEOUT and TEST_RUN_AS_USER set, and optionally
# TEST_WRITABLE (image.yaml's smoke.writable).
#
# Crossplane does not run an image we hand it. It pulls a package from a
# registry, reads /package.yaml from it, installs the CRDs, and runs the
# package image as the controller's pod. So this:
#   1. installs Crossplane (upstream's chart, our published image, both pinned
#      by CROSSPLANE_IMAGE in tools.env) into the test namespace;
#   2. starts a registry there and pushes the image under test to it;
#   3. installs the packages it depends on (spec.dependsOn of its
#      /package.yaml, scripts/xpkg-deps.sh), each our published build pinned
#      in tools.env: pushed to the same registry, found there through one
#      ImageConfig (xpkg-smoke-mirror, ghcr.io/stakater/ubi/ -> the registry:
#      the customer's air-gap path, ADR-005 rule 4), and installed by the test
#      under its own name, so the package's dependsOn is already satisfied.
#      The package under test is then named under ghcr.io/stakater/ubi/ as
#      well, and pulled through the same ImageConfig: Crossplane lets a member
#      of a provider family use the family's kinds (its ProviderConfig) only
#      when both packages are in one registry and org (SA-10741);
#   4. asks Crossplane to install that package, with a DeploymentRuntimeConfig
#      that runs it as restricted pod security and OpenShift require: an
#      arbitrary UID in group 0, a read-only root filesystem, no capabilities.
#      A dependency gets a runtime config of its own, as restricted.
# Passes when Crossplane reports the package Installed and Healthy, its pod
# runs the image under test and has not restarted, and, with a provider
# dependency, its service account may use that dependency's kinds.
#
# The pod's image is set to TEST_IMAGE, which is already on the node, because
# the node cannot pull from a registry inside the cluster. It is the same
# image Crossplane read the package from. A dependency's pod runs its pinned
# image: on kind (SMOKE_KIND_CLUSTER, set by scripts/smoke-kind.sh) loaded
# onto the node by tag; elsewhere pulled by the node by digest. Without a
# runtime config the ImageConfig would point the pod at the registry in the
# cluster too, which the node cannot pull from (story X.2's spike).
#
# XPKG_SMOKE_RENDER=1 prints the manifests it would apply and stops, without a
# cluster, for tests/run.sh: the package.yaml is XPKG_SMOKE_PACKAGE_YAML and
# the registry's address XPKG_SMOKE_REGISTRY_IP.
#
# XPKG_SMOKE_DUMP=1 prints what Crossplane knows of the package and stops:
# scripts/smoke-test.sh's failure dump runs it for a Crossplane package
# (SA-10769). A provider's reconcile errors reach its log only with --debug,
# and a member that could not read its family's ProviderConfig failed with no
# condition, event or log line (SA-10741). So it shows each package revision
# (package, state, family, conditions), every object of the kinds the
# packages installed (ProviderConfigs and managed resources) with its
# conditions and its events, Crossplane's ClusterRoles for the packages, and
# the package pod's last 80 log lines. The package runs without --debug: the
# test runs it as a customer does, and its resources' conditions carry the
# reconcile errors (upjet's ReconcileError).
# Stories X.1 and X.2, docs/planning/x1-crossplane-packages.md,
# docs/planning/x2-xpkg-dependencies.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
NAME=${TEST_NAME:?TEST_NAME must be set}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$(dirname "$0")/../images/$NAME"
TYPE=${TEST_PACKAGE_TYPE:?TEST_PACKAGE_TYPE must be set}
VERSION=${TEST_PACKAGE_VERSION:?TEST_PACKAGE_VERSION must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
# Paths the pod needs to write to (image.yaml's smoke.writable), as a JSON
# list. Each becomes an emptyDir: the root filesystem is read-only.
writable=${TEST_WRITABLE:-[]}

case "$TYPE" in
  provider) KIND=Provider ;;
  function) KIND=Function ;;
  *)
    echo "xpkg-smoke: package.type must be provider or function, got '$TYPE'" >&2
    exit 1
    ;;
esac
RENDER=${XPKG_SMOKE_RENDER:-}
DUMP=${XPKG_SMOKE_DUMP:-}
tools="helm kubectl jq"
[ -z "$RENDER" ] || tools=jq
[ -z "$DUMP" ] || tools="kubectl jq"
for tool in $tools; do
  command -v "$tool" >/dev/null || {
    echo "xpkg-smoke: $tool is required" >&2
    exit 1
  }
done

# dump_json <what> <kubectl args...>: the JSON kubectl prints, or a line that
# says it could not be read, and nothing (status 1).
dump_json() {
  local what=$1 out
  shift
  out=$(kubectl "$@" 2>&1) && jq -e . <<<"$out" >/dev/null 2>&1 && {
    printf '%s' "$out"
    return 0
  }
  echo "  could not read $what: $(head -c 300 <<<"$out")"
  return 1
}
if [ -n "$DUMP" ]; then
  echo "--- Crossplane: package revisions"
  if revs=$(dump_json "the package revisions" get providerrevisions.pkg.crossplane.io,functionrevisions.pkg.crossplane.io -o json); then
    jq -r '.items[] | "\(.kind) \(.metadata.name): \(.spec.package), \(.spec.desiredState // "no desired state"), family \(.metadata.labels["pkg.crossplane.io/provider-family"] // "none")",
      (.status.conditions[]? | "  \(.type)=\(.status) \(.reason // ""): \(.message // "")")' <<<"$revs"
  else printf '%s\n' "$revs"; fi
  echo "--- Crossplane: resources of its kinds (ProviderConfigs, managed resources), with conditions and events"
  crds=$(kubectl get crd -o json 2>/dev/null | jq -r '[.items[]
    | select(any(.metadata.ownerReferences[]?; .kind | test("^(Provider|Function|Configuration)Revision$")))
    | .metadata.name] | join(",")' 2>/dev/null || true)
  if [ -z "$crds" ]; then
    echo "  none: no CRD of a package revision"
  elif objs=$(dump_json "the resources" get "$crds" -A -o json); then
    events=$(dump_json "the events" get events -A -o json) || {
      printf '%s\n' "$events"
      events='{"items":[]}'
    }
    jq -r --argjson events "$events" '
      if (.items | length) == 0 then "  none" else empty end,
      (.items[] | .metadata.uid as $uid
        | "\(.kind) \(if .metadata.namespace then .metadata.namespace + "/" else "" end)\(.metadata.name)",
          (.status.conditions[]? | "  \(.type)=\(.status) \(.reason // ""): \(.message // "")"),
          ([$events.items[] | select(.involvedObject.uid == $uid)] | sort_by(.lastTimestamp // .eventTime // "") | .[-10:][]
            | "  event \(.type) \(.reason): \(.message)"))' <<<"$objs"
  else printf '%s\n' "$objs"; fi
  echo "--- Crossplane: ClusterRoles it made for the packages"
  if roles=$(dump_json "the ClusterRoles" get clusterroles -o json); then
    jq -r '[.items[] | select(.metadata.name | test("^crossplane:(provider|function):"))
      | "  \(.metadata.name) (\(.rules // [] | length) rules)"] | if length == 0 then "  none" else .[] end' <<<"$roles"
  else printf '%s\n' "$roles"; fi
  echo "--- Crossplane: the package's log (last 80 lines)"
  kubectl -n "$NS" logs -l "pkg.crossplane.io/$TYPE=$NAME" --all-containers --tail=80 2>&1 || true
  exit 0
fi

work=$(mktemp -d)
pf_pid=""
push_cid=""
cleanup() {
  [ -z "$pf_pid" ] || kill "$pf_pid" >/dev/null 2>&1 || true
  [ -z "$push_cid" ] || "$ENGINE" rm -f "$push_cid" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# The packages it depends on, from its own /package.yaml, before anything is
# installed: one that is not ours, or has no pin, fails here (xpkg-deps.sh).
if [ -n "$RENDER" ]; then
  pkgyaml=${XPKG_SMOKE_PACKAGE_YAML:?XPKG_SMOKE_RENDER needs XPKG_SMOKE_PACKAGE_YAML}
else
  pkgyaml="$work/package.yaml"
  cid=$("$ENGINE" create "$IMAGE")
  "$ENGINE" cp "$cid:/package.yaml" "$pkgyaml" >/dev/null || {
    "$ENGINE" rm -f "$cid" >/dev/null 2>&1 || true
    echo "xpkg-smoke: could not read /package.yaml from $IMAGE" >&2
    exit 1
  }
  "$ENGINE" rm -f "$cid" >/dev/null
fi
deps=$("$(dirname "$0")/xpkg-deps.sh" "$pkgyaml")
if [ -n "$deps" ] && [ -z "$RENDER" ] && [ -n "${SMOKE_KIND_CLUSTER:-}" ]; then
  command -v kind >/dev/null || {
    echo "xpkg-smoke: kind is required to load the package's dependencies onto the node" >&2
    exit 1
  }
fi

# CROSSPLANE_IMAGE is <repository>:<version>-<release>@sha256:<digest>.
repository=${CROSSPLANE_IMAGE%%:*}
tag=${CROSSPLANE_IMAGE#*:}
chart=${tag%%-*}
chart=${chart#v}

# Restricted pod security, and with a UID given, that arbitrary UID in group 0.
# Without one (on OpenShift, which assigns it), null removes the chart's fixed
# UID and GID 65532: restricted-v2 admits only a UID in the project's range.
security=$(jq -cn --arg uid "$uid" '
  { runAsNonRoot: true, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
    capabilities: { drop: ["ALL"] }, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then { runAsUser: null, runAsGroup: null } else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
pod_security=$(jq -cn --arg uid "$uid" '
  { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
init=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)

# runtime_config <name> <pod image> <writable JSON list> <labels JSON>: a
# DeploymentRuntimeConfig that runs a package's pod restricted, with no route
# to the internet (the policy is applied by scripts/smoke-test.sh), on
# <pod image>, with an empty volume at each writable path.
runtime_config() {
  jq -n --arg name "$1" --arg image "$2" --argjson writable "$3" --argjson labels "$4" \
    --argjson pod "$pod_security" --argjson init "$init" '
    { apiVersion: "pkg.crossplane.io/v1beta1", kind: "DeploymentRuntimeConfig",
      metadata: ({ name: $name } + (if $labels == {} then {} else { labels: $labels } end)),
      spec: { deploymentTemplate: { spec: { selector: {}, template: {
        metadata: { labels: { "stakater.com/no-internet": "true" } },
        spec: {
        securityContext: $pod,
        initContainers: $init,
        containers: [ {
          name: "package-runtime", image: $image, imagePullPolicy: "IfNotPresent",
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          volumeMounts: ($writable | to_entries | map({ name: "writable-\(.key)", mountPath: .value }))
        } ],
        volumes: ($writable | to_entries | map({ name: "writable-\(.key)", emptyDir: {} }))
      } } } } } }'
}
# package_object <Provider|Function> <name> <package> <runtime config> <labels JSON>
package_object() {
  jq -n --arg kind "$1" --arg name "$2" --arg package "$3" --arg rc "$4" --argjson labels "$5" '
    { apiVersion: "pkg.crossplane.io/v1", kind: $kind,
      metadata: ({ name: $name } + (if $labels == {} then {} else { labels: $labels } end)),
      spec: { package: $package, runtimeConfigRef: { name: $rc } } }'
}
as_list() { jq -s '{ apiVersion: "v1", kind: "List", items: . }'; }
DEP_LABEL='{"stakater.com/xpkg-smoke":"dependency"}'
# dependency_manifests <registry address>: the ImageConfig, then each
# dependency's runtime config and package, or nothing without dependencies.
# The package is named as the package's dependsOn names it, by its tag, so
# Crossplane's lock records that source and installs no second copy; its pod
# runs the pinned image (see the header).
dependency_manifests() {
  [ -n "$deps" ] || return 0
  {
    jq -n --arg to "$1:5000/stakater/ubi/" '
      { apiVersion: "pkg.crossplane.io/v1beta1", kind: "ImageConfig",
        metadata: { name: "xpkg-smoke-mirror", labels: { "stakater.com/xpkg-smoke": "dependency" } },
        spec: { matchImages: [ { type: "Prefix", prefix: "ghcr.io/stakater/ubi/" } ], rewriteImage: { prefix: $to } } }'
    while read -r dname dpin dkind; do
      [ -n "$dname" ] || continue
      dbase=${dname##*/}
      dref=${dpin%@*}
      dimage=$dpin
      [ -z "${SMOKE_KIND_CLUSTER:-}" ] || dimage=$dref
      runtime_config "xpkg-smoke-dep-$dbase" "$dimage" '[]' "$DEP_LABEL"
      case "$dkind" in provider) dk=Provider ;; *) dk=Function ;; esac
      package_object "$dk" "$dbase" "$dref" "xpkg-smoke-dep-$dbase" "$DEP_LABEL"
    done <<<"$deps"
  } | as_list
}
# package_path: where the package under test is in the test's registry. With
# a dependency, at the path the ImageConfig rewrites ghcr.io/stakater/ubi/
# to, and package_ref names it under ghcr.io/stakater/ubi/: Crossplane's RBAC
# manager lets a member of a provider family use the family's kinds (the
# ProviderConfig) only when both packages are named in the same registry and
# org (roles.OrgDiffer, Crossplane v2.5.0). Named by the registry's IP, the
# member was refused them, failed before it set any condition, and never
# reconciled a resource (SA-10741). Without a dependency there is no
# ImageConfig, and the package is named by the registry's IP.
package_path() { if [ -n "$deps" ]; then echo "stakater/ubi/$NAME:$VERSION"; else echo "stakater/$NAME:$VERSION"; fi; }
# package_ref <registry address>: the name Crossplane installs it by.
package_ref() { if [ -n "$deps" ]; then echo "ghcr.io/$(package_path)"; else echo "$1:5000/$(package_path)"; fi; }
# package_manifests <package reference>: the package under test.
package_manifests() {
  {
    runtime_config "xpkg-smoke-$NAME" "$IMAGE" "$writable" '{}'
    package_object "$KIND" "$NAME" "$1" "xpkg-smoke-$NAME" '{}'
  } | as_list
}

if [ -n "$RENDER" ]; then
  ip=${XPKG_SMOKE_REGISTRY_IP:?XPKG_SMOKE_RENDER needs XPKG_SMOKE_REGISTRY_IP}
  dependency_manifests "$ip"
  package_manifests "$(package_ref "$ip")"
  exit 0
fi

# 1. Crossplane. It owns Crossplane's cluster-scoped objects, and
# scripts/xpkg-smoke-cleanup.sh removes them: the OpenShift cluster outlives
# the test.
crossplane_claim "$NS" || exit 1
helm upgrade --install xpkg-smoke-crossplane crossplane \
  --repo https://charts.crossplane.io/stable --version "$chart" --namespace "$NS" \
  --set "image.repository=$repository" --set "image.tag=$tag" --set image.pullPolicy=IfNotPresent \
  --set-json "securityContextCrossplane=$security" \
  --set-json "securityContextRBACManager=$security" \
  --wait --timeout "$((TIMEOUT * 3))s" >/dev/null
echo "ok   - Crossplane $chart is up ($CROSSPLANE_IMAGE)"

# 2. A registry in the namespace, and the image under test pushed to it.
jq -n --arg image "$REGISTRY_IMAGE" --argjson pod "$pod_security" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "xpkg-smoke-registry", labels: { "stakater.com/xpkg-smoke": "registry" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: $pod,
        containers: [ {
          name: "registry", image: $image, ports: [ { containerPort: 5000 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/v2/", port: 5000 }, periodSeconds: 2 },
          volumeMounts: [ { name: "data", mountPath: "/var/lib/registry" } ]
        } ],
        volumes: [ { name: "data", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "xpkg-smoke-registry" },
      spec: { selector: { "stakater.com/xpkg-smoke": "registry" }, ports: [ { port: 5000 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/xpkg-smoke-registry --timeout="${TIMEOUT}s" >/dev/null

"$ENGINE" save "$IMAGE" -o "$work/image.tar"
chmod 0644 "$work/image.tar" # docker cp keeps the mode; crane may not run as root
# All interfaces, so the crane container can reach the forwarded port through
# the host. The port is chosen by kubectl and read from its output.
: >"$work/pf.log" # exists before the background job's redirect: sed below must not race it
kubectl -n "$NS" port-forward --address 0.0.0.0 pod/xpkg-smoke-registry :5000 >"$work/pf.log" 2>&1 &
pf_pid=$!
port=""
for _ in $(seq 1 30); do
  port=$(sed -n 's/^Forwarding from 0\.0\.0\.0:\([0-9]*\) -> 5000.*/\1/p' "$work/pf.log" | head -n 1)
  [ -n "$port" ] && break
  sleep 1
done
[ -n "$port" ] || {
  echo "xpkg-smoke: could not forward a port to the registry" >&2
  cat "$work/pf.log" >&2
  exit 1
}
# push <tar> <path:tag>: into the registry in the cluster, with crane. The
# image goes into crane's container by copy, not a bind mount: on the
# OpenShift runner the container engine cannot see the runner's files, and a
# path it cannot see is mounted as an empty directory (SA-10174).
push() {
  if ! {
    push_cid=$("$ENGINE" create --add-host=host.docker.internal:host-gateway \
      "$CRANE_IMAGE" push --insecure /image.tar "host.docker.internal:$port/$2" 2>"$work/push.log") &&
      "$ENGINE" cp "$1" "$push_cid:/image.tar" 2>>"$work/push.log" &&
      "$ENGINE" start -a "$push_cid" >/dev/null 2>>"$work/push.log"
  }; then
    echo "xpkg-smoke: could not push $2 to the registry in the cluster" >&2
    cat "$work/push.log" >&2
    exit 1
  fi
  "$ENGINE" rm -f "$push_cid" >/dev/null 2>&1 || true
  push_cid=""
}
push "$work/image.tar" "$(package_path)"
# Each dependency: our published build, by its pin (CI is logged in to GHCR),
# into the registry under the name the ImageConfig rewrites to, and on kind
# onto the node as well, by tag, as smoke-kind.sh loads the image under test.
while read -r dname dpin _; do
  [ -n "$dname" ] || continue
  dref=${dpin%@*}
  "$ENGINE" pull "$dpin" >/dev/null
  "$ENGINE" tag "$dpin" "$dref"
  "$ENGINE" save "$dref" -o "$work/dependency.tar"
  chmod 0644 "$work/dependency.tar"
  push "$work/dependency.tar" "stakater/ubi/${dref#ghcr.io/stakater/ubi/}"
  rm -f "$work/dependency.tar"
  if [ -n "${SMOKE_KIND_CLUSTER:-}" ]; then
    kind load docker-image "$dref" --name "$SMOKE_KIND_CLUSTER" >&2
  fi
  echo "ok   - its dependency $dpin is in the cluster's registry"
done <<<"$deps"
kill "$pf_pid" >/dev/null 2>&1 || true
wait "$pf_pid" 2>/dev/null || true
pf_pid=""
# Crossplane speaks plain HTTP only to a registry named by a private address,
# so the package is named by the Service's cluster IP, not its DNS name (or,
# with a dependency, rewritten to it by the ImageConfig).
ip=$(kubectl -n "$NS" get service xpkg-smoke-registry -o jsonpath='{.spec.clusterIP}')
package=$(package_ref "$ip")
echo "ok   - the image under test is in the cluster's registry as $ip:5000/$(package_path), installed as $package"

# 3. Its dependencies, installed and healthy first.
if [ -n "$deps" ]; then
  dependency_manifests "$ip" | kubectl apply -f - >/dev/null
  while read -r dname dpin dkind; do
    [ -n "$dname" ] || continue
    dres="$dkind.pkg.crossplane.io/${dname##*/}"
    for condition in Installed Healthy; do
      kubectl wait "$dres" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
        echo "xpkg-smoke: Crossplane did not report the dependency $dname ($dpin) $condition within $((TIMEOUT * 2))s" >&2
        kubectl get "$dres" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
        kubectl -n "$NS" get pods >&2 || true
        exit 1
      }
    done
    echo "ok   - its dependency ${dname##*/} is installed and healthy ($dpin)"
  done <<<"$deps"
fi

# 4. The package, installed by Crossplane.
package_manifests "$package" | kubectl apply -f - >/dev/null

resource="$TYPE.pkg.crossplane.io/$NAME"
for condition in Installed Healthy; do
  kubectl wait "$resource" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "xpkg-smoke: Crossplane did not report the package $condition within $((TIMEOUT * 2))s" >&2
    kubectl get "$resource" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" get pods >&2 || true
    kubectl -n "$NS" logs -l "pkg.crossplane.io/$TYPE=$NAME" --tail=20 >&2 || true
    exit 1
  }
done
crds=$(kubectl get crd -o json | jq --arg name "$NAME" --arg kind "${KIND}Revision" \
  '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == $kind and (.name | startswith($name + "-"))))] | length')
echo "ok   - Crossplane installed the package: Installed and Healthy, $crds CRD(s) of its own"

pod=$(kubectl -n "$NS" get pods -l "pkg.crossplane.io/$TYPE=$NAME" -o json)
running=$(printf '%s' "$pod" | jq -r '.items[0].spec.containers[0].image // ""')
[ "$running" = "$IMAGE" ] || {
  echo "xpkg-smoke: the package's pod runs '$running', not the image under test ($IMAGE)" >&2
  exit 1
}
readonly_root=$(printf '%s' "$pod" | jq -r '.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem // false')
[ "$readonly_root" = true ] || {
  echo "xpkg-smoke: the package's pod does not have a read-only root filesystem" >&2
  exit 1
}
restarts=$(printf '%s' "$pod" | jq -r '[.items[0].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || {
  echo "xpkg-smoke: the package's pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - its pod runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"

# A member of a provider family must be allowed the kinds of the provider it
# depends on (its ProviderConfig): Crossplane's RBAC manager grants them, or
# the member fails, silently, before it sets any condition on a resource
# (SA-10741). Asked as the package's service account, for one kind of each
# provider dependency, given the RBAC manager a moment to catch up.
if [ "$TYPE" = provider ] && [ -n "$deps" ]; then
  sa=$(printf '%s' "$pod" | jq -r '.items[0].spec.serviceAccountName // ""')
  [ -n "$sa" ] || {
    echo "xpkg-smoke: the package's pod names no service account" >&2
    exit 1
  }
  while read -r dname dpin dkind; do
    [ -n "$dname" ] && [ "$dkind" = provider ] || continue
    dcrd=$(kubectl get crd -o json | jq -r --arg name "${dname##*/}" '[.items[]
      | select(any(.metadata.ownerReferences[]?; .kind == "ProviderRevision" and (.name | startswith($name + "-"))))
      | .metadata.name] | sort | .[0] // ""')
    [ -n "$dcrd" ] || {
      echo "xpkg-smoke: the dependency ${dname##*/} installed no CRD of its own to check" >&2
      exit 1
    }
    allowed=""
    deadline=$(($(date +%s) + TIMEOUT))
    while :; do
      ans=$(kubectl auth can-i get "$dcrd" -n "$NS" --as="system:serviceaccount:$NS:$sa" 2>"$work/can-i.log" || true)
      [ "$ans" != yes ] || break
      case "$ans" in
        no*) ;;
        *)
          echo "xpkg-smoke: could not ask whether $sa may get $dcrd (kubectl auth can-i --as)" >&2
          cat "$work/can-i.log" >&2
          exit 1
          ;;
      esac
      [ "$(date +%s)" -lt "$deadline" ] || {
        allowed=no
        break
      }
      sleep 3
    done
    [ -z "$allowed" ] || {
      echo "xpkg-smoke: the package's service account $sa may not get $dcrd of its dependency ${dname##*/} ($dpin) after ${TIMEOUT}s: Crossplane did not grant it the family's kinds (both packages must be named in one registry and org)" >&2
      kubectl get providerrevisions -o json | jq -r '.items[] | "  \(.metadata.name): \(.spec.package), family \(.metadata.labels["pkg.crossplane.io/provider-family"] // "none")"' >&2 || true
      exit 1
    }
    echo "ok   - its service account may use its dependency's kinds ($dcrd of ${dname##*/})"
  done <<<"$deps"
fi
