#!/usr/bin/env bash
# The Kyverno stack, end to end (scripts/stack-test.sh): our admission
# controller, our kyvernopre (its init container) and our background, cleanup
# and reports controllers, together, installed from upstream's chart the way
# each image's own smoke test installs it, in a namespace that enforces
# restricted pod security. Each image's smoke test runs it next to
# upstream's builds of the other four; this runs ours with each other.
#
# Then the five functional tests, against our five images:
#   kyverno: a Deny NamespacedValidatingPolicy refuses a Pod without a
#     required label and admits one with it (control: under Audit the same
#     Pod is admitted);
#   kyvernopre: restarted, it reports an orphaned webhook configuration in a
#     Warning Event (control: with none, no Event);
#   background: a NamespacedGeneratingPolicy generates a ConfigMap from a
#     labelled one (control: an unlabelled one generates nothing);
#   cleanup: a NamespacedDeletingPolicy deletes, on its schedule, what it
#     names (control: a ConfigMap without its label stays);
#   reports: an Audit policy's results are recorded in PolicyReports, fail
#     and pass (the control).
set -euo pipefail

ROOT=${TEST_ROOT:?}
NS=stack-kyverno
export KYVERNO_ADMISSION_IMAGE=${TEST_IMAGE_KYVERNO:?}
export KYVERNO_INIT_IMAGE=${TEST_IMAGE_KYVERNOPRE:?}
export KYVERNO_BACKGROUND_IMAGE=${TEST_IMAGE_KYVERNO_BACKGROUND_CONTROLLER:?}
export KYVERNO_CLEANUP_IMAGE=${TEST_IMAGE_KYVERNO_CLEANUP_CONTROLLER:?}
export KYVERNO_REPORTS_IMAGE=${TEST_IMAGE_KYVERNO_REPORTS_CONTROLLER:?}

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest >/dev/null
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done

# deploy.sh checks that every container runs the image it was given: here,
# ours, each in its place.
TEST_NAMESPACE=$NS TEST_IMAGE=$KYVERNO_ADMISSION_IMAGE TEST_RUN_AS_USER=1000680000 KYVERNO_COMPONENT=admission \
  "$ROOT/images/kyverno/smoke/deploy.sh"
echo "ok   - Kyverno runs our admission controller, kyvernopre, background, cleanup and reports controllers, and nothing else"

for image in kyverno kyvernopre kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
  echo "--- functional test: $image"
  TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 "$ROOT/images/$image/functional/test.sh"
done
