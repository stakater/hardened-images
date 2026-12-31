#!/usr/bin/env bash
# The Harbor stack, end to end (scripts/stack-test.sh): our core, job service,
# registry, registry controller and portal, together, installed from
# upstream's chart the way each image's own smoke test installs it
# (images/harbor-core/smoke/deploy.sh), against our PostgreSQL 17 and our
# Valkey, in a namespace that enforces restricted pod security. Each image's
# smoke test runs it next to upstream's builds of the other four; this runs
# ours with each other.
#
# Then Harbor's functional test (images/harbor-core/functional/test.sh), once,
# against our five images: every part healthy, an image pushed to a private
# project with crane and pulled back with the same digest, a garbage
# collection run by the job service through the registry controller, the
# portal served (controls: a wrong password and an anonymous push are
# refused).
set -euo pipefail

ROOT=${TEST_ROOT:?}
NS=stack-harbor

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest >/dev/null
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done

export HARBOR_CORE_IMAGE=${TEST_IMAGE_HARBOR_CORE:?} HARBOR_JOBSERVICE_IMAGE=${TEST_IMAGE_HARBOR_JOBSERVICE:?}
export HARBOR_REGISTRY_IMAGE=${TEST_IMAGE_HARBOR_REGISTRY:?} HARBOR_REGISTRYCTL_IMAGE=${TEST_IMAGE_HARBOR_REGISTRYCTL:?}
export HARBOR_PORTAL_IMAGE=${TEST_IMAGE_HARBOR_PORTAL:?} HARBOR_EXPORTER_IMAGE=${TEST_IMAGE_HARBOR_EXPORTER:?}
TEST_NAMESPACE=$NS TEST_IMAGE=$HARBOR_CORE_IMAGE TEST_RUN_AS_USER=1000680000 HARBOR_COMPONENT=core \
  "$ROOT/images/harbor-core/smoke/deploy.sh"

images=$(kubectl -n "$NS" get deployments -l app=harbor -o json |
  jq -r '[.items[] | .spec.template.spec.containers[].image] | sort | join(" ")')
want=$(printf '%s\n' "$HARBOR_CORE_IMAGE" "$HARBOR_JOBSERVICE_IMAGE" "$HARBOR_REGISTRY_IMAGE" "$HARBOR_REGISTRYCTL_IMAGE" "$HARBOR_PORTAL_IMAGE" "$HARBOR_EXPORTER_IMAGE" | sort | paste -sd' ' -)
[ "$images" = "$want" ] || {
  echo "FAIL - Harbor runs '$images', expected our six images" >&2
  exit 1
}
echo "ok   - Harbor runs our core, job service, registry, registry controller, portal and exporter, and nothing else"

echo "--- functional test: harbor"
TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 "$ROOT/images/harbor-core/functional/test.sh"
