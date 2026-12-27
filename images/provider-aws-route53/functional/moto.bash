# shellcheck shell=bash
# A local AWS API for a functional test of a provider-upjet-aws member: Moto's
# server (MOTO_IMAGE in test-pins.env, Apache-2.0), in the test's namespace, with
# its IAM authentication on, and an AWS CLI client pod (AWS_CLI_IMAGE) to ask
# it what exists. Nothing here reaches AWS or the internet.
#
# Written for provider-aws-ec2 (SA-10342) so that the other members (iam, kms,
# organizations, route53: SA-10343..SA-10346) can use it as it is: copy this
# file next to their test.bats, as their directory is a copy of this one, and
# name MOTO_IMAGE in their image.yaml. In a test.bats:
#
#   setup_file(): source scripts/functional-lib.sh and this file, then moto_start
#   setup():      source both again (bats runs each case in its own shell),
#                 then moto_aws <service> <operation> ... in the cases
#   teardown_file(): moto_stop
#
# moto_start exports MOTO_URL (the endpoint to give the ProviderConfig),
# MOTO_KEY and MOTO_SECRET (an access key Moto made, allowed everything), and
# moto_credentials <secret> prints the AWS shared credentials file the
# provider reads (its secret, or a wrong one for a control).
#
# How authentication is on: Moto checks every request's signature against the
# access keys its own IAM holds, once it has served INITIAL_NO_AUTH_ACTION_COUNT
# requests without (Moto's documented IAM-based access control). The count is
# 3, exactly the three IAM calls moto_start makes to create a user, give it a
# policy allowing everything, and make its access key. After them, a request
# signed with a wrong secret or an unknown key is refused: AuthFailure (401)
# from EC2, InvalidClientTokenId or SignatureDoesNotMatch (403) from the
# others. Tried on 2026-12-24 with Moto 5.2.7 and Terraform's AWS provider
# v6.75.0 (a VPC and a SecurityGroup created, read and deleted; a wrong secret
# refused with AuthFailure). The readiness probe is a TCP one, so it makes no
# request that could count.
#
# Moto keeps everything in memory, so moto_start replaces its pod every run:
# a second run on the same namespace starts from an empty Moto, with the
# count at 3 again.
#
# Uses TEST_NAMESPACE, TEST_TIMEOUT, TEST_RUN_AS_USER, MOTO_IMAGE,
# AWS_CLI_IMAGE, and client_pod from scripts/functional-lib.sh. Only kubectl,
# jq, and the namespace.

MOTO_PORT=5000

# moto_aws <aws CLI arguments...>: the AWS CLI against Moto, from the client
# pod, signed with MOTO_KEY and MOTO_SECRET (or AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY given in the environment). Bounded by a deadline in
# the pod (timeout) and by the CLI's own connect and read timeouts.
moto_aws() {
  kubectl -n "${TEST_NAMESPACE:?}" exec moto-client -- timeout 60 env \
    AWS_ACCESS_KEY_ID="${MOTO_AWS_KEY:-${MOTO_KEY:-unused}}" AWS_SECRET_ACCESS_KEY="${MOTO_AWS_SECRET:-${MOTO_SECRET:-unused}}" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "http://moto.${TEST_NAMESPACE}.svc:${MOTO_PORT}" --cli-connect-timeout 5 --cli-read-timeout 30 \
    "$@" </dev/null
}

# moto_credentials <secret>: the AWS shared credentials file for MOTO_KEY with
# that secret.
moto_credentials() {
  printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "${MOTO_KEY:?}" "$1"
}

moto_start() {
  local ns=${TEST_NAMESPACE:?TEST_NAMESPACE must be set} timeout=${TEST_TIMEOUT:-90}
  local image=${MOTO_IMAGE:?MOTO_IMAGE must be set (tools.env): the AWS API the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-} out
  # A fresh Moto each run (see above): wait until the last run's is gone.
  kubectl -n "$ns" delete pod moto --ignore-not-found --wait=true --timeout="$((timeout * 2))s" >/dev/null 2>&1 || {
    echo "the Moto pod of an earlier run was not gone within $((timeout * 2))s" >&2
    return 1
  }
  # Under restricted pod security, like the pod under test. Moto writes
  # nothing but /tmp; HOME is there too, for an arbitrary UID with no home.
  jq -n --arg image "$image" --arg uid "$uid" --argjson port "$MOTO_PORT" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "moto", labels: { "stakater.com/functional": "moto" } },
      spec: {
        # No service links: the Service "moto" would put MOTO_PORT=tcp://<IP>:<port>
        # in the environment, which Moto reads as its port and dies on (CI, 2026-12-24).
        automountServiceAccountToken: false, enableServiceLinks: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "moto", image: $image, args: [ "-p", ($port | tostring) ],
          env: [ { name: "INITIAL_NO_AUTH_ACTION_COUNT", value: "3" }, { name: "MOTO_PORT", value: ($port | tostring) },
                 { name: "HOME", value: "/tmp" } ],
          ports: [ { containerPort: $port } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { tcpSocket: { port: $port }, periodSeconds: 2 },
          volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ]
        } ],
        volumes: [ { name: "tmp", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "moto" },
      spec: { selector: { "stakater.com/functional": "moto" }, ports: [ { port: $port } ] } }
  ] }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  kubectl -n "$ns" wait --for=condition=Ready pod/moto --timeout="$((timeout * 2))s" >/dev/null 2>&1 || {
    echo "the Moto the provider is tested against did not start within $((timeout * 2))s" >&2
    kubectl -n "$ns" logs moto --tail=20 >&2 || true
    return 1
  }
  client_pod "$ns" moto-client "$uid" "${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}" || {
    echo "the AWS CLI client pod did not start" >&2
    return 1
  }
  # The three requests Moto serves without authentication.
  if ! moto_aws iam create-user --user-name functional-test >/dev/null ||
    ! moto_aws iam put-user-policy --user-name functional-test --policy-name everything \
      --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"*","Resource":"*"}]}' >/dev/null ||
    ! out=$(moto_aws iam create-access-key --user-name functional-test --output json); then
    echo "could not make an access key in Moto" >&2
    return 1
  fi
  if ! MOTO_KEY=$(jq -er .AccessKey.AccessKeyId <<<"$out") || ! MOTO_SECRET=$(jq -er .AccessKey.SecretAccessKey <<<"$out"); then
    echo "Moto's answer had no access key" >&2
    return 1
  fi
  export MOTO_KEY MOTO_SECRET MOTO_URL="http://moto.${ns}.svc:${MOTO_PORT}"
  # Authentication is on now: a wrong secret is refused, the right one is not.
  if MOTO_AWS_SECRET=not-the-secret moto_aws sts get-caller-identity >/dev/null 2>&1; then
    echo "Moto accepted a wrong secret: its authentication is not on, so the control would prove nothing" >&2
    return 1
  fi
  moto_aws sts get-caller-identity >/dev/null || {
    echo "Moto refused the access key it made" >&2
    return 1
  }
}

# moto_stop: what moto_start made, without waiting.
moto_stop() {
  kubectl -n "${TEST_NAMESPACE:?}" delete pod moto-client --wait=false >/dev/null 2>&1 || true
}
