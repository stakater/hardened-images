#!/usr/bin/env bash
# Deploy Valkey's search module for the smoke test (scripts/smoke-test.sh).
#
# The image serves nothing and the module cannot run alone: it is an init
# container that copies the module into a volume Red Hat's Valkey loads
# (story L.2). So this runs it that way: one pod under restricted pod security
# (an arbitrary UID in group 0, read-only root filesystem, no capabilities, no
# route to the internet), with this image as an init container that writes
# /modules, an emptyDir, using its own entrypoint and arguments, and Red Hat's
# Valkey (VALKEY_IMAGE in tools.env) as the container, started with
# --loadmodule. Valkey exits if a module does not load, so the pod is Ready
# only once the module loaded and the server answers PING. Passes when the
# init container exited 0, the pod is Ready and has not restarted, and
# MODULE LIST names the module. What the module does is the functional
# test's job. Everything it makes is in the namespace, so there is no
# cleanup.sh.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
VALKEY=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env): the Valkey the module is loaded into}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
POD=valkey-search
MODULE=search

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

jq -n --arg image "$IMAGE" --arg valkey "$VALKEY" --arg uid "$uid" --arg pod "$POD" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
  | {
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $pod, labels: { "app.kubernetes.io/name": $pod, "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
    securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
    volumes: [ { name: "modules", emptyDir: {} }, { name: "data", emptyDir: {} } ],
    initContainers: ($init + [ {
      name: "module", image: $image, imagePullPolicy: "IfNotPresent",
      volumeMounts: [ { name: "modules", mountPath: "/modules" } ],
      securityContext: $restricted
    } ]),
    containers: [ {
      name: "valkey", image: $valkey, imagePullPolicy: "IfNotPresent",
      args: [ "--bind", "127.0.0.1", "--dir", "/data", "--save", "", "--appendonly", "no",
              "--loadmodule", "/usr/lib64/valkey/modules/libsearch.so" ],
      volumeMounts: [ { name: "modules", mountPath: "/usr/lib64/valkey/modules", readOnly: true },
                      { name: "data", mountPath: "/data" } ],
      securityContext: $restricted,
      readinessProbe: { exec: { command: [ "valkey-cli", "PING" ] }, periodSeconds: 2, failureThreshold: 60 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the pod did not become ready within $((TIMEOUT * 2))s: Valkey did not start with the module" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  kubectl -n "$NS" logs "$POD" --all-containers --tail=30 >&2 || true
  exit 1
fi
copied=$(kubectl -n "$NS" get pod "$POD" -o json | jq -r '.status.initContainerStatuses[] | select(.name == "module") | .state.terminated.exitCode // "none"')
[ "$copied" = "0" ] || {
  echo "deploy: the module's init container did not exit 0 (exit code: $copied)" >&2
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
modules=$(kubectl -n "$NS" exec "$POD" -c valkey -- valkey-cli MODULE LIST)
echo "MODULE LIST: $(printf '%s' "$modules" | tr '\n' ' ')"
printf '%s\n' "$modules" | grep -qx "$MODULE" || {
  echo "deploy: Valkey runs, but MODULE LIST does not name $MODULE" >&2
  exit 1
}
kubectl -n "$NS" logs "$POD" -c valkey | grep -i module || true
echo "ok   - as an init container, the image copied the module into Red Hat's Valkey, which loaded it (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
