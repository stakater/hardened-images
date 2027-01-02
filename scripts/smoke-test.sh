#!/usr/bin/env bash
# Run an image as a pod and check that it actually works:
#   scripts/smoke-test.sh <image-ref> images/<name>          # against the current kubeconfig
#   scripts/smoke-test.sh --render <image-ref> images/<name> # print the pod and exit
#
# images/<name>/smoke/*.yaml, if present, are applied to the test namespace
# first (RBAC, a stub dependency). __NAMESPACE__ in them is replaced with the
# namespace's name, and __RUN_AS_USER__ with SMOKE_RUN_AS_USER (the line is
# dropped where the cluster assigns the UID). They are deleted afterwards,
# cluster-scoped objects too.
#
# The pod runs the way OpenShift's restricted-v2 security context runs it:
# non-root, an arbitrary high UID in group 0, no privilege escalation, every
# capability dropped, the default seccomp profile, and a read-only root
# filesystem. The namespace enforces Kubernetes' "restricted" pod security, so
# the cluster rejects the pod if it asks for more.
#
# The pod also has no route to the internet: a network policy lets it reach
# the cluster and the Kubernetes API server only, and a probe proves the
# cluster enforces it.
#
# Passes only if the pod is admitted, becomes Ready, answers
# http://<pod>:<smoke.port><smoke.path> with success, and has not restarted.
# A Crossplane package (kind: xpkg) is installed into a real Crossplane by
# scripts/xpkg-smoke.sh.
# An image that cannot run as one bare pod ships images/<name>/smoke/deploy.sh
# and deploys itself into TEST_NAMESPACE with TEST_IMAGE (optionally
# smoke/cleanup.sh removes what it created outside the namespace).
# If the image ships images/<name>/functional/test.sh, that runs next and must
# exit 0: it tests what the image does, with TEST_NAMESPACE, TEST_POD,
# TEST_IMAGE and TEST_TIMEOUT set.
#
# The cluster is whatever kubectl points at: a local kind cluster for pull
# requests (scripts/smoke-kind.sh), or OpenShift for a staged image
# (scripts/smoke-openshift.sh). On kind this approximates OpenShift; it is not
# OpenShift.
#
# An image that cannot run under those restrictions declares the profile it
# needs (test.securityProfile in image.yaml; ADR-010 rev 5): root and named
# capabilities. Its namespace then admits more, so after the deploy every pod
# is read back: the image under test may have what the profile names, any other
# container nothing, and nothing else is loosened. On OpenShift the run makes
# an SCC of its own for that, for this namespace only, and deletes it. The
# deploy script gets the profile as TEST_SECURITY_PROFILE.
#
# Every pod is given POD_NAMESPACE, so smoke.args may say $(POD_NAMESPACE).
#
# image.yaml's smoke block: port and path (required); env, args, files and
# writable (optional). writable lists paths that get an empty volume each. files maps an absolute path to its content, for an image that
# needs a config file to start.
#
# SMOKE_RUN_AS_USER  UID to run as (default 1000680000). Set it empty on
#                    OpenShift, where the cluster assigns the UID.
# SMOKE_TIMEOUT      seconds to wait for Ready (default 120)
# SMOKE_NAMESPACE    run in this existing namespace instead of a new one. It is
#                    not created, labelled or deleted; it is emptied before and
#                    after the test. Extras must then be namespaced.
# SMOKE_PROJECT_REQUEST  1: make the fresh namespace with an OpenShift
#                    ProjectRequest, so the runner is admin of that project
#                    only, and delete it as a project (smoke-openshift.sh)
# SMOKE_REQUIRE_SCC  fail unless OpenShift admitted every pod in the namespace
#                    under this SCC
# SMOKE_LEFTOVERS    the cluster is listed before the run and after its
#                    cleanup; a cluster-scoped object that is new, or that was
#                    there before and was changed or deleted (ADR-007 rev 6,
#                    rule 1), and is not in scripts/leftovers-allowed.txt,
#                    fails the run (fail, the default: the cluster outlives
#                    the run) or is only reported (report: smoke-kind.sh,
#                    whose cluster is deleted next). With fail, what earlier
#                    runs left is swept first (scripts/smoke-sweep.sh).
#
# smoke/crd-groups.txt, for an image whose test installs CRDs: their API
# groups, one per line ("<group> unserved" for one the deploy installs only
# where the cluster serves none of it, checking that itself). A CRD of one of
# them, or of a subgroup, already on the cluster and not from an earlier run
# of ours fails the run before anything is deployed (ADR-007 rev 6, rule 2).
# So does one an earlier run of ours left that is still being deleted after
# the sweep: a finalizer holds it, and a person must clear it.
# Every run fails if a CRD appeared of a group the file does not list.
# SMOKE_SCOPE       what the test may collide with (scripts/test-scope.sh,
#                    ADR-007 rev 8 rules 5 and 6): serial (the default) keeps
#                    the whole-cluster check above; namespaced runs the deploy,
#                    the pod, the functional test and the cleanup as the
#                    ServiceAccount smoke-tester of the project, bound to admin
#                    there only (impersonated: kubectl --as), so the API server
#                    refuses any write outside the project, and checks only
#                    what carries the run label; scoped keeps the whole-cluster
#                    check but only of what is attributable to the run (its
#                    run label, a name with its project's, a Helm release, a
#                    subject or service in its project, a CRD or custom resource
#                    of its groups). Not with SMOKE_NAMESPACE: serial there.
# SMOKE_LEFTOVER_TIMEOUT  seconds to wait for deletions to finish (default 180)
# SMOKE_DEPLOY, SMOKE_CLEANUP  a deploy and cleanup script to use instead of
#                    smoke/deploy.sh and smoke/cleanup.sh (scripts/chart-test.sh)
# SMOKE_TEST_POD     with a deploy script: the pod the functional test talks to
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

# The init container that holds a pod back until the no-internet policy has
# taken hold of it (see where the policy is applied, below). A deploy script
# gets it as TEST_NO_INTERNET_INIT and adds it to the pods it makes.
no_internet_init() { # <UID or empty>
  jq -cn --arg image "$UBI_MINIMAL_IMAGE" --arg outside "${SMOKE_OUTSIDE_ADDRESS:-1.1.1.1}" '{
    name: "wait-for-no-internet", image: $image,
    command: [ "sh", "-c", ("i=0; while curl -s -m 3 -o /dev/null http://" + $outside
      + "; do i=$((i+1)); if [ $i -ge 30 ]; then echo \"still reaches the internet: this cluster does not enforce the no-internet network policy\"; exit 1; fi; sleep 2; done; echo \"no route to the internet\"") ],
    securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
  }'
}

