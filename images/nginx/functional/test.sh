#!/usr/bin/env bash
# Functional test for nginx (ADR-010). Run by scripts/smoke-test.sh once the
# image is up as pod "smoke" with its own configuration.
#
# Proves its main jobs, from a client pod in the same namespace:
#   - as it comes, it serves its welcome page on 8080;
#   - with a site of our own (the page from a ConfigMap, the configuration
#     from a fixture, as a product deploys it), it serves the page, answers a
#     redirect and a header the configuration sets, and proxies to a backend;
#   - a changed configuration takes effect on "nginx -s reload", and not
#     before (the control: writing the file alone changes nothing);
#   - control: a path that is not there is 404.
# The site's pod runs under restricted pod security with a read-only root
# filesystem: /tmp and conf.d are volumes. It is made again on every run, from
# TEST_IMAGE, so a second run and the mutation run start from scratch.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SITE=nginx-site
CLIENT=nginx-client
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

failures=0
ok() { echo "ok   - $*"; }
fail() {
  failures=$((failures + 1))
  echo "FAIL - $*"
}
stop() { # a failure the rest cannot run without
  fail "$*"
  exit 1
}

kubectl -n "$NS" delete pod "$SITE" --ignore-not-found --wait=true --timeout=90s >/dev/null
client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" || stop "the client pod did not start"
curl_() { kubectl -n "$NS" exec "$CLIENT" -c client -- curl -s -m 10 "$@"; }
status() { curl_ -o /dev/null -w '%{http_code}' "$@" || echo "no answer"; }
header() { # <url> <header name>: its value, or nothing
  { curl_ -D - -o /dev/null "$1" || true; } | tr -d '\r' | awk -v h="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" \
    'BEGIN { FS = ": " } tolower($1) == h { print $2 }'
}

# 1. The image as it comes.
SMOKE_IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
[ -n "$SMOKE_IP" ] || stop "pod $POD has no IP"
if body=$(curl_ -f "http://$SMOKE_IP:8080/") && grep -q "Welcome to nginx!" <<<"$body"; then
  ok "as it comes, it serves its welcome page on 8080"
else
  fail "as it comes, it does not serve its welcome page on 8080"
fi

# 2. A site of our own.
site_conf() { # <value of the X-Functional header>
  cat <<EOF
server {
    listen       8080;
    server_name  _;
    root         /usr/share/nginx/html;

    location / {
        index  index.html;
    }
    location = /old {
        return 301 /new.html;
    }
    location = /headers {
        add_header X-Functional "$1" always;
        return 200 "headers\n";
    }
    location /proxy/ {
        proxy_pass http://127.0.0.1:8080/;
    }
}
EOF
}
PAGE="<html><body>Served by the factory's functional test</body></html>"
jq -n --arg conf "$(site_conf one)" --arg page "$PAGE" '{
  apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "nginx-site-conf" }, data: { "default.conf": $conf } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "nginx-site-html" }, data: { "index.html": $page } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null

init_list='[]'
[ -z "${TEST_NO_INTERNET_INIT:-}" ] || init_list="[$TEST_NO_INTERNET_INIT]"
jq -n --arg site "$SITE" --arg image "$IMAGE" --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
  | {
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $site, labels: { "stakater.com/functional": "nginx", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
    volumes: [
      { name: "conf", emptyDir: {} },
      { name: "tmp", emptyDir: {} },
      { name: "site-conf", configMap: { name: "nginx-site-conf" } },
      { name: "html", configMap: { name: "nginx-site-html" } }
    ],
    # The configuration goes to a writable conf.d, so the test can change it
    # and reload; the page is the ConfigMap itself.
    initContainers: ($init + [ {
      name: "conf", image: $image, imagePullPolicy: "IfNotPresent",
      command: [ "cp", "/site-conf/default.conf", "/etc/nginx/conf.d/default.conf" ],
      volumeMounts: [ { name: "conf", mountPath: "/etc/nginx/conf.d" }, { name: "site-conf", mountPath: "/site-conf" } ],
      securityContext: $restricted
    } ]),
    containers: [ {
      name: "nginx", image: $image, imagePullPolicy: "IfNotPresent",
      ports: [ { containerPort: 8080 } ],
      volumeMounts: [
        { name: "conf", mountPath: "/etc/nginx/conf.d" },
        { name: "tmp", mountPath: "/tmp" },
        { name: "html", mountPath: "/usr/share/nginx/html" }
      ],
      securityContext: $restricted,
      readinessProbe: { httpGet: { path: "/", port: 8080 }, periodSeconds: 2, failureThreshold: 60 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null
if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$SITE" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  kubectl -n "$NS" logs "$SITE" --all-containers --tail=20 >&2 || true
  stop "with a site of our own, nginx did not become Ready"
fi
BASE="http://$(kubectl -n "$NS" get pod "$SITE" -o jsonpath='{.status.podIP}'):8080"

body=$(curl_ "$BASE/" || true)
if [ "$(status "$BASE/")" = 200 ] && grep -qF "Served by the factory's functional test" <<<"$body"; then
  ok "serves the page from the ConfigMap (200, its content)"
else
  fail "does not serve the page from the ConfigMap: $(printf '%s' "$body" | head -c 200)"
fi

code=$(status "$BASE/old")
location=$(header "$BASE/old" Location)
if [ "$code" = 301 ] && [[ "$location" == */new.html ]]; then
  ok "a configured redirect answers 301 to /new.html"
else
  fail "the configured redirect answered $code, Location '$location' (want 301 to /new.html)"
fi

value=$(header "$BASE/headers" X-Functional)
if [ "$value" = one ]; then
  ok "a configured header is sent (X-Functional: one)"
else
  fail "the configured header is not sent (X-Functional: '$value', want 'one')"
fi

body=$(curl_ "$BASE/proxy/" || true)
if grep -qF "Served by the factory's functional test" <<<"$body"; then
  ok "proxies to a backend (/proxy/ answers with the backend's page)"
else
  fail "does not proxy to a backend: /proxy/ answered $(printf '%s' "$body" | head -c 200)"
fi

code=$(status "$BASE/no-such-page")
if [ "$code" = 404 ]; then
  ok "control: a path that is not there is 404"
else
  fail "control: a path that is not there answered $code, not 404"
fi

# 3. Reload. The new configuration is written first: until nginx reloads, the
# old one still answers.
if site_conf two | kubectl -n "$NS" exec -i "$SITE" -c nginx -- sh -c 'cat >/etc/nginx/conf.d/default.conf'; then
  value=$(header "$BASE/headers" X-Functional)
  if [ "$value" = one ]; then
    ok "control: a changed configuration file alone changes nothing (X-Functional: one)"
  else
    fail "control: the header changed to '$value' before any reload"
  fi
  reloaded() { [ "$(header "$BASE/headers" X-Functional)" = two ]; }
  if ! kubectl -n "$NS" exec "$SITE" -c nginx -- nginx -s reload; then
    fail "nginx -s reload failed"
  elif eventually 30 reloaded; then
    ok "nginx -s reload takes the changed configuration (X-Functional: two)"
  else
    fail "after nginx -s reload, X-Functional is '$(header "$BASE/headers" X-Functional)', not 'two'"
  fi
else
  fail "could not write the changed configuration into the pod"
fi

kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
[ "$failures" -eq 0 ]
