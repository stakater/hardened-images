#!/usr/bin/env bats
# Functional test for the NetBird dashboard (ADR-010, story J.1), in bats.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the image is up as pod "smoke" (TEST_POD).
#
# The dashboard's job is to serve the web app with the configuration given in
# its environment: upstream's start-up script writes it into the files the
# browser loads. So each run starts a pod of its own, a copy of the smoke pod
# (same restrictions, same no-internet init container, /tmp an emptyDir) from
# TEST_IMAGE, with a management URL and an identity provider unique to the
# run, and checks:
#   - it serves the dashboard's page;
#   - OidcTrustedDomains.js, which the app uses to decide where it may send
#     its access token, names this run's management URL;
#   - the JavaScript the page loads carries this run's identity provider and
#     management URL, and no unreplaced placeholder;
#   - control: the smoke pod, same image, started with other values, serves
#     its own and not this run's. So the values come from the environment,
#     not from the image.
# Not covered: logging in. That needs a browser, the management server and an
# identity provider (the NetBird stack test, roadmap backlog). All requests go
# through the API server's pod proxy (GET only), so kubectl is the only tool.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export SMOKE=${TEST_POD:-smoke}
  RUN="$(date +%s)$RANDOM"
  export POD="dashboard-$RUN"
  export MGMT="https://management-$RUN.invalid"
  export IDP="https://idp-$RUN.invalid/oauth2"
  kubectl -n "$NS" get pod "$SMOKE" -o json | jq --arg name "$POD" --arg image "${TEST_IMAGE:?TEST_IMAGE must be set}" \
    --arg mgmt "$MGMT" --arg idp "$IDP" '{
    apiVersion, kind,
    metadata: { name: $name, labels: (.metadata.labels | del(."stakater.com/smoke-test")) },
    spec: (.spec | del(.nodeName, .serviceAccount, .serviceAccountName, .tolerations, .priority, .preemptionPolicy,
      .schedulerName, .dnsPolicy, .enableServiceLinks)
      | .containers |= map(.image = $image
        | .env |= map(if .name == "NETBIRD_MGMT_API_ENDPOINT" then .value = $mgmt
                      elif .name == "AUTH_AUTHORITY" then .value = $idp else . end))) }' |
    kubectl -n "$NS" apply -f - >/dev/null || {
    echo "could not start a dashboard pod for this run" >&2
    return 1
  }
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    kubectl -n "$NS" logs "$POD" --tail=15 >&2 || true
    echo "this run's dashboard pod did not become Ready" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

get() { # get <pod> <path>
  kubectl get --raw "/api/v1/namespaces/$NS/pods/$1:8080/proxy$2"
}
# Every script the page loads, concatenated.
page_scripts() { # page_scripts <pod>
  local page src
  page=$(get "$1" /) || return 1
  # The API server's proxy rewrites the page's links to go through itself
  # (seen on kind, 2026-12-04); take the site's own path back out.
  for src in $(grep -oE 'src="/[^"]+\.js"' <<<"$page" | sed -E 's/^src="//; s/"$//; s|^/api/v1/namespaces/[^/]+/pods/[^/]+/proxy/|/|' | sort -u); do
    get "$1" "$src" || {
      echo "could not get $src" >&2
      return 1
    }
  done
}

@test "it serves the dashboard's page" {
  run get "$POD" /
  assert_success
  assert_output --partial '<html'
  assert_output --partial 'NetBird Dashboard'
  assert_output --partial '/_next/static/'
}

@test "OidcTrustedDomains.js names the management URL from the environment" {
  run get "$POD" /OidcTrustedDomains.js
  assert_success
  assert_output --partial "\"$MGMT\""
  refute_output --partial "\$NETBIRD_MGMT_API_ENDPOINT"
}

@test "the JavaScript the page loads carries the identity provider and management URL from the environment" {
  run page_scripts "$POD"
  assert_success
  assert_output --partial "$IDP"
  assert_output --partial "$MGMT"
  refute_output --partial "\$AUTH_AUTHORITY"
  refute_output --partial "\$NETBIRD_MGMT_API_ENDPOINT"
}

# Control: the same image started with other values serves those, not this
# run's. Without it, a value baked into the image would pass the cases above.
@test "control: the smoke pod, started with other values, serves its own and not this run's" {
  run get "$SMOKE" /OidcTrustedDomains.js
  assert_success
  refute_output --partial "$MGMT"
  run page_scripts "$SMOKE"
  assert_success
  refute_output --partial "$IDP"
  assert_output --partial 'https://idp.smoke.invalid/oauth2'
}
