#!/usr/bin/env bash
# The Flux stack, end to end (scripts/stack-test.sh): our source, kustomize,
# helm and notification controllers, together, installed from Flux's
# install.yaml the way each image's own smoke test installs it, in a
# namespace that enforces restricted pod security, next to a Git and chart
# server in that namespace. Each image's smoke test runs it next to
# upstream's builds of the other three; this runs ours with each other.
#
# Then the four functional tests, against our four images:
#   source: a GitRepository from the Git server is fetched at the commit
#     pushed and served as an artifact, a new commit moves it, a
#     HelmRepository and HelmChart are packaged (controls: a missing
#     repository and a missing chart version are not Ready);
#   kustomize: a Kustomization applies a directory of that repository, and a
#     change in Git is applied, with a removed file's object pruned
#     (controls: nothing before it applies; a missing path is not Ready);
#   helm: a HelmRelease installs a chart from the chart repository in the
#     namespace, and a change of values upgrades it (controls: nothing
#     before it installs; a missing chart version installs nothing);
#   notification: a webhook makes a GitRepository reconcile, and an Alert
#     forwards our source-controller's event to a webhook (controls: an
#     unknown webhook path is refused; an Alert for another object gets
#     nothing).
set -euo pipefail

SOURCE=${TEST_IMAGE_FLUX_SOURCE_CONTROLLER:?} KUSTOMIZE=${TEST_IMAGE_FLUX_KUSTOMIZE_CONTROLLER:?}
HELM=${TEST_IMAGE_FLUX_HELM_CONTROLLER:?} NOTIFICATION=${TEST_IMAGE_FLUX_NOTIFICATION_CONTROLLER:?}
ROOT=${TEST_ROOT:?}
NS=stack-flux

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest >/dev/null
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done

TEST_NAMESPACE=$NS TEST_IMAGE=$SOURCE TEST_RUN_AS_USER=1000680000 FLUX_COMPONENT=source-controller \
  FLUX_KUSTOMIZE_CONTROLLER_IMAGE=$KUSTOMIZE FLUX_HELM_CONTROLLER_IMAGE=$HELM FLUX_NOTIFICATION_CONTROLLER_IMAGE=$NOTIFICATION \
  "$ROOT/images/flux-source-controller/smoke/deploy.sh"

images=$(kubectl -n "$NS" get deployments -l app.kubernetes.io/part-of=flux -o json |
  jq -r '[.items[] | .spec.template.spec.containers[].image] | sort | join(" ")')
want=$(printf '%s\n' "$SOURCE" "$KUSTOMIZE" "$HELM" "$NOTIFICATION" | sort | paste -sd' ' -)
[ "$images" = "$want" ] || {
  echo "FAIL - Flux runs '$images', expected our four images" >&2
  exit 1
}
echo "ok   - Flux runs our source, kustomize, helm and notification controllers, and nothing else"

for c in source kustomize helm notification; do
  echo "--- functional test: flux-$c-controller"
  TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 "$ROOT/images/flux-$c-controller/functional/test.sh"
done
