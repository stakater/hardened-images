#!/usr/bin/env bats
# Functional test for provider-aws-s3 (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package.
#
# Proves the provider does its job, which is to manage S3 buckets from
# Kubernetes resources, without AWS. Nothing in this test reaches the
# internet; the provider's pod has no route there. Two endpoints run in this
# namespace, and a ProviderConfig points the provider at one of them
# (endpoint.url, path-style requests, no STS call: the provider's own
# settings for another endpoint):
#   - "moto-open", Moto (MOTO_IMAGE in test-pins.env), an AWS API emulator,
#     with its authentication off (Moto's default), serves S3 and S3 Control
#     to the ProviderConfig the provider does its job under. After it creates
#     a bucket, the provider reads the bucket's tags with S3 Control's
#     ListTagsForResource, at <account ID>.<endpoint>, whenever it knows an
#     account ID, and it always does: without an STS call it is
#     000000000000 (internal/clients/aws.go at v2.10.0; the Terraform
#     resource's tags.go at the fork commit go.mod pins, e5323c8b4a6e, and the
#     AWS SDK's S3 Control endpoint rules, read 2026-12-25). SeaweedFS has no
#     S3 Control, and named as the endpoint the call went to AWS and timed out
#     (SA-10808, PR #606's run 51811900792). So Moto's pod is named
#     000000000000 in the headless Service moto-open, and
#     000000000000.moto-open.<namespace>.svc is that pod. Moto serves S3
#     Control's tagging (moto/s3control/responses.py at 5.2.7) and sends a
#     /v20180820/ path to it whatever the host (moto_server/werkzeug_app.py);
#     S3_IGNORE_SUBDOMAIN_BUCKETNAME keeps it from reading "moto-open" as a
#     bucket name. Its authentication stays off because Moto 5.2.7 cannot
#     check the signature of a request with no body, which is every S3 GET
#     (SA-10847, images/provider-aws-route53/functional/test.bats);
#   - "seaweedfs", our own SeaweedFS (SEAWEEDFS_IMAGE in tools.env), checks
#     signatures, and is the endpoint of the control's ProviderConfig. Its
#     first call, CreateBucket, is refused, so it never reaches S3 Control.
# The cases:
#   - given a Bucket, the provider creates it: Moto lists the bucket, and the
#     Bucket is Synced and Ready;
#   - when the Bucket is deleted, the provider deletes the bucket.
# Controls: Moto starts empty each run and has no such bucket before the
# Bucket exists; and a Bucket under a ProviderConfig whose secret is wrong
# never becomes Ready, the provider says SeaweedFS refused it, and no bucket
# appears in either. The client that asks them is the AWS CLI (AWS_CLI_IMAGE),
# as in seaweedfs's own test.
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
  local image=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 endpoint of the control}
  local moto=${MOTO_IMAGE:?MOTO_IMAGE must be set (test-pins.env): the S3 and S3 Control endpoint the provider is tested against}
  export MOTO_PORT=5000
  export MOTO_URL="http://moto-open.$NS.svc:$MOTO_PORT"
  export SEAWEEDFS_URL="http://seaweedfs.$NS.svc:8333"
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

  # Moto, replaced each run so it starts empty: pod 000000000000 in the
  # headless Service moto-open (see the header), under restricted pod
  # security, without service links, as images/provider-aws-route53's.
  kubectl -n "$NS" delete pod moto-open --ignore-not-found --wait=true --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the moto-open pod of an earlier run was not gone within $((TIMEOUT * 2))s" >&2
    return 1
  }
  jq -n --arg image "$moto" --arg uid "$uid" --argjson port "$MOTO_PORT" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "moto-open", labels: { "stakater.com/functional": "moto-open" } },
      spec: {
        hostname: "000000000000", subdomain: "moto-open",
        automountServiceAccountToken: false, enableServiceLinks: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "moto", image: $image, args: [ "-p", ($port | tostring) ],
          env: [ { name: "MOTO_PORT", value: ($port | tostring) }, { name: "HOME", value: "/tmp" },
                 { name: "S3_IGNORE_SUBDOMAIN_BUCKETNAME", value: "true" } ],
          ports: [ { containerPort: $port } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { tcpSocket: { port: $port }, periodSeconds: 2 },
          volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ]
        } ],
        volumes: [ { name: "tmp", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "moto-open" },
      spec: { clusterIP: "None", selector: { "stakater.com/functional": "moto-open" }, ports: [ { port: $port } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready pod/moto-open --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the Moto the provider is tested against did not start within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs moto-open --tail=20 >&2 || true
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
  kubectl -n "$NS" delete pod s3-client moto-open --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# buckets [endpoint URL, default Moto's]: the bucket names it has, one per
# line, asked with the right credentials (Moto takes any). Fails if it does
# not answer.
buckets() {
  kubectl -n "$NS" exec s3-client -- env AWS_ACCESS_KEY_ID="$KEY" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "${1:-$MOTO_URL}" --cli-connect-timeout 5 --cli-read-timeout 30 \
    s3api list-buckets --query 'Buckets[].Name' --output text </dev/null | tr '\t' '\n'
}
# bucket_absent <bucket> [endpoint URL, default Moto's]: it answers, and does
# not have the bucket named.
bucket_absent() {
  local b
  b=$(buckets "${2:-}") || return 1
  ! grep -qx "$1" <<<"$b"
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.message // .reason // "")"'
}

@test "control: Moto and SeaweedFS answer, and have no bucket named made-by-provider-<run> yet" {
  # Not refute_line: a fresh SeaweedFS lists no bucket, and bats-assert's
  # refute_line fails on empty output under set -u ("lines: parameter not
  # set", SA-10808). bucket_absent asks the same and fails if SeaweedFS does
  # not answer.
  run bucket_absent "$BUCKET"
  assert_success
  run bucket_absent "$BUCKET" "$SEAWEEDFS_URL"
  assert_success
}

@test "control: a Bucket under a ProviderConfig with a wrong secret never becomes Ready; SeaweedFS refused it; no bucket appears" {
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

  # Two ProviderConfigs with the same settings and the same access key; the
  # secret and the endpoint differ: Moto for S3 and S3 Control, SeaweedFS for
  # the control (see the header). The secret is in the AWS shared credentials
  # format the provider reads.
  jq -n --arg ns "$NS" --arg key "$KEY" --arg secret "$SECRET" --arg moto "$MOTO_URL" --arg seaweedfs "$SEAWEEDFS_URL" '
    def creds($s): "[default]\naws_access_key_id = \($key)\naws_secret_access_key = \($s)\n";
    def pc($name; $url; $services): { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: {
        credentials: { source: "Secret", secretRef: { name: ("functional-" + $name), namespace: $ns, key: "credentials" } },
        endpoint: { url: { type: "Static", static: $url },
                    services: $services, hostnameImmutable: true },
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
      pc("functional"; $moto; [ "s3", "s3control" ]), pc("wrong-credentials"; $seaweedfs; [ "s3" ])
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
  run bucket_absent "$REFUSED" "$SEAWEEDFS_URL"
  assert_success
  run bucket_absent "$REFUSED"
  assert_success
}

@test "the provider created the bucket: Moto lists made-by-provider-<run>; the Bucket is Synced and Ready" {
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

@test "deleting the Bucket deleted the bucket in Moto" {
  kubectl -n "$NS" delete "$RESOURCE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" bucket_absent "$BUCKET" ||
    fail "Moto still has the bucket (or does not answer) ${TIMEOUT}s after its Bucket was deleted"
}
