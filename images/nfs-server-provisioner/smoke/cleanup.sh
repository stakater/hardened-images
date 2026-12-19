#!/usr/bin/env bash
# What smoke/deploy.sh made outside the namespace, and the volumes the
# provisioner made there: once it is gone (the mutation check replaces it)
# nothing else deletes them. Only this run's: the StorageClass carries the
# namespace's name.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
NAME=nfs-provisioner-$NS
kubectl -n "$NS" delete pods,persistentvolumeclaims --all --wait=false >/dev/null 2>&1
kubectl get persistentvolumes -o json 2>/dev/null | jq -r --arg c "$NAME" '.items[] | select(.spec.storageClassName == $c) | .metadata.name' |
  while read -r pv; do kubectl delete persistentvolume "$pv" --wait=false >/dev/null 2>&1; done
kubectl delete storageclass "$NAME" --ignore-not-found >/dev/null 2>&1
kubectl delete clusterrolebinding "$NAME" --ignore-not-found >/dev/null 2>&1
kubectl delete clusterrole "$NAME" --ignore-not-found >/dev/null 2>&1
exit 0
