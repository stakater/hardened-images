#!/usr/bin/env bash
# What smoke/deploy.sh made outside the namespace, and the volumes the
# provisioner made: only this run's, as every name carries the namespace's.
# csi-provisioner puts a finalizer on each volume it makes and removes it once
# the driver deleted the volume; once the provisioner is gone (the mutation
# check replaces it) nothing would, so the finalizer is removed here.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
NAME=csi-provisioner-$NS
kubectl -n "$NS" delete persistentvolumeclaims --all --wait=false >/dev/null 2>&1
kubectl get persistentvolumes -o json 2>/dev/null |
  jq -r --arg a "$NAME" --arg b "$NAME-absent" '.items[] | select(.spec.storageClassName == $a or .spec.storageClassName == $b) | .metadata.name' |
  while read -r pv; do
    kubectl patch persistentvolume "$pv" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
    kubectl delete persistentvolume "$pv" --wait=false >/dev/null 2>&1
  done
kubectl delete storageclass "$NAME" "$NAME-absent" --ignore-not-found >/dev/null 2>&1
kubectl delete clusterrolebinding "$NAME" --ignore-not-found >/dev/null 2>&1
kubectl delete clusterrole "$NAME" --ignore-not-found >/dev/null 2>&1
exit 0