# no_internet_policy <API server address>...: a NetworkPolicy for the pods
# marked stakater.com/no-internet. They may reach every namespace of the
# cluster (its DNS, and whatever the test deploys next to them) and the
# Kubernetes API server, and nothing else. An image that needs the internet to
# start or to serve cannot be shipped to an air-gapped cluster, and this is
# where that shows (ADR-010 layer 4).
no_internet_policy() {
  local ips
  ips=$(printf '%s\n' "$@" | jq -R . | jq -cs 'map(select(. != ""))')
  jq -n --argjson ips "$ips" '{
    apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy",
    metadata: { name: "no-internet" },
    spec: {
      podSelector: { matchLabels: { "stakater.com/no-internet": "true" } },
      policyTypes: ["Egress"],
      egress: ([ { to: [ { namespaceSelector: {} } ] } ]
        + ($ips | map({ to: [ { ipBlock: { cidr: (. + "/32") } } ] })))
    }
  }' | "$ENGINE" run --rm -i "$YQ_IMAGE" -P -o=yaml '.'
}
# over_profile <profile as JSON> <image>: of the pods on stdin (a List), what
# goes beyond the profile, one per line.
over_profile() {
  jq -r --argjson profile "$1" --arg image "$2" '
    if [ .items[].spec | .containers[], (.initContainers // [])[] | select(.image == $image) ] | length == 0 then "no container runs \($image)" else empty end,
    (.items[] | .metadata.name as $pod | .spec as $spec
      | (if $spec.hostNetwork or $spec.hostPID or $spec.hostIPC then "\($pod): uses the network, processes or IPC of the node" else empty end),
        (($spec.volumes // [])[] | select(.hostPath) | "\($pod): mounts a hostPath"),
        (($spec.containers + ($spec.initContainers // []))[]
          | "\($pod)/\(.name)" as $name | (.image == $image) as $tested | (.securityContext // {}) as $sc
          | (($sc.capabilities.add // []) - (if $tested then $profile.capabilities else [] end)) as $extra
          | (if $sc.privileged then "\($name): is privileged" else empty end),
            (if $sc.allowPrivilegeEscalation != false then "\($name): allows privilege escalation" else empty end),
            (if $sc.readOnlyRootFilesystem != true then "\($name): has a writable root filesystem" else empty end),
            (if (($sc.capabilities.drop // []) | index("ALL")) == null then "\($name): does not drop ALL capabilities" else empty end),
            (if ($extra | length) > 0 then "\($name): adds \($extra | join(", "))" else empty end),
            (if ($tested | not) and (($sc.runAsUser // $spec.securityContext.runAsUser) == 0) then "\($name): runs as root" else empty end)))'
}
if [ "${1:-}" = "--check-profile" ]; then
  over=$(over_profile "$2" "$3")
  [ -z "$over" ] || {
    printf '%s\n' "$over" >&2
    exit 1
  }
  exit 0
fi
if [ "${1:-}" = "--render-policy" ]; then
  shift
  no_internet_policy "$@"
  exit 0
fi

RENDER=""
if [ "${1:-}" = "--render" ]; then
  RENDER=1
  shift
fi
REF=${1:?usage: smoke-test.sh [--render] <image-ref> images/<name>}
DIR=${2:?usage: smoke-test.sh [--render] <image-ref> images/<name>}
DIR=${DIR%/}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
NAME=$(basename "$DIR")
RUN_AS_USER=${SMOKE_RUN_AS_USER-1000680000}
TIMEOUT=${SMOKE_TIMEOUT:-120}

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || {
  echo "smoke-test: could not read $DIR/image.yaml" >&2
  exit 1
}
# An image that cannot be tested as one bare pod (it needs an init step, or its
# own chart) ships smoke/deploy.sh and deploys itself. Otherwise the generic
# pod below is used, and needs a port and a path to ask.
# SMOKE_DEPLOY and SMOKE_CLEANUP replace them: scripts/chart-test.sh deploys
# the image with one of the Helm charts it declares (story T.3), and the rest
# of this test runs unchanged. SMOKE_TEST_POD then names the pod the image's
# functional test talks to.
DEPLOY="${SMOKE_DEPLOY:-$DIR/smoke/deploy.sh}"
CLEANUP="${SMOKE_CLEANUP:-$DIR/smoke/cleanup.sh}"
custom=false
[ -e "$DEPLOY" ] && custom=true
# A Crossplane package (kind xpkg, story X.1) is not run as a bare pod either:
# Crossplane installs it. scripts/xpkg-smoke.sh does that for every package.
KIND=$(printf '%s' "$JSON" | jq -r '.kind // ""')
if [ "$custom" = false ] && [ "$KIND" = xpkg ]; then
  # SMOKE_XPKG_SCRIPT is for tests/run.sh only, which has no Crossplane.
  DEPLOY="${SMOKE_XPKG_SCRIPT:-$(dirname "$0")/xpkg-smoke.sh}"
  CLEANUP="$(dirname "$0")/xpkg-smoke-cleanup.sh"
  custom=true
fi
# check-image rule 31 holds the profile to what the owner allowed, and makes
# such an image deploy itself.
PROFILE=$(printf '%s' "$JSON" | jq -c '.test.securityProfile // empty')
POD_SECURITY=restricted PROFILE_SAYS=""
if [ -n "$PROFILE" ]; then
  [ "$custom" = true ] || {
    echo "smoke-test: $DIR/image.yaml declares test.securityProfile, which needs $DEPLOY" >&2
    exit 1
  }
  POD_SECURITY=privileged
  PROFILE_SAYS=$(printf '%s' "$PROFILE" | jq -r '["root"] + .capabilities | join(", ")')
fi
PORT=$(printf '%s' "$JSON" | jq -r '.smoke.port // ""')
PATH_=$(printf '%s' "$JSON" | jq -r '.smoke.path // ""')
if [ "$custom" = false ]; then
  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [[ "$PATH_" != /* ]]; then
    echo "smoke-test: $DIR/image.yaml needs smoke.port (a number) and smoke.path (starting with /), or $DIR/smoke/deploy.sh" >&2
    exit 1
  fi
fi
# Extra manifests (RBAC, a stub dependency) may need the API token.
automount=false
[ -d "$DIR/smoke" ] && automount=true

render() {
  printf '%s' "$JSON" | jq --arg ref "$REF" --arg name "$NAME" --arg uid "$RUN_AS_USER" --argjson init "$(no_internet_init)" \
    --argjson port "$PORT" --arg path "$PATH_" --argjson automount "$automount" '
    # smoke.files: {"/abs/path": "content"}. Each becomes a key in one ConfigMap,
    # mounted read-only at its path.
    ((.smoke.files // {}) | to_entries | to_entries | map({ key: "file-\(.key)", path: .value.key, content: .value.value })) as $files
    # smoke.writable: ["/abs/path"]. Each gets an empty volume: the root
    # filesystem is read-only, and some images must write somewhere to work.
    | ((.smoke.writable // []) | to_entries | map({ name: "writable-\(.key)", path: .value })) as $writable
    | [ (if ($files | length) > 0 then
        { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "smoke-files" },
          data: ($files | map({ key: .key, value: .content }) | from_entries) }
      else empty end),
    {
      apiVersion: "v1",
      kind: "Pod",
      metadata: { name: "smoke", labels: { "app.kubernetes.io/name": $name, "stakater.com/smoke-test": "true", "stakater.com/no-internet": "true" } },
      spec: ({
        restartPolicy: "Never",
        # Asked to stop, it has this long before it is killed; the shutdown
        # check below expects it to need much less.
        terminationGracePeriodSeconds: 30,
        automountServiceAccountToken: $automount,
        securityContext: (
          { runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)
        ),
        initContainers: [ $init ],
        containers: [
          ({
            name: "app",
            image: $ref,
            imagePullPolicy: "IfNotPresent",
            args: (.smoke.args // []),
            env: (
              [ { name: "POD_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } } ]
              + ((.smoke.env // {}) | to_entries | map({ name: .key, value: (.value | tostring) }))
            ),
            ports: [ { containerPort: $port } ],
            securityContext: {
              allowPrivilegeEscalation: false,
              readOnlyRootFilesystem: true,
              capabilities: { drop: ["ALL"] }
            },
            readinessProbe: {
              httpGet: { path: $path, port: $port },
              periodSeconds: 2,
              failureThreshold: 60
            }
          } + (if (($files | length) + ($writable | length)) > 0 then
                { volumeMounts: (($files | map({ name: "smoke-files", mountPath: .path, subPath: .key, readOnly: true }))
                    + ($writable | map({ name: .name, mountPath: .path }))) }
              else {} end))
        ]
      } + (if (($files | length) + ($writable | length)) > 0 then
            { volumes: ((if ($files | length) > 0 then [ { name: "smoke-files", configMap: { name: "smoke-files" } } ] else [] end)
                + ($writable | map({ name: .name, emptyDir: {} }))) }
          else {} end))
    } ]' | "$ENGINE" run --rm -i "$YQ_IMAGE" -P -o=yaml '.[] | split_doc'
}

if [ -n "$RENDER" ]; then
  if [ "$custom" = true ]; then
    echo "# $NAME deploys itself with $DEPLOY; there is no generic pod to render."
    exit 0
  fi
  render
  exit 0
fi

command -v kubectl >/dev/null || {
  echo "smoke-test: kubectl is required" >&2
  exit 1
}
RUN_ID=smoke-$NAME-$(date +%s)
FIXED_NS=${SMOKE_NAMESPACE:-}
NS=${FIXED_NS:-$RUN_ID}
# Carried by the run's namespace from the start, and by every cluster-scoped
# object the run created, before cleanup: what a crashed run leaves is found
# again by scripts/smoke-sweep.sh. The owner label says whose test it was, on
# a cluster other repositories test on too (scripts/cluster-hygiene.sh, P.2i).
RUN_LABEL=stakater.com/smoke-run
OWNER_LABEL=stakater.com/test-owner=hardened-images
LEFTOVERS=${SMOKE_LEFTOVERS:-fail}
case "$LEFTOVERS" in
  fail) LEFTOVER_TIMEOUT=${SMOKE_LEFTOVER_TIMEOUT:-180} ;;
  report) LEFTOVER_TIMEOUT=${SMOKE_LEFTOVER_TIMEOUT:-60} ;;
  *)
    echo "smoke-test: SMOKE_LEFTOVERS must be fail or report, not '$LEFTOVERS'" >&2
    exit 1
    ;;
esac
ALLOWED=${SMOKE_LEFTOVERS_ALLOWED:-$(dirname "$0")/leftovers-allowed.txt}
SCOPE=${SMOKE_SCOPE:-serial}
case "$SCOPE" in
  serial | scoped | namespaced) ;;
  *)
    echo "smoke-test: SMOKE_SCOPE must be serial, scoped or namespaced, not '$SCOPE'" >&2
    exit 1
    ;;
esac
# A fixed namespace is not the run's own project: nothing to scope it by.
[ -z "$FIXED_NS" ] || SCOPE=serial
TESTER_BIN="" SCOPE_GROUPS='[]' # set once the project is made (namespaced), and once the groups are read (scoped)
STATE=$(mktemp -d)
checking="" cluster_kinds="" # set once the cluster was listed before the run
EXTRAS=$(mktemp -d)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# Where the image's pinned upstream source is, if the build left it there. A
# deploy script may use it, for example for upstream's own chart.
SOURCE=${SMOKE_SOURCE:-$ROOT/.ctx/$NAME/src}
test_env() { # runs a script of the image with what it may know
  PATH="${TESTER_BIN:+$TESTER_BIN:}$PATH" TEST_NAMESPACE="$NS" TEST_IMAGE="${MUTANT:-$REF}" TEST_TIMEOUT="${TEST_TIMEOUT:-90}" \
    TEST_RUN_AS_USER="$RUN_AS_USER" TEST_SOURCE="$SOURCE" TEST_RUN_ID="$RUN_ID" \
    TEST_NAME="$NAME" TEST_PACKAGE_TYPE="$(printf '%s' "$JSON" | jq -r '.package.type // ""')" \
    TEST_PACKAGE_VERSION="$(printf '%s' "$JSON" | jq -r '.upstream.version // ""')" \
    TEST_WRITABLE="$(printf '%s' "$JSON" | jq -c '.smoke.writable // []')" \
    TEST_SECURITY_PROFILE="$PROFILE" TEST_NO_INTERNET_INIT="$(no_internet_init)" "$@"
}
# as_tester <cmd...>: as the project's smoke-tester in a namespaced run, else
# as the runner.
as_tester() { PATH="${TESTER_BIN:+$TESTER_BIN:}$PATH" "$@"; }
# tester_setup: the ServiceAccount smoke-tester, admin of the project and of
# nothing else, and kubectl and helm that act as it (impersonation: the
# runner may impersonate, and the API server authorizes as the ServiceAccount).
# Fails unless it really cannot create a cluster-scoped object.
tester_setup() {
  local who="system:serviceaccount:$NS:smoke-tester" real ans k
  kubectl -n "$NS" create serviceaccount smoke-tester >/dev/null || fail "could not create the ServiceAccount smoke-tester"
  kubectl -n "$NS" create rolebinding smoke-tester-admin --clusterrole=admin --serviceaccount="$NS:smoke-tester" >/dev/null ||
    fail "could not bind smoke-tester to admin in $NS"
  TESTER_BIN="$STATE/tester-bin"
  mkdir -p "$TESTER_BIN"
  real=$(command -v kubectl)
  printf '#!/usr/bin/env bash
exec %q --as=%q --as-group=system:serviceaccounts --as-group=%q --as-group=system:authenticated "$@"
' \
    "$real" "$who" "system:serviceaccounts:$NS" >"$TESTER_BIN/kubectl"
  if real=$(command -v helm 2>/dev/null); then
    printf '#!/usr/bin/env bash
exec %q --kube-as-user=%q --kube-as-group=system:serviceaccounts --kube-as-group=%q --kube-as-group=system:authenticated "$@"
' \
      "$real" "$who" "system:serviceaccounts:$NS" >"$TESTER_BIN/helm"
  fi
  chmod +x "$TESTER_BIN"/*
  for k in clusterroles.rbac.authorization.k8s.io customresourcedefinitions.apiextensions.k8s.io namespaces; do
    ans=$(as_tester kubectl auth can-i create "$k" 2>/dev/null || true)
    [ "$ans" = no ] || fail "the tester smoke-tester may create $k (answer: ${ans:-none}): a namespaced run must not be able to write outside its project (ADR-007 rev 8 rule 6)"
  done
  echo "ok   - the deploy, the pod and the tests run as $who, admin of $NS only: it can create no cluster-scoped object"
}
# A fixed namespace outlives the test: remove what a run leaves in it, except
# the ConfigMaps the cluster manages there. RoleBindings this test did not
# create, such as the one that lets it run here, are left alone.
empty_namespace() { # <wait: true|false>
  local cm
  kubectl -n "$NS" delete all --all --ignore-not-found --wait="$1" --timeout=90s >/dev/null 2>&1 || true
  for cm in $(kubectl -n "$NS" get configmaps -o name 2>/dev/null); do
    case "$cm" in configmap/kube-root-ca.crt | configmap/openshift-service-ca.crt) continue ;; esac
    kubectl -n "$NS" delete "$cm" --ignore-not-found >/dev/null 2>&1 || true
  done
}
# Every cluster-scoped object of the kinds this identity can list, one per
# line: its kubectl name (kind.group/name), a tab, and the object as compact
# JSON with sorted keys, without what the cluster changes on its own (status,
# resourceVersion, managed fields, generation). Sorted, without what
# scripts/leftovers-allowed.txt lets stay and without the runner's own RBAC
# (runner_protected, read again each time: it may be applied while a run is in
# progress). The name says what is new or gone; the rest, what changed
# (ADR-007 rev 6, rule 1).
snapshot() {
  local patterns="$STATE/allowed" rc=0
  kubectl get "$cluster_kinds" -o json >"$STATE/raw" 2>"$STATE/raw.err" || {
    cat "$STATE/raw.err" >&2
    return 1
  }
  runner_protected >"$STATE/runner" || {
    echo "could not tell who this identity is, or read the ClusterRoleBindings, so the runner's own RBAC cannot be told from what a run leaves" >&2
    return 1
  }
  sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^$/d' "$ALLOWED" >"$patterns"
  # Two passes: the first sorts the keys, the second keeps that order.
  # A scoped run sees only what is attributable to it (ADR-007 rev 8 rule 6).
  jq -S -c --arg scope "$SCOPE" --arg ns "$NS" --arg run "$RUN_ID" --argjson groups "$SCOPE_GROUPS" '
    def grp: (.apiVersion // "v1") | if test("/") then sub("/[^/]*$"; "") else "" end;
    def ingroups: . as $x | any($groups[]; $x == . or ($x | endswith("." + .)));
    def attributable:
      (.metadata.labels["stakater.com/smoke-run"] // "") == $run
      or ((.metadata.name // "") | contains($ns))
      or (.metadata.annotations["meta.helm.sh/release-namespace"] // "") == $ns
      or any(.subjects[]?; (.namespace // "") == $ns)
      or any(.webhooks[]?; (.clientConfig.service.namespace // "") == $ns)
      or (.spec.service.namespace? // "") == $ns
      or ((.kind | ascii_downcase) == "customresourcedefinition" and (.metadata.name | sub("^[^.]*\\."; "") | ingroups))
      or (grp | ingroups);
    .items[] | select($scope != "scoped" or attributable) | [ ((.kind | ascii_downcase)
      + (if ((.apiVersion // "v1") | test("/")) then "." + (.apiVersion | sub("/[^/]*$"; "")) else "" end)
      + "/" + .metadata.name),
    del(.status, .metadata.resourceVersion, .metadata.managedFields, .metadata.generation) ]' "$STATE/raw" |
    jq -r '"\(.[0])\t\(.[1] | tojson)"' |
    awk -F'\t' -v runner="$STATE/runner" -v allowed="$patterns" '
      BEGIN {
        while ((getline l < runner) > 0) mine[l] = 1
        while ((getline p < allowed) > 0) pat[n++] = p
      }
      $1 in mine { next }
      { for (i = 0; i < n; i++) if ($1 ~ pat[i]) next; print }' | LC_ALL=C sort || rc=1
  rm -f "$STATE/raw"
  return "$rc"
}
# Rule 2 (ADR-007 rev 6): the API groups whose CRDs this image's test installs.
CRD_GROUPS="$DIR/smoke/crd-groups.txt"
crd_groups() { # [all]: one per line; with all, the "unserved" ones too
  [ -f "$CRD_GROUPS" ] || return 0
  sed 's/#.*//' "$CRD_GROUPS" | awk -v all="${1:-}" 'NF && (all != "" || $2 != "unserved") { print $1 }'
}
# crds_in <groups file>: of the listing lines on stdin, the CRDs of one of
# those groups or of a subgroup (cert-manager.io: acme.cert-manager.io too).
crds_in() {
  awk -F'\t' -v groups="$1" '
    BEGIN { while ((getline g < groups) > 0) want[g] = 1 }
    $1 ~ /^customresourcedefinition\.apiextensions\.k8s\.io\// {
      grp = $1
      sub(/^[^\/]*\/[^.]*\./, "", grp)
      for (g in want) if (grp == g || (length(grp) > length(g) && substr(grp, length(grp) - length(g)) == "." g)) { print; next }
    }'
}
# Before anything is deployed: a CRD of the declared groups that the cluster
# has, and that no earlier run of ours made (its run label), fails the run.
crd_guard() {
  local have
  crd_groups >"$STATE/groups"
  [ -s "$STATE/groups" ] || return 0
  # Each with what the listing says of who made it (issue #429): a person
  # decides from this, without access to the cluster.
  have=$(crds_in "$STATE/groups" <"$STATE/before" | cut -f2 |
    jq -r 'select(.metadata.labels["stakater.com/smoke-run"] == null)
      | def kv: to_entries | map("\(.key)=\(.value)") | join(", ");
      "\(.metadata.name) (created \(.metadata.creationTimestamp // "unknown"); labels: \(.metadata.labels // {} | kv | if . == "" then "none" else . end); annotations: \(.metadata.annotations // {} | keys | join(", ") | if . == "" then "none" else . end))"' |
    paste -sd' ' -)
  [ -z "$have" ] || fail "this cluster already has $have, which $NAME's test installs (smoke/crd-groups.txt), and no earlier run of ours made it: a test never installs a CRD the cluster already has, and deleting it would delete every object of its kind (ADR-007 rev 6, rule 2). $NAME cannot be tested on this cluster and stays waived here (test.openshiftWaiver)"
  # One of ours that the sweep could not remove: installing over a CRD that
  # is being deleted tests nothing, and the software under test writes it
  # again without our label (2026-12-10: provider-helm's, after which the
  # check above failed every Crossplane image).
  have=$(crds_in "$STATE/groups" <"$STATE/before" | cut -f2 |
    jq -r "$HELD_JQ"'select(.metadata.deletionTimestamp != null) | "\(.metadata.name) (\(held))"' | paste -sd' ' -)
  [ -z "$have" ] || fail "an earlier run of ours left a CRD that is still being deleted after the sweep: $have. $NAME's test installs CRDs of its group (smoke/crd-groups.txt), and a test never installs over a CRD that is going away: a finalizer holds it, and a person must clear it (scripts/cluster-hygiene.sh lists it; docs/testing.md, \"When a leftover is stuck deleting\")"
  echo "ok   - the cluster has no CRD of the groups this test installs ($(paste -sd' ' "$STATE/groups")), except from earlier runs of ours"
}
# Before the run: sweep what earlier runs left, then list the cluster. An
# identity that can create no cluster-scoped object cannot leave one, and
# nothing it starts can either (RBAC lets it grant only what it holds).
leftover_setup() {
  local k ans creatable=0 kinds
  for k in namespaces projectrequests.project.openshift.io customresourcedefinitions.apiextensions.k8s.io \
    clusterroles.rbac.authorization.k8s.io clusterrolebindings.rbac.authorization.k8s.io \
    validatingwebhookconfigurations.admissionregistration.k8s.io mutatingwebhookconfigurations.admissionregistration.k8s.io \
    apiservices.apiregistration.k8s.io; do
    ans=$(kubectl auth can-i create "$k" 2>/dev/null || true)
    case "$ans" in
      yes) creatable=1 ;;
      no) ;;
      *) fail "could not ask the cluster whether this identity may create $k" ;;
    esac
  done
  if [ "$creatable" = 0 ]; then
    echo "ok   - this identity can create no cluster-scoped object (kubectl auth can-i), so this run cannot leave one behind"
    return 0
  fi
  kinds=$(cluster_listable_kinds) || fail "could not find which cluster-scoped kinds this identity can list"
  [ -n "$kinds" ] || fail "this identity can create cluster-scoped objects but list none, so what the run leaves behind cannot be checked"
  if [ "$LEFTOVERS" = fail ]; then
    "$(dirname "$0")/smoke-sweep.sh" || fail "could not sweep what earlier runs left on this cluster"
  fi
  cluster_kinds=$(printf '%s\n' "$kinds" | paste -sd, -)
  if [ "$SCOPE" = namespaced ]; then
    # Nothing to list: the tester can write nothing outside the project
    # (tester_setup proves it); only what carries the run label is checked.
    echo "ok   - namespaced run: the test can write nothing outside its project, so only what carries its run label is checked after it"
    return 0
  fi
  [ "$SCOPE" != scoped ] || SCOPE_GROUPS=$(crd_groups all | jq -R . | jq -cs .)
  snapshot >"$STATE/before" || fail "could not list the cluster-scoped objects before the run"
  cut -f1 "$STATE/before" >"$STATE/before.names"
  checking=1
  echo "ok   - listed the cluster before the run: $(grep -c . "$STATE/before" || true) cluster-scoped objects of $(printf '%s\n' "$kinds" | grep -c .) kinds, to compare after it"
  crd_guard
}
# Before cleanup: label what appeared during the run with the run, so a sweep
# finds it even if this cleanup is cut short.
mark_new() {
  [ -n "$checking" ] || return 0
  snapshot >"$STATE/during" 2>/dev/null || return 0
  cut -f1 "$STATE/during" | LC_ALL=C comm -13 "$STATE/before.names" - >"$STATE/new"
  while read -r obj; do
    kubectl label "$obj" "$RUN_LABEL=$RUN_ID" "$OWNER_LABEL" --overwrite >/dev/null 2>&1 || true
  done <"$STATE/new"
  # Rule 2 holds only if smoke/crd-groups.txt is complete: a CRD that
  # appeared during the run, of a group it does not list, fails the run.
  crd_groups all >"$STATE/groups-all"
  { grep '^customresourcedefinition\.apiextensions\.k8s\.io/' "$STATE/new" || true; } >"$STATE/new-crds"
  crds_in "$STATE/groups-all" <"$STATE/new-crds" >"$STATE/declared"
  LC_ALL=C comm -23 "$STATE/new-crds" "$STATE/declared" |
    sed 's#^customresourcedefinition\.apiextensions\.k8s\.io/##' >"$STATE/undeclared"
}
# After cleanup: the cluster must be as the run found it. Deletion takes a
# moment (a namespace, a volume), so wait for it.
# A namespaced run: what carries its run label, but its project, must be gone.
check_run_labelled() {
  [ "$SCOPE" = namespaced ] && [ -n "$cluster_kinds" ] || return 0
  local deadline left
  deadline=$(($(date +%s) + LEFTOVER_TIMEOUT))
  while :; do
    left=$(kubectl get "$cluster_kinds" -l "$RUN_LABEL=$RUN_ID" -o name 2>/dev/null) || {
      echo "FAIL - could not list what carries this run's label after it, so what it left behind is unknown" >&2
      return 1
    }
    left=$(printf '%s\n' "$left" | { grep -vxF -e "namespace/$NS" -e '' || true; } | paste -sd' ' -)
    [ -n "$left" ] && [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 3
  done
  if [ -n "$left" ]; then
    echo "FAIL - objects carrying this run's label are still there after its cleanup: $left" >&2
    return 1
  fi
  echo "ok   - nothing carrying this run's label is left outside its project"
}
check_leftovers() {
  check_run_labelled || return 1
  [ -n "$checking" ] || return 0
  local deadline left="" changed="" gone="" touched rc=0
  deadline=$(($(date +%s) + LEFTOVER_TIMEOUT))
  while :; do
    snapshot >"$STATE/after" || {
      echo "FAIL - could not list the cluster-scoped objects after the run, so what it left behind is unknown" >&2
      return 1
    }
    cut -f1 "$STATE/after" >"$STATE/after.names"
    left=$(LC_ALL=C comm -13 "$STATE/before.names" "$STATE/after.names" | paste -sd' ' -)
    gone=$(LC_ALL=C comm -23 "$STATE/before.names" "$STATE/after.names" | paste -sd' ' -)
    # There before, and there after but not the same: changed.
    changed=$(LC_ALL=C comm -23 "$STATE/before" "$STATE/after" | cut -f1 | LC_ALL=C comm -12 - "$STATE/after.names" | paste -sd' ' -)
    [ -n "$left$gone$changed" ] && [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 3
  done
  if [ -z "$left$gone$changed" ]; then
    echo "ok   - every cluster-scoped object this run created is gone, and none it found was changed or deleted: the cluster is as the run found it"
    return 0
  fi
  touched="${changed:+ changed: $changed}${gone:+${changed:+;} deleted: $gone}"
  if [ "$LEFTOVERS" = report ]; then
    [ -z "$left" ] || echo "note - cluster-scoped objects this run created are still there after its cleanup; on a long-lived cluster this run would fail: $left"
    [ -z "$touched" ] || echo "note - cluster-scoped objects that were there before this run were changed or deleted during it; on a long-lived cluster this run would fail:$touched"
    return 0
  fi
  if [ -n "$left" ]; then
    echo "FAIL - cluster-scoped objects this run created are still there after its cleanup: $left. The cluster outlives the run: the image's smoke/cleanup.sh or its test's teardown must delete them, or scripts/leftovers-allowed.txt must say why they may stay" >&2
    rc=1
  fi
  if [ -n "$touched" ]; then
    echo "FAIL - cluster-scoped objects that were there before this run were changed or deleted during it:$touched. A test touches only what it created (ADR-007 rev 6, rule 1); if the cluster itself changes one of these kinds, scripts/leftovers-allowed.txt must say so" >&2
    rc=1
  fi
  return "$rc"
}
cleanup() {
  local rc=$?
  mark_new
  # What the image's own deploy script created outside the namespace.
  if [ -x "$CLEANUP" ]; then
    test_env "$CLEANUP" >/dev/null 2>&1 || true
  fi
  # Extras may hold cluster-scoped objects, which do not go with the namespace.
  if [ -n "$(ls -A "$EXTRAS" 2>/dev/null)" ]; then
    kubectl -n "$NS" delete -f "$EXTRAS/" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  if [ -n "$FIXED_NS" ]; then
    empty_namespace false
  elif [ "${SMOKE_PROJECT_REQUEST:-}" = 1 ]; then
    kubectl delete projects.project.openshift.io "$NS" --wait=false >/dev/null 2>&1 || true
  else
    kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1 || true
  fi
  if [ -n "$PROFILE" ] && [ -n "${SMOKE_REQUIRE_SCC:-}" ]; then
    kubectl delete securitycontextconstraints.security.openshift.io "$RUN_ID" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  rm -rf "$EXTRAS"
  check_leftovers || rc=1
  if [ -s "$STATE/undeclared" ]; then
    echo "FAIL - this run installed CRDs whose API groups are not declared in $DIR/smoke/crd-groups.txt: $(paste -sd' ' "$STATE/undeclared"). Undeclared, rule 2 could not refuse a cluster that already has them (ADR-007 rev 6): add their groups" >&2
    rc=1
  fi
  rm -rf "$STATE"
  exit "$rc"
}
trap cleanup EXIT
# Stopped from outside (a time limit, scripts/lib.sh run_with_limit; story
# P.2f): say where it stood, then the EXIT trap cleans up as usual. A run whose
# output goes to a file (the functional test's second run, the do-nothing
# controls) runs in a subshell, so that the file is that process's and not
# this shell's: a trap runs in the function it interrupts, with that
# function's redirections, and a stop during the second run once sent its
# dump into the second run's file, which the cleanup then deleted. It said
# nothing at all (cloudnative-pg on OpenShift, run 50738201685, issue #590).
# The stop shows how far that run got, then the dump.
run_log="" run_what=""
stopped() {
  if [ -n "$run_log" ] && [ -s "$run_log" ]; then
    echo "--- stopped during $run_what; its output so far:" >&2
    sed 's/^/       /' "$run_log" >&2
  fi
  dump
  exit 143
}
trap stopped TERM

# What the namespace holds: pods, events, logs. For a failure, and a stop.
dump() {
  {
    echo "--- pods"
    kubectl -n "$NS" get pods -o wide 2>&1 || true
    echo "--- events"
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>&1 | tail -n 15 || true
    echo "--- logs"
    if [ "$custom" = true ]; then
      for pod in $(kubectl -n "$NS" get pods -o name 2>/dev/null); do
        echo "--- $pod"
        kubectl -n "$NS" logs "$pod" --all-containers --tail=25 2>&1 || true
      done
    else
      kubectl -n "$NS" logs smoke --tail=40 2>&1 || true
    fi
    # A Crossplane package: what Crossplane knows of it (SA-10769).
    [ "$KIND" != xpkg ] || XPKG_SMOKE_DUMP=1 test_env "$(dirname "$0")/xpkg-smoke.sh" 2>&1 || true
  } >&2
}
fail() {
  echo "FAIL - $1" >&2
  dump
  exit 1
}

# SCC (OpenShift): the annotation openshift.io/scc on every pod in the
# namespace names the SCC that admitted it. A pod that slipped in under a
# looser one has not proven anything.
require_scc() {
  [ -n "${SMOKE_REQUIRE_SCC:-}" ] || return 0
  local pods bad
  pods=$(kubectl -n "$NS" get pods -o json) || fail "could not read the pods to check their SCC"
  [ "$(jq '.items | length' <<<"$pods")" -gt 0 ] || fail "no pod in the namespace to check the SCC of"
  # The pods of an image with a profile, under the run's own SCC instead.
  bad=$(jq -r --arg scc "$SMOKE_REQUIRE_SCC" --arg own "${PROFILE:+$RUN_ID}" --arg image "$REF" '.items[]
    | (if $own != "" and any(.spec.containers[]; .image == $image) then $own else $scc end) as $want
    | select((.metadata.annotations["openshift.io/scc"] // "") != $want)
    | "\(.metadata.name) under \(.metadata.annotations["openshift.io/scc"] // "none")"' <<<"$pods" | paste -sd, -)
  [ -z "$bad" ] || fail "admitted under another SCC than $SMOKE_REQUIRE_SCC${PROFILE:+ (or, for the image, $RUN_ID)}: $bad"
  if [ -n "$PROFILE" ]; then
    echo "ok   - the image's pods were admitted under the run's own SCC for its declared profile, and no other pod was"
  else
    echo "ok   - every pod in the namespace was admitted under the $SMOKE_REQUIRE_SCC SCC"
  fi
}
# The SCC of a run whose image declares a profile: that profile and no more,
# for the service accounts of this namespace only. Any user, not only root: an
# SCC admits a pod whole, and its other containers run as ordinary users.
# Root is allowed already, so this adds no privilege; check_profile is what
# fails a container that is root and not the image's.
profile_scc() {
  jq -n --argjson profile "$PROFILE" --arg name "$RUN_ID" --arg ns "$NS" --arg label "$RUN_LABEL" '{
    apiVersion: "security.openshift.io/v1", kind: "SecurityContextConstraints",
    metadata: { name: $name, labels: { ($label): $name } },
    groups: [ "system:serviceaccounts:" + $ns ], users: [],
    runAsUser: { type: "RunAsAny" }, allowedCapabilities: $profile.capabilities,
    defaultAddCapabilities: null, requiredDropCapabilities: [ "ALL" ],
    allowPrivilegedContainer: false, allowPrivilegeEscalation: false, defaultAllowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
    allowHostDirVolumePlugin: false, allowHostIPC: false, allowHostNetwork: false, allowHostPID: false, allowHostPorts: false,
    seLinuxContext: { type: "MustRunAs" }, fsGroup: { type: "RunAsAny" }, supplementalGroups: { type: "RunAsAny" },
    seccompProfiles: [ "runtime/default" ], priority: null,
    volumes: [ "configMap", "downwardAPI", "emptyDir", "persistentVolumeClaim", "projected", "secret" ] }' |
    kubectl create -f - >/dev/null
}
check_profile() {
  [ -n "$PROFILE" ] || return 0
  local pods over
  pods=$(kubectl -n "$NS" get pods -o json) || fail "could not read the pods to check them against the declared profile"
  over=$(over_profile "$PROFILE" "$REF" <<<"$pods") || fail "could not check the pods against the declared profile"
  [ -z "$over" ] || fail "beyond the declared security profile ($PROFILE_SAYS): $(paste -sd';' - <<<"$over")"
  echo "ok   - the image runs under its declared security profile ($PROFILE_SAYS): every other capability dropped, no privilege escalation, read-only root filesystem, nothing of the node; no other container has any of it"
}

leftover_setup

if [ -n "$FIXED_NS" ]; then
  # Whoever created it set its pod security; on OpenShift the SCC check below
  # is what proves the restriction.
  empty_namespace true
  echo "ok   - using namespace $NS, emptied first (not created or deleted by this test)"
else
  if [ "${SMOKE_PROJECT_REQUEST:-}" = 1 ]; then
    # OpenShift's own self-service: the requester becomes admin of this
    # project, and of no other namespace.
    jq -n --arg ns "$NS" '{ apiVersion: "project.openshift.io/v1", kind: "ProjectRequest", metadata: { name: $ns } }' |
      kubectl create -f - >/dev/null || fail "could not request the project $NS"
  else
    kubectl create namespace "$NS" >/dev/null || fail "could not create the namespace $NS"
  fi
  # podSecurityLabelSync=false: on OpenShift, keep these labels as set.
  kubectl label namespace "$NS" --overwrite "$RUN_LABEL=$RUN_ID" "$OWNER_LABEL" \
    pod-security.kubernetes.io/enforce="$POD_SECURITY" pod-security.kubernetes.io/enforce-version=latest \
    security.openshift.io/scc.podSecurityLabelSync=false >/dev/null || fail "could not label the namespace $NS"
  # A new namespace gets its default service account a moment later, and a pod
  # created before that is refused ("serviceaccount default not found": seen in
  # CI on 2026-11-29). Wait for it, so that refusal is never mistaken for one
  # by pod security.
  sa_deadline=$(($(date +%s) + 60))
  until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$sa_deadline" ] || fail "the namespace did not get its default service account within 60s"
    sleep 1
  done
  if [ -n "$PROFILE" ]; then
    echo "ok   - namespace $NS admits the image's declared security profile; its pods are checked against it below"
  else
    echo "ok   - namespace $NS enforces restricted pod security"
  fi
fi
if [ -n "$PROFILE" ] && [ -n "${SMOKE_REQUIRE_SCC:-}" ]; then
  profile_scc || fail "could not make the run's SCC for the declared security profile"
fi

[ "$SCOPE" != namespaced ] || tester_setup

# No route to the internet for the image under test. A policy takes a moment
# to apply to a new pod, and an image that fetches something in its first
# second would slip through (seen with a fixture, 2026-11-29). So the pod
# gets an init container (NO_INTERNET_INIT, below) that waits until it can no
# longer reach an address outside the cluster, and only then does the image
# start. If the cluster never blocks it, the init container fails and so does
# the test: a cluster that does not enforce network policies does not pass by
# default.
api_ips=$(kubectl get endpointslices.discovery.k8s.io -n default -l kubernetes.io/service-name=kubernetes \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{"\n"}{end}' 2>/dev/null | sort -u)
[ -n "$api_ips" ] || fail "could not find the address of the Kubernetes API server"
# shellcheck disable=SC2086 # one argument per address
no_internet_policy $api_ips | kubectl -n "$NS" apply -f - >/dev/null || fail "could not apply the no-internet network policy"
echo "ok   - the no-internet network policy is in place for the pods marked for it"

shopt -s nullglob
extras=("$DIR"/smoke/*.yaml)
shopt -u nullglob
if [ "${#extras[@]}" -gt 0 ]; then
  # __NAMESPACE__ in an extra manifest is replaced with the test namespace,
  # and __RUN_AS_USER__ with the UID the image under test runs as. Where the
  # cluster assigns the UID (OpenShift), a line naming __RUN_AS_USER__ is
  # dropped, so the cluster assigns that one too: restricted-v2 rejects a UID
  # outside the namespace's range.
  for f in "${extras[@]}"; do
    if [ -n "$RUN_AS_USER" ]; then
      sed -e "s/__NAMESPACE__/$NS/g" -e "s/__RUN_AS_USER__/$RUN_AS_USER/g" "$f"
    else
      sed -e "s/__NAMESPACE__/$NS/g" -e '/__RUN_AS_USER__/d' "$f"
    fi >"$EXTRAS/$(basename "$f")"
  done
  # Rule 1 (ADR-007 rev 6): the extras are deleted after the run, by name, so
  # none may name a cluster-scoped object the cluster already has.
  if [ -n "$checking" ]; then
    for f in "$EXTRAS"/*.yaml; do
      cat "$f"
      printf '\n---\n'
    done | "$ENGINE" run --rm -i "$YQ_IMAGE" -o=json -I=0 '.' |
      jq -r 'select(. != null and .kind != null) | (.kind | ascii_downcase)
        + (if ((.apiVersion // "v1") | test("/")) then "." + (.apiVersion | sub("/[^/]*$"; "")) else "" end)
        + "/" + .metadata.name' | LC_ALL=C sort -u >"$STATE/extras" || {
      rm -f "$EXTRAS"/*.yaml
      fail "could not read the extra manifests in $DIR/smoke/"
    }
    existing=$(LC_ALL=C comm -12 "$STATE/before.names" "$STATE/extras" | paste -sd' ' -)
    if [ -n "$existing" ]; then
      rm -f "$EXTRAS"/*.yaml # so this run's cleanup deletes none of them
      fail "the cluster already has $existing, which $DIR/smoke/ would apply and delete after the run: a test touches only what it created (ADR-007 rev 6, rule 1)"
    fi
  fi
  as_tester kubectl -n "$NS" apply -f "$EXTRAS/" >/dev/null ||
    fail "could not apply the extra manifests in $DIR/smoke/${FIXED_NS:+ (in a fixed namespace they must be namespaced: no ClusterRole, ClusterRoleBinding or Namespace)}"
  # Wait for any dependency the extras deploy, so the image under test is not
  # failed for starting before it.
  if [ -n "$(kubectl -n "$NS" get deployments -o name 2>/dev/null)" ]; then
    kubectl -n "$NS" wait --for=condition=Available deployment --all --timeout="${TIMEOUT}s" >/dev/null 2>&1 ||
      fail "a dependency in $DIR/smoke/ did not become available within ${TIMEOUT}s"
  fi
  echo "ok   - extra manifests applied and their deployments are available"
fi

if [ "$custom" = true ]; then
  [ -x "$DEPLOY" ] || fail "$DEPLOY is not executable"
  echo "--- deploy: $DEPLOY"
  test_env "$DEPLOY" || fail "$DEPLOY failed: the image could not be deployed and brought up"
  echo "ok   - deployed and up, by its own deploy script"
  check_profile
  require_scc
else
  if ! out=$(render | as_tester kubectl -n "$NS" apply -f - 2>&1); then
    printf '%s\n' "$out" >&2
    fail "the cluster rejected the pod (pod security or admission)"
  fi
  echo "ok   - pod admitted under restricted pod security"

  require_scc

  # Poll, so a container that exits is reported at once and not after the timeout.
  deadline=$(($(date +%s) + TIMEOUT))
  while :; do
    ready=$(kubectl -n "$NS" get pod smoke -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    phase=$(kubectl -n "$NS" get pod smoke -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$ready" = "True" ] && break
    init_exit=$(kubectl -n "$NS" get pod smoke -o jsonpath='{.status.initContainerStatuses[0].state.terminated.exitCode}' 2>/dev/null || true)
    case "$init_exit" in "" | 0) ;; *) fail "the pod could still reach the internet after a minute: this cluster does not enforce the no-internet network policy, so the test cannot show the image works without it" ;; esac
    case "$phase" in Failed | Succeeded) fail "the container exited before becoming Ready (phase $phase)" ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || fail "the pod did not become Ready within ${TIMEOUT}s"
    sleep 2
  done
  echo "ok   - pod is Ready (UID ${RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"

  kubectl get --raw "/api/v1/namespaces/$NS/pods/smoke:$PORT/proxy$PATH_" >/dev/null 2>&1 ||
    fail "GET $PATH_ on port $PORT did not succeed"
  echo "ok   - GET $PATH_ on port $PORT succeeds"

  restarts=$(kubectl -n "$NS" get pod smoke -o jsonpath='{.status.containerStatuses[0].restartCount}')
  phase=$(kubectl -n "$NS" get pod smoke -o jsonpath='{.status.phase}')
  if [ "$restarts" != "0" ] || [ "$phase" != "Running" ]; then
    fail "the container did not stay up (phase $phase, restarts $restarts)"
  fi
  echo "ok   - still running, no restarts"
fi

# The image's own functional test, if it ships one: does it do its job, not
# just start? Same cluster, same namespace, same restrictions. Its exit status
# decides (docs/planning/f1-functional-tests.md).
if [ -d "$DIR/functional" ]; then
  ftest="$DIR/functional/test.sh"
  [ -x "$ftest" ] || fail "functional test $ftest is missing or not executable"
  echo "--- functional test: $ftest"
  test_pod=smoke
  [ "$custom" = false ] || test_pod="${SMOKE_TEST_POD:-}"
  # A chart whose workload is a Deployment has no predictable pod name, so
  # testPod may be a label selector instead of a name: anything containing '='.
  # It can only be resolved here, after the deploy step has run (chart-test.sh
  # substitutes {release} before the install, so it cannot resolve one itself).
  # Fails closed: a selector that matches no pod is a failure, not an empty
  # TEST_POD that would make the functional test start a pod of its own and
  # quietly test the image instead of the chart.
  case "$test_pod" in
    *=*)
      selector=$test_pod
      # -o name, not a jsonpath filter on deletionTimestamp: kubectl's jsonpath
      # does not match an item whose filtered field is ABSENT, and a pod that is
      # not being deleted has no deletionTimestamp at all - so the filter
      # excluded every healthy pod and matched nothing (seen 2026-12-21, with a
      # Running pod sitting right there in the diagnostics).
      # awk reads to the end: head closed the pipe on a second pod, and under
      # pipefail kubectl's SIGPIPE (exit 141) failed the test (PR #1070's
      # harbor-jobservice run, two jobservice pods).
      test_pod=$(kubectl -n "$NS" get pod -l "$selector" -o name 2>/dev/null | awk 'NR == 1')
      test_pod=${test_pod#pod/}
      [ -n "$test_pod" ] || fail "testPod selector '$selector' matches no pod in $NS"
      echo "ok   - testPod selector '$selector' resolved to $test_pod"
      ;;
  esac
  if TEST_POD="$test_pod" test_env "$ftest"; then
    echo "ok   - functional test passed"
  else
    fail "functional test failed: the image starts but does not do its job"
  fi
  # The mutation check below runs the test again in this namespace, with what
  # this run left behind. So first the test must pass a second time on the
  # real image: then a failure on the stand-in is the image's absence, not a
  # leftover ("already exists"). Kubernetes e2e tests must be re-runnable for
  # the same reason. Its output is kept out of the evidence: the cases were
  # counted once.
  run_log="$STATE/rerun.log" run_what="the functional test's second run"
  if ! (TEST_POD="$test_pod" test_env "$ftest") >"$run_log" 2>&1; then
    sed 's/^/       /' "$run_log" >&2
    fail "functional test does not pass a second time on the same image: it depends on a clean namespace, so the mutation check below could not tell a do-nothing image from its own leftovers"
  fi
  run_log=""
  echo "ok   - the functional test passes a second time on the same image (it does not depend on a clean namespace)"
fi

# Shutdown (ADR-010 layer 4; copied from Hummingbird's "shutdown" test): asked
# to stop, the image stops. Deleting the pod sends SIGTERM and, 30 seconds
# later, SIGKILL. An image that takes the full 30 seconds ignored the request
# and was killed: it would lose whatever it had not written yet, and it slows
# every rollout. Only for images run as the generic pod; one that deploys
# itself may be several pods.
if [ "$custom" = false ]; then
  limit=${SMOKE_SHUTDOWN_SECONDS:-15}
  started=$(date +%s)
  kubectl -n "$NS" delete pod smoke --wait=true --timeout=90s >/dev/null 2>&1 || fail "the pod could not be deleted"
  took=$(($(date +%s) - started))
  [ "$took" -le "$limit" ] || fail "the image did not stop within ${limit}s of being asked to (it took ${took}s): it ignores SIGTERM or shuts down too slowly"
  echo "ok   - asked to stop, it stopped within ${limit}s (${took}s)"
fi

wait_until_replaced() { # until no running pod in the namespace runs the image under test
  local deadline=$(($(date +%s) + TIMEOUT))
  while [ -n "$(kubectl -n "$NS" get pods -o json | jq -r --arg ref "$REF" \
    '.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running") | select([.spec.containers[].image] | index($ref)) | .metadata.name')" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "mutation: pods still run the image under test ${TIMEOUT}s after it was replaced"
    sleep 2
  done
}

# Mutation (story T.2 step 1, Jira SA-9845): the functional test must fail when
# the image does nothing. A test that passes either way proves nothing, and a
# test can drift into that state unnoticed; so this is checked on every run,
# not once by hand. The image under test is replaced, in place and with every
# fixture left as it was, by UBI minimal (UBI_MINIMAL_IMAGE in tools.env),
# which runs nothing the test expects, and the functional test runs again with
# it as TEST_IMAGE. No vendor we read does this (docs/references.md §10).
if [ -d "$DIR/functional" ]; then
  MUTANT=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
  echo "--- mutation: the functional test again, with the image replaced by one that does nothing"
  if [ "$KIND" = xpkg ]; then
    # Crossplane owns a package's deployment and would put the image back, but
    # it builds that deployment from the DeploymentRuntimeConfig the package
    # smoke test made (scripts/xpkg-smoke.sh). The stand-in goes there, with
    # Recreate, and Crossplane rolls the package pod itself.
    # First, while the package still runs: delete what the functional test
    # made of its kinds, so the package releases its finalizers. The stand-in
    # never will (2026-12-10: a ProviderConfig left that way held its CRD and
    # its namespace on OpenShift). The test makes them again below.
    if held=$(crossplane_delete_resources "$NS" "$TIMEOUT"); then
      echo "ok   - what the functional test made of the package's kinds was deleted while the package still ran, so it released its finalizers"
    else
      echo "note - the package did not release these within ${TIMEOUT}s of their deletion; the cleanup removes their finalizers: $held"
    fi
    drc=$(kubectl get deploymentruntimeconfig.pkg.crossplane.io "xpkg-smoke-$NAME" -o json 2>/dev/null) ||
      fail "mutation: no DeploymentRuntimeConfig xpkg-smoke-$NAME to give the stand-in to"
    jq --arg ref "$REF" --arg mutant "$MUTANT" '
      .spec.deploymentTemplate.spec.template.spec.containers |= map(if .image == $ref then .image = $mutant else . end)
      | .spec.deploymentTemplate.spec.strategy = { type: "Recreate" }' <<<"$drc" |
      kubectl replace -f - >/dev/null || fail "mutation: could not give the stand-in to the package's runtime config"
    # Crossplane re-renders the package's deployment from the runtime config
    # only when it reconciles the package again; deleting the deployment it
    # owns makes it do so now (seen on kind, 2026-12-03: changing the config
    # alone left the pod running the image under test for minutes).
    for d in $(kubectl -n "$NS" get deployments -o json | jq -r --arg ref "$REF" \
      '.items[] | select([.spec.template.spec.containers[].image] | index($ref)) | .metadata.name'); do
      kubectl -n "$NS" delete deployment "$d" --wait=false >/dev/null || fail "mutation: could not delete the package's deployment $d"
    done
    wait_until_replaced
  elif [ "$custom" = false ]; then
    # The generic pod is gone after the shutdown check: run it again, same
    # spec, with the stand-in.
    (REF=$MUTANT render) | as_tester kubectl -n "$NS" apply -f - >/dev/null || fail "mutation: could not start the stand-in pod"
  else
    # Every pod and workload in the namespace that runs the image under test
    # gets the stand-in instead; pods a controller owns follow their
    # controller. Deployments switch to Recreate, because a rolling update
    # would keep the old pod until the stand-in is Ready, which it never is.
    # StatefulSets switch to OnDelete for the same reason: a rolling update
    # of several pods stops at the first stand-in and leaves the others on
    # the image under test (charts/redis's replicas, story C.3 step 3).
    # No resourceVersion, and one raw PUT per object: an update without one
    # is unconditional, and the API server retries it itself, so a workload
    # whose status moved since it was read (pods that just failed over, or
    # restart after the test) is not refused with Conflict (#838, run
    # 51793517489). Plain 'kubectl replace' is not enough: it reads the object
    # again and puts that resourceVersion back, and a StatefulSet's status
    # still moved in between (redis-replication, run 53309641137).
    # An object already being deleted is left out: a pod a test deleted
    # without waiting is still listed while it terminates, and replacing it
    # fails with NotFound once it is gone (publish run 52250133188, SA-11005).
    replaced=$(kubectl -n "$NS" get pods,deployments,statefulsets,daemonsets -o json | jq --arg ref "$REF" --arg mutant "$MUTANT" '
      def uses: [ (.spec.template.spec // .spec) | (.containers // [])[], (.initContainers // [])[] | .image ] | index($ref);
      def swap: (.spec.template.spec // .spec) |= ((.containers, .initContainers) |= (if . == null then null else map(if .image == $ref then .image = $mutant else . end) end));
      { apiVersion: "v1", kind: "List", items: [ .items[]
          | select(.metadata.deletionTimestamp == null)
          | select(uses)
          | select(.kind != "Pod" or ((.metadata.ownerReferences // []) | length) == 0)
          | swap
          | if .kind == "Deployment" then .spec.strategy = { type: "Recreate" } else . end
          | if .kind == "StatefulSet" then .spec.updateStrategy = { type: "OnDelete" } else . end
          | del(.metadata.resourceVersion) ] }')
    [ "$(jq '.items | length' <<<"$replaced")" -gt 0 ] ||
      fail "mutation: nothing in the namespace runs the image under test, so it cannot be replaced (does the deploy script use TEST_IMAGE?)"
    while IFS=' ' read -r path obj; do
      kubectl replace --raw "$path" -f - <<<"$obj" >/dev/null || fail "mutation: could not replace the image under test ($path)"
    done < <(jq -r --arg ns "$NS" '.items[] | "\(if .kind == "Pod" then "/api/v1" else "/apis/apps/v1" end)/namespaces/\($ns)/\(.kind | ascii_downcase)s/\(.metadata.name) \(tojson)"' <<<"$replaced")
    # Every StatefulSet replaced is OnDelete now (openbao-helm's default, or
    # set above), so it keeps its running pods on the old template: delete
    # the ones that still run the image under test, so the StatefulSet makes
    # them again with the stand-in. Only those: every other workload moves
    # its pods itself.
    ondelete=$(jq -c '[.items[] | select(.kind == "StatefulSet") | .metadata.name]' <<<"$replaced")
    kubectl -n "$NS" get pods -o json | jq -r --arg ref "$REF" --argjson sts "$ondelete" '.items[]
      | select(.metadata.deletionTimestamp == null)
      | select(any(.metadata.ownerReferences[]?; .kind == "StatefulSet" and (.name as $n | $sts | index($n))))
      | select([.spec.containers[].image] | index($ref)) | .metadata.name' |
      while IFS= read -r p; do kubectl -n "$NS" delete pod "$p" --wait=false >/dev/null 2>&1 || true; done
    wait_until_replaced
  fi
  run_log="$STATE/mutation.log" run_what="the functional test with the image replaced by one that does nothing"
  if (TEST_POD="$test_pod" TEST_TIMEOUT="${SMOKE_MUTATION_TIMEOUT:-20}" test_env "$ftest") >"$run_log" 2>&1; then
    fail "mutation: the functional test passes even when the image does nothing (replaced by $MUTANT): it does not test the image"
  fi
  run_log=""
  echo "ok   - control: with the image replaced by one that does nothing, the functional test fails"
  MUTANT=""
fi

# Upgrade (story T.2 step 2): the previous published release hands its data
# over to this build. functional/upgrade.bats deploys TEST_PREVIOUS_IMAGE
# itself, with persistent storage, writes data through its API, moves the
# workload to TEST_IMAGE and checks the data and the API. SMOKE_PREVIOUS_IMAGE
# is given by the pipeline (scripts/previous-release.sh); none is published
# yet for a new image. Then the same test with the stand-in as the new image
# must fail, as for the functional test.
if [ -f "$DIR/functional/upgrade.bats" ]; then
  BATS_RUN=${SMOKE_BATS:-$ROOT/scripts/bats.sh}
  if [ -z "${SMOKE_PREVIOUS_IMAGE:-}" ]; then
    echo "--- upgrade test not run: no previous release given (SMOKE_PREVIOUS_IMAGE); none is published yet, or this run does not upgrade"
  else
    echo "--- upgrade test: $SMOKE_PREVIOUS_IMAGE -> the image under test"
    if TEST_PREVIOUS_IMAGE="$SMOKE_PREVIOUS_IMAGE" test_env "$BATS_RUN" "$DIR/functional/upgrade.bats"; then
      echo "ok   - upgrade: the previous release hands over to this build, with its data"
    else
      fail "upgrade test failed: this build does not take over from the previous release ($SMOKE_PREVIOUS_IMAGE) with its data"
    fi
    MUTANT=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
    run_log="$STATE/upgrade-mutation.log" run_what="the upgrade test to an image that does nothing"
    if (TEST_PREVIOUS_IMAGE="$SMOKE_PREVIOUS_IMAGE" TEST_TIMEOUT="${SMOKE_MUTATION_TIMEOUT:-20}" test_env "$BATS_RUN" "$DIR/functional/upgrade.bats") >"$run_log" 2>&1; then
      fail "upgrade mutation: the upgrade test passes even when the new image does nothing (upgrading to $MUTANT): it does not test the upgrade"
    fi
    run_log=""
    echo "ok   - control: upgrading to an image that does nothing fails the upgrade test"
    MUTANT=""
  fi
fi

if [ -d "$DIR/functional" ]; then
  echo "smoke-test: $NAME works and does its job on this cluster under restricted pod security"
else
  echo "smoke-test: $NAME works on this cluster under $([ -z "$PROFILE" ] && echo "restricted pod security" || echo "its declared security profile ($PROFILE_SAYS)")"
fi
