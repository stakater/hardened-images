#!/usr/bin/env bats
# Functional test for OpenBao's AWS KMS plugin (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job, which is to give OpenBao 2.7 a plugin it can
# seal with (seal "awskms", Jira SA-9920). Each case starts our OpenBao
# (OPENBAO_IMAGE in tools.env) as a pod under restricted pod security, as
# SCO's chart does: this image as an init container, with its own entrypoint
# and arguments, copies the plugin into /openbao/plugins, an emptyDir; OpenBao
# reads it as plugin_directory, with plugin "kms" "awskms" and an awskms seal.
#   - OpenBao starts the copied plugin, pinned by its sha256sum (as the chart
#     pins it), and the plugin's own AWS KMS code runs with the seal's
#     settings: OpenBao reports the plugin's "error fetching AWS KMS wrapping
#     key information" from the endpoint it was given. That error exists only
#     in the plugin: OpenBao 2.7 has no awskms of its own.
#   - Run twice into the same volume, as when the init container restarts in
#     its pod, the copy succeeds again over the earlier read-only copy, and
#     OpenBao starts it, still pinned by its sha256sum (SA-10000).
# Controls:
#   - without the init container, the same configuration finds no plugin;
#   - pinned to another sha256sum, OpenBao refuses to start the plugin.
#
# Not tested: sealing and unsealing with a real AWS KMS key. The test cluster
# has no route to the internet and no AWS account, so the seal's endpoint is a
# closed local port and every case ends with OpenBao exiting at its seal.
# Every pod carries a suffix unique to this run, so the test can run again in
# the same namespace (scripts/smoke-test.sh does, T.2, SA-9845).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export OPENBAO=${OPENBAO_IMAGE:?OPENBAO_IMAGE must be set (tools.env): the OpenBao the plugin is tested with}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=kms-aws-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# The OpenBao container writes its configuration and starts the server. SUM
# says what the plugin stanza pins: the sha256 of the copied binary, another
# one, or nothing. The seal's endpoint is a closed port on the pod itself.
# shellcheck disable=SC2016 # expanded inside the pod, not here
SCRIPT='pin=""
case "$SUM" in
  copied) pin="sha256sum = \"$(sha256sum /openbao/plugins/openbao-plugin-kms-aws | cut -d " " -f 1)\"" ;;
  other) pin="sha256sum = \"$(printf "%064d" 0)\"" ;;
esac
printf "%s\n" "storage \"inmem\" {}" \
  "listener \"tcp\" {" "  address = \"127.0.0.1:8200\"" "  tls_disable = true" "}" \
  "plugin_directory = \"/openbao/plugins\"" \
  "plugin \"kms\" \"awskms\" {" "  command = \"openbao-plugin-kms-aws\"" "  $pin" "}" \
  "seal \"awskms\" {" "  region = \"eu-west-1\"" "  access_key = \"functional-test\"" "  secret_key = \"functional-test\"" \
  "  kms_key_id = \"functional-test\"" "  endpoint = \"http://127.0.0.1:1\"" "}" >/tmp/config.hcl
exec /usr/bin/bao server -config=/tmp/config.hcl'

# server <case> <copy: yes|twice|no> <sum: copied|other|none>: run OpenBao
# with the plugin stanza, the plugin copied in by this image (once, twice into
# the same volume, or not), until it exits; print its output.
server() {
  local pod=kms-$1-$RUN copy=$2 sum=$3 deadline phase
  jq -n --arg pod "$pod" --arg run "$RUN" --arg image "$IMAGE" --arg openbao "$OPENBAO" --arg copy "$copy" \
    --arg sum "$sum" --arg script "$SCRIPT" --arg uid "${TEST_RUN_AS_USER:-}" '
    { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
    | {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": ("kms-aws-" + $run), "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "plugins", emptyDir: {} }, { name: "tmp", emptyDir: {} } ],
      initContainers: ([ "plugin", "plugin-again" ][: ({ no: 0, yes: 1, twice: 2 }[$copy]) ] | map({
        name: ., image: $image, imagePullPolicy: "IfNotPresent",
        volumeMounts: [ { name: "plugins", mountPath: "/openbao/plugins" } ],
        securityContext: $restricted
      })),
      containers: [ {
        name: "openbao", image: $openbao, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/sh", "-ec", $script ],
        env: [ { name: "SUM", value: $sum } ],
        volumeMounts: [ { name: "plugins", mountPath: "/openbao/plugins", readOnly: true },
                        { name: "tmp", mountPath: "/tmp" } ],
        securityContext: $restricted
      } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  deadline=$(($(date +%s) + TIMEOUT * 2))
  while :; do
    phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded | Failed) break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "OpenBao in pod $pod did not exit within $((TIMEOUT * 2))s (phase: ${phase:-none})"
      return 1
    }
    sleep 2
  done
  kubectl -n "$NS" logs "$pod" -c openbao 2>&1
}

@test "control: without the plugin copied in, OpenBao finds no awskms plugin to start" {
  run server none no none
  assert_output --partial 'Error configuring seal "awskms"'
  assert_output --partial '/openbao/plugins/openbao-plugin-kms-aws: no such file or directory'
  refute_output --partial 'error fetching AWS KMS wrapping key information'
}

@test "OpenBao starts the plugin this image copied, pinned by its sha256sum, and the plugin's AWS KMS code runs with the seal's settings" {
  run server copied yes copied
  assert_output --partial 'Error configuring seal "awskms"'
  assert_output --partial 'error fetching AWS KMS wrapping key information'
  assert_output --partial '127.0.0.1:1'
}

@test "run again into the same volume (an init container restart), the copy replaces the read-only one and OpenBao starts it, pinned by its sha256sum" {
  run server twice twice copied
  assert_output --partial 'error fetching AWS KMS wrapping key information'
  assert_output --partial '127.0.0.1:1'
}

@test "control: pinned to another sha256sum, OpenBao refuses to start the plugin" {
  run server pinned yes other
  assert_output --partial 'checksums did not match'
  refute_output --partial 'error fetching AWS KMS wrapping key information'
}
