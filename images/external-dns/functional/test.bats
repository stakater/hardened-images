#!/usr/bin/env bats
# Functional test for ExternalDNS (ADR-010), in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the pod is up, in the same namespace. The pod runs with the CoreDNS
# provider against the etcd of smoke/etcd.yaml, policy sync, TXT owner
# "smoke", domain filter smoke.test (image.yaml smoke.args). The records are
# read back from etcd with etcdctl, in the etcd pod.
#
# Proves it does its job, each by the record it leaves in the DNS backend:
#   - a Service with a hostname annotation gets an A record of its cluster IP;
#   - an Ingress gets an A record for its host, at the target its annotation
#     names, and a TXT record saying ExternalDNS owns it (owner "smoke");
#   - changing the Ingress's target changes the record;
#   - deleting the Service deletes its record.
# Control: an Ingress whose host is outside the domain filter, created before
# the one inside it, gets no record, though the sync that wrote the other saw
# it.
# Every object carries a suffix unique to this run, so it can run again in the
# same namespace (scripts/smoke-test.sh does, T.2, SA-9845) and each check
# reads this run's records, not the last run's.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
}

teardown_file() {
  kubectl -n "$NS" delete service "svc-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete ingress "ing-$RUN" "out-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# records <dns name>: the etcd values stored for that name, one per line. The
# CoreDNS provider keeps a name's records under /skydns/<labels reversed>/.
records() {
  local key
  key=/skydns/$(printf '%s' "$1" | tr '.' '\n' | sed '1!G;h;$!d' | paste -sd/ -)/
  kubectl -n "$NS" exec deploy/etcd -- etcdctl get --prefix --print-value-only "$key"
}
# The output is captured and handed to grep as a here-string, not through a
# pipe: with pipefail, grep -q closing a pipe early makes a match look like a
# failure.
has_record() { # has_record <dns name> <fixed string in the value>
  local out
  out=$(records "$1") || return 1
  grep -qF -- "$2" <<<"$out"
}
no_record() { # no_record <dns name>: etcd answers, and holds nothing for it
  local out
  out=$(records "$1") || return 1
  [ -z "$out" ]
}
ingress() { # ingress <name> <host> <target>
  # A class no controller serves, so OpenShift makes no Route of it; ExternalDNS,
  # started without --ingress-class, reads every Ingress.
  jq -n --arg name "$1" --arg host "$2" --arg target "$3" '{
    apiVersion: "networking.k8s.io/v1", kind: "Ingress",
    metadata: { name: $name, annotations: { "external-dns.kubernetes.io/target": $target } },
    spec: { ingressClassName: "external-dns-functional-none",
      rules: [ { host: $host, http: { paths: [ { path: "/", pathType: "Prefix",
        backend: { service: { name: "unused", port: { number: 80 } } } } ] } } ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null
}
explain() { # what to show when a record did not appear
  echo "--- records under /skydns/test/smoke/, and the ExternalDNS pod's last lines:" >&2
  kubectl -n "$NS" exec deploy/etcd -- etcdctl get --prefix /skydns/test/smoke/ >&2 || true
  kubectl -n "$NS" logs "${TEST_POD:-smoke}" --tail=10 >&2 || true
}

@test "a Service with a hostname annotation gets an A record of its cluster IP" {
  kubectl -n "$NS" create service clusterip "svc-$RUN" --tcp=80:8080 >/dev/null
  kubectl -n "$NS" annotate service "svc-$RUN" "external-dns.kubernetes.io/hostname=svc-$RUN.smoke.test" >/dev/null
  ip=$(kubectl -n "$NS" get service "svc-$RUN" -o jsonpath='{.spec.clusterIP}')
  [ -n "$ip" ] || fail "the Service has no cluster IP"
  eventually "$TIMEOUT" has_record "svc-$RUN.smoke.test" "\"host\":\"$ip\"" || {
    explain
    fail "no A record svc-$RUN.smoke.test -> $ip within ${TIMEOUT}s"
  }
}

@test "an Ingress gets an A record at its target and a TXT ownership record; one outside the domain filter gets none (control)" {
  ingress "out-$RUN" "out-$RUN.elsewhere.test" 192.0.2.99
  ingress "ing-$RUN" "ing-$RUN.smoke.test" 192.0.2.10
  eventually "$TIMEOUT" has_record "ing-$RUN.smoke.test" '"host":"192.0.2.10"' || {
    explain
    fail "no A record ing-$RUN.smoke.test -> 192.0.2.10 within ${TIMEOUT}s"
  }
  # The TXT registry's record for it (new format: "a-" for the A record).
  run has_record "a-ing-$RUN.smoke.test" 'heritage=external-dns,external-dns/owner=smoke'
  assert_success
  # The sync that wrote ing-* saw out-*, created first: nothing for it.
  run no_record "out-$RUN.elsewhere.test"
  assert_success
}

@test "changing the Ingress's target changes its record" {
  kubectl -n "$NS" annotate ingress "ing-$RUN" --overwrite external-dns.kubernetes.io/target=192.0.2.11 >/dev/null
  eventually "$TIMEOUT" has_record "ing-$RUN.smoke.test" '"host":"192.0.2.11"' || {
    explain
    fail "the record of ing-$RUN.smoke.test did not move to 192.0.2.11 within ${TIMEOUT}s"
  }
  run has_record "ing-$RUN.smoke.test" '"host":"192.0.2.10"'
  assert_failure
}

@test "deleting the Service deletes its record (policy sync)" {
  kubectl -n "$NS" delete service "svc-$RUN" >/dev/null
  eventually "$TIMEOUT" no_record "svc-$RUN.smoke.test" || {
    explain
    fail "the record of svc-$RUN.smoke.test is still there ${TIMEOUT}s after the Service was deleted"
  }
}
