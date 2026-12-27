#!/usr/bin/env bats
# Functional test for sealed-secrets (ADR-010), in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the controller (the image under test) runs as TEST_POD in the test
# namespace, under restricted pod security and with no route to the internet,
# watching only that namespace (smoke.args), with upstream's CRD and the
# namespaced access of upstream's chart (smoke/).
#
# What the controller is for, each proven by its effect:
#   - it makes its sealing key, a Secret in its own namespace, and serves that
#     key's certificate on /v1/cert.pem;
#   - a Secret sealed against that certificate (with kubeseal, upstream's
#     client of the same release, KUBESEAL_IMAGE in test-pins.env, run as a
#     pod in the namespace: a test fixture, never shipped) and applied as a
#     SealedSecret is unsealed into a Secret with the value sealed.
# Control: a SealedSecret sealed for another namespace (strict scope binds
# the ciphertext to namespace and name) is refused: its status says it could
# not be decrypted, and no Secret is made.
# The do-nothing stand-in serves no certificate, so it fails the first case.
# Every run uses names of its own, so it can run again in the same namespace
# (scripts/smoke-test.sh does, T.2, SA-9845).
# bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:?TEST_POD must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export KUBESEAL=${KUBESEAL_IMAGE:?KUBESEAL_IMAGE must be set (test-pins.env)}
  RUN=$(date +%s)$RANDOM
  export RUN
}

teardown_file() {
  kubectl -n "$NS" delete sealedsecrets.bitnami.com "good-$RUN" "other-ns-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod,configmap -l "sealed-secrets-test=$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# cert_from_controller: the certificate the controller serves on /v1/cert.pem,
# through the API server's proxy to its pod (kubectl only).
cert_from_controller() {
  kubectl get --raw "/api/v1/namespaces/$NS/pods/$POD:8080/proxy/v1/cert.pem"
}

# seal <namespace> <name> <value>: the value sealed, with strict scope, for a
# Secret <name> in <namespace>, by kubeseal in a pod of the test namespace
# that fetches the certificate from the controller's own endpoint. Prints the
# ciphertext (kubeseal --raw).
seal() {
  local ns=$1 name=$2 value=$3 ip pod
  pod=seal-$name
  ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}') || return 1
  [ -n "$ip" ] || return 1
  kubectl -n "$NS" create configmap "$pod" --from-literal=value="$value" >/dev/null || return 1
  kubectl -n "$NS" label configmap "$pod" "sealed-secrets-test=$RUN" >/dev/null || return 1
  jq -n --arg pod "$pod" --arg image "$KUBESEAL" --arg run "$RUN" --arg ip "$ip" --arg ns "$ns" --arg name "$name" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "sealed-secrets-test": $run } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } },
      containers: [ {
        name: "kubeseal", image: $image,
        args: [ "--cert", ("http://" + $ip + ":8080/v1/cert.pem"), "--raw", "--scope", "strict",
          "--namespace", $ns, "--name", $name, "--from-file=/in/value" ],
        volumeMounts: [ { name: "in", mountPath: "/in", readOnly: true } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } ],
      volumes: [ { name: "in", configMap: { name: $pod } } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "kubeseal did not succeed:" >&2
    kubectl -n "$NS" logs "$pod" >&2 || true
    return 1
  }
  kubectl -n "$NS" logs "$pod" | tail -n 1
}

# wait_for_secret <name>: until the Secret exists, at most TEST_TIMEOUT.
wait_for_secret() {
  local deadline=$(($(date +%s) + TIMEOUT))
  until kubectl -n "$NS" get secret "$1" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "no Secret $1 after ${TIMEOUT}s; the SealedSecret's status:"
      kubectl -n "$NS" get sealedsecrets.bitnami.com "$1" -o jsonpath='{.status}' || true
      return 1
    fi
    sleep 2
  done
}

# synced_false <name>: until the SealedSecret's Synced condition is False, at
# most TEST_TIMEOUT; prints the condition's message.
synced_false() {
  local deadline=$(($(date +%s) + TIMEOUT)) cond
  while :; do
    cond=$(kubectl -n "$NS" get sealedsecrets.bitnami.com "$1" -o json 2>/dev/null |
      jq -c '[(.status.conditions // [])[] | select(.type == "Synced")][0] // empty') || true
    if [ -n "$cond" ] && [ "$(jq -r .status <<<"$cond")" = False ]; then
      jq -r '.message // ""' <<<"$cond"
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "the SealedSecret $1 has no Synced=False condition after ${TIMEOUT}s: ${cond:-none}"
      return 1
    fi
    sleep 2
  done
}

# apply_sealed <name> <ciphertext>: a SealedSecret <name> in the test namespace.
apply_sealed() {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: $1
spec:
  encryptedData:
    value: $2
  template:
    metadata:
      name: $1
YAML
}

@test "the controller makes its sealing key in its namespace and serves its certificate" {
  run kubectl -n "$NS" get secrets -l sealedsecrets.bitnami.com/sealed-secrets-key=active -o json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.items | length >= 1'
  echo "$output" | jq -e '.items[0].type == "kubernetes.io/tls"'
  keycerts=$(echo "$output" | jq -r '.items[].data["tls.crt"] | @base64d' | tr -d '\n')
  run cert_from_controller
  echo "$output" | head -n 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"BEGIN CERTIFICATE"* ]]
  # The certificate served is the one in one of the controller's own keys.
  served=$(printf '%s' "$output" | tr -d '\n')
  [[ "$keycerts" == *"$served"* ]]
}

@test "a Secret sealed against the controller's certificate is unsealed with its value" {
  value="sealed-$RUN"
  run seal "$NS" "good-$RUN" "$value"
  echo "$output"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  ciphertext=$output
  apply_sealed "good-$RUN" "$ciphertext"
  run wait_for_secret "good-$RUN"
  echo "$output"
  [ "$status" -eq 0 ]
  run kubectl -n "$NS" get secret "good-$RUN" -o json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e --arg v "$value" '.data.value | @base64d == $v'
  echo "$output" | jq -e --arg n "good-$RUN" '.metadata.ownerReferences[0] | .kind == "SealedSecret" and .name == $n'
}

@test "control: a SealedSecret sealed for another namespace makes no Secret" {
  run seal "other-$NS" "other-ns-$RUN" "never-$RUN"
  echo "$output"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  apply_sealed "other-ns-$RUN" "$output"
  # The controller reports it could not unseal it.
  run synced_false "other-ns-$RUN"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"decrypt"* ]]
  run kubectl -n "$NS" get secret "other-ns-$RUN"
  [ "$status" -ne 0 ]
}
