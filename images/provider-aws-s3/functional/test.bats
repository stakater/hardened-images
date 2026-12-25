#!/usr/bin/env bats
# Functional test for provider-aws-s3 (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package.
#
# Proves the provider does its job, which is to manage S3 buckets from
# Kubernetes resources, without AWS: our own SeaweedFS (SEAWEEDFS_IMAGE in
# tools.env) runs in this namespace and serves S3, and a ProviderConfig points
# the provider at it (endpoint.url, path-style requests, no STS call: the
# provider's own settings for an S3-compatible endpoint). Nothing in this test
# reaches the internet; the provider's pod has no route there.
#   - given a Bucket, the provider creates it: SeaweedFS lists the bucket, and
#     the Bucket is Synced and Ready;
#   - when the Bucket is deleted, the provider deletes the bucket.
# Controls: SeaweedFS has no such bucket before the Bucket exists; and a
# Bucket under a ProviderConfig whose secret is wrong never becomes Ready, the
# provider says the endpoint refused it, and no bucket appears.
# The client that asks SeaweedFS is the AWS CLI (AWS_CLI_IMAGE), as in
# seaweedfs's own test.
#
# The ProviderConfig kinds come from the provider's dependency,
# provider-family-aws: the test needs it installed (it waits for its CRDs).
# The access key and secret are made up for this test. Each run uses its own
# bucket names, so a second run on the same namespace passes.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export KEY=functional-test
  export SECRET=functional-test-only-secret
  local run
  run="$(date +%s)-$RANDOM"
  export BUCKET="made-by-provider-$run"
  export REFUSED="wrong-credentials-$run"
  export RESOURCE=buckets.s3.aws.m.upbound.io/functional
  export CONTROL=buckets.s3.aws.m.upbound.io/wrong-credentials
  local image=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 endpoint the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-}

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-s3 -o name 2>/dev/null | grep -q . || {
    echo "no provider-aws-s3 pod in namespace $NS" >&2
    return 1
  }

  # The S3 endpoint: weed mini, one pod and a Service, under restricted pod
  # security, its data and /tmp on empty volumes (images/seaweedfs/image.yaml).
  # A fixture, not the image under test.
  jq -n --arg image "$image" --arg uid "$uid" --arg key "$KEY" --arg secret "$SECRET" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "seaweedfs", labels: { "stakater.com/functional": "seaweedfs" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "seaweedfs", image: $image, args: [ "mini", "-dir=/data" ],
          env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret } ],
          ports: [ { containerPort: 8333 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/healthz", port: 8333 }, periodSeconds: 2 },
          volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ]
        } ],
        volumes: [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "seaweedfs" },
      spec: { selector: { "stakater.com/functional": "seaweedfs" }, ports: [ { port: 8333 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/seaweedfs --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the SeaweedFS the provider is tested against did not start within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs seaweedfs --tail=20 >&2 || true
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" s3-client "$uid" "${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}" || {
    echo "the AWS CLI client pod did not start" >&2
    return 1
  }
}

teardown_file() {
  # The control's Bucket made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint.
  kubectl -n "$NS" delete "$CONTROL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod s3-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# buckets: the bucket names SeaweedFS has, one per line, asked with the right
# credentials. Fails if SeaweedFS does not answer.
buckets() {
  kubectl -n "$NS" exec s3-client -- env AWS_ACCESS_KEY_ID="$KEY" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "http://seaweedfs.$NS.svc:8333" --cli-connect-timeout 5 --cli-read-timeout 30 \
    s3api list-buckets --query 'Buckets[].Name' --output text </dev/null | tr '\t' '\n'
}
# SeaweedFS answers, and does not have the bucket named.
bucket_absent() {
  local b
  b=$(buckets) || return 1
  ! grep -qx "$1" <<<"$b"
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.message // .reason // "")"'
}

@test "control: SeaweedFS answers, and has no bucket named made-by-provider-<run> yet" {
  # Not refute_line: a fresh SeaweedFS lists no bucket, and bats-assert's
  # refute_line fails on empty output under set -u ("lines: parameter not
  # set", SA-10808). bucket_absent asks the same and fails if SeaweedFS does
  # not answer.
  run bucket_absent "$BUCKET"
  assert_success
}

@test "control: a Bucket under a ProviderConfig with a wrong secret never becomes Ready; the endpoint refused it; no bucket appears" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in buckets.s3.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] ||
        fail "the kind $crd was not available within $((TIMEOUT * 3))s (providerconfigs.aws.m.upbound.io comes with the dependency provider-family-aws)"
      sleep 3
    done
  done

  # Two ProviderConfigs for the same endpoint, the same settings and the same
  # access key; only the secret differs. The secret is in the AWS shared
  # credentials format the provider reads.
  jq -n --arg ns "$NS" --arg key "$KEY" --arg secret "$SECRET" '
    def creds($s): "[default]\naws_access_key_id = \($key)\naws_secret_access_key = \($s)\n";
    def pc($name): { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: {
        credentials: { source: "Secret", secretRef: { name: ("functional-" + $name), namespace: $ns, key: "credentials" } },
        endpoint: { url: { type: "Static", static: ("http://seaweedfs." + $ns + ".svc:8333") },
                    services: [ "s3" ], hostnameImmutable: true },
        s3_use_path_style: true,
        skip_credentials_validation: true,
        skip_requesting_account_id: true,
        skip_metadata_api_check: true,
        skip_region_validation: true } };
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-functional", namespace: $ns },
        stringData: { credentials: creds($secret) } },
      { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-wrong-credentials", namespace: $ns },
        stringData: { credentials: creds("not-the-secret") } },
      pc("functional"), pc("wrong-credentials")
    ] }' | kubectl apply -f - >/dev/null

  jq -n --arg ns "$NS" --arg bucket "$REFUSED" '
    { apiVersion: "s3.aws.m.upbound.io/v1beta1", kind: "Bucket",
      metadata: { name: "wrong-credentials", namespace: $ns, annotations: { "crossplane.io/external-name": $bucket } },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1" } } }' | kubectl apply -f - >/dev/null

  # The provider reports it: Synced False, with the endpoint's refusal. A
  # stand-in reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-s3 --tail=15 >&2 || true
    fail "the provider did not report the Bucket under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(403|Forbidden|SignatureDoesNotMatch|InvalidAccessKeyId|AccessDenied)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run bucket_absent "$REFUSED"
  assert_success
}

@test "the provider created the bucket: SeaweedFS lists made-by-provider-<run>; the Bucket is Synced and Ready" {
  jq -n --arg ns "$NS" --arg bucket "$BUCKET" '
    { apiVersion: "s3.aws.m.upbound.io/v1beta1", kind: "Bucket",
      metadata: { name: "functional", namespace: $ns, annotations: { "crossplane.io/external-name": $bucket } },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", forceDestroy: true } } }' | kubectl apply -f - >/dev/null

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$RESOURCE" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      kubectl -n "$NS" get "$RESOURCE" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-s3 --tail=15 >&2 || true
      fail "the Bucket did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run buckets
  assert_success
  assert_line "$BUCKET"
}

@test "deleting the Bucket deleted the bucket in SeaweedFS" {
  kubectl -n "$NS" delete "$RESOURCE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" bucket_absent "$BUCKET" ||
    fail "SeaweedFS still has the bucket (or does not answer) ${TIMEOUT}s after its Bucket was deleted"
}
