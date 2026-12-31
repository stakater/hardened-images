#!/usr/bin/env bash
# Functional test of Harbor (ADR-010), shared by the five Harbor images (their
# own functional/test.sh runs this one) and by stacks/harbor. smoke/deploy.sh
# has installed Harbor from upstream's chart in TEST_NAMESPACE, against our
# PostgreSQL and Valkey; this checks that it does a registry's jobs, from pods
# in the namespace, with kubectl only:
#   1. the core's health API reports every part healthy (core, database,
#      job service, portal, Redis, registry, registry controller), and the
#      core reports the pinned version (/api/v2.0/systeminfo);
#   2. as admin: a private project is made (or is there from an earlier run);
#   3. an image is pushed to it with crane (CRANE_IMAGE, tools.env), through
#      the core's token service and registry API, then read back: its digest
#      by tag is the one pushed, and crane validate --remote pulls every blob
#      and checks it against its digest; Harbor's API lists the artifact;
#   4. the artifact is deleted, and a garbage collection the core schedules
#      runs in the job service to Success, and deletes its manifest and blobs
#      through the registry controller (its log says how many);
#   5. the portal serves Harbor's web interface and the API reference page;
#   3b. the exporter reports the pushed repository and the core up.
# Controls, which must be refused:
#   a. a push with a wrong password (401 from the token service);
#   b. an anonymous push to the private project.
# Exits 0 only if every case passes. Every name it makes is in the namespace
# and fixed, so a second run passes too.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"
load_image_pins "$ROOT/images/harbor-core"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
CRANE=${CRANE_IMAGE:?CRANE_IMAGE must be set (tools.env)}
UBI=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
# The test-only admin password smoke/deploy.sh gives the chart.
ADMIN=admin:stack-test-only-admin
CORE=http://harbor-core
REG=harbor-core:80
PROJECT=functional
REPO=$REG/$PROJECT/hello
WANT_VERSION=v2.16.0

failures=0
ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  failures=$((failures + 1))
}
finish() {
  kubectl -n "$NS" delete pod harbor-client harbor-push harbor-bad-password harbor-anonymous \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ "$failures" -gt 0 ]; then
    echo "harbor functional test: $failures case(s) failed" >&2
    exit 1
  fi
  echo "harbor functional test: all cases passed"
}
trap finish EXIT

# curl from the client pod: prints the body; -w adds the status on the last line.
api() { # <method> <path> [body]
  local method=$1 path=$2 body=${3:-}
  bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -sS --max-time 20 -u "$ADMIN" \
    -X "$method" -H 'Content-Type: application/json' ${body:+--data "$body"} \
    -w '\n%{http_code}' "$CORE$path"
}
status_of() { tail -n 1 <<<"$1"; }
body_of() { sed '$d' <<<"$1"; }

client_pod "$NS" harbor-client "$UID_" "$UBI" || {
  fail "the client pod did not start"
  exit 1
}

# 1. Health and version.
healthy() {
  local out
  out=$(api GET /api/v2.0/health 2>/dev/null) || return 1
  [ "$(status_of "$out")" = 200 ] || return 1
  body_of "$out" | jq -e '
    .status == "healthy"
    and ([.components[] | select(.status == "healthy") | .name] as $h
      | ["core", "database", "jobservice", "portal", "redis", "registry", "registryctl"] - $h | length == 0)' >/dev/null
}
if eventually "$TIMEOUT" healthy; then
  ok "the core reports every part healthy: core, database, job service, portal, Redis, registry, registry controller"
else
  out=$(api GET /api/v2.0/health 2>&1) || true
  fail "the core does not report every part healthy: $(body_of "$out" | jq -c '[.components[]? | {(.name): .status}] | add' 2>/dev/null || echo 'no answer')"
  exit 1
fi
info=$(api GET /api/v2.0/systeminfo) || true
version=$(body_of "$info" | jq -r '.harbor_version // empty' 2>/dev/null || true)
case "$version" in
  "$WANT_VERSION" | "$WANT_VERSION"-*) ok "the core reports Harbor $version" ;;
  *) fail "the core reports version '$version', expected $WANT_VERSION" ;;
esac

# 2. A private project.
out=$(api POST /api/v2.0/projects "{\"project_name\": \"$PROJECT\", \"metadata\": {\"public\": \"false\"}}") || true
case "$(status_of "$out")" in
  201) ok "admin made the private project $PROJECT" ;;
  409) ok "the private project $PROJECT is there from an earlier run" ;;
  *) fail "making the project $PROJECT answered $(status_of "$out"): $(body_of "$out" | head -c 300)" ;;
esac

# crane in a pod: <name> <secret or ""> <crane args...>; prints its logs and
# returns 0 only if it succeeded. A Secret holds the registry login, as
# DOCKER_CONFIG/config.json; with "" it runs anonymously.
auth_secret() { # <name> <user:password>
  jq -n --arg name "$1" --arg reg "$REG" --arg auth "$(printf '%s' "$2" | base64 | tr -d '\n')" '{
    apiVersion: "v1", kind: "Secret", metadata: { name: $name },
    stringData: { "config.json": ({ auths: { ($reg): { auth: $auth } } } | tojson) } }' |
    kubectl -n "$NS" apply -f - >/dev/null
}
auth_secret harbor-admin-login "$ADMIN"
auth_secret harbor-wrong-login admin:not-the-password
crane_pod() { # <name> <secret or ""> <steps JSON: [[name, args...], ...]>
  local name=$1 secret=$2 steps=$3 phase deadline
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  jq -n --arg name "$name" --arg crane "$CRANE" --arg ubi "$UBI" --arg secret "$secret" --arg uid "$UID_" \
    --argjson steps "$steps" '
    def sc: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } };
    def mounts: [ { name: "work", mountPath: "/work" } ]
      + (if $secret == "" then [] else [ { name: "login", mountPath: "/login", readOnly: true } ] end);
    {
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      volumes: ([ { name: "work", emptyDir: {} } ]
        + (if $secret == "" then [] else [ { name: "login", secret: { secretName: $secret } } ] end)),
      initContainers: (
        [ { name: "layer", image: $ubi, imagePullPolicy: "IfNotPresent", securityContext: sc, volumeMounts: mounts,
            command: [ "/bin/sh", "-c", "head -c 1024 /dev/zero >/work/layer.tar" ] } ]
        + [ $steps[] | { name: .[0], image: $crane, imagePullPolicy: "IfNotPresent", securityContext: sc, volumeMounts: mounts,
            env: (if $secret == "" then [ { name: "DOCKER_CONFIG", value: "/work" } ] else [ { name: "DOCKER_CONFIG", value: "/login" } ] end),
            args: (["--insecure"] + .[1:]) } ]),
      containers: [ { name: "done", image: $ubi, imagePullPolicy: "IfNotPresent", securityContext: sc, command: [ "true" ] } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  deadline=$(($(date +%s) + TIMEOUT * 2))
  while :; do
    phase=$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded | Failed) break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  [ "$phase" = Succeeded ]
}
step_log() { kubectl -n "$NS" logs "$1" -c "$2" 2>&1 | tail -n 20; }

# 3. Push, read back, pull every blob.
if crane_pod harbor-push harbor-admin-login \
  "$(jq -cn --arg tag "$REPO:1" '[["push", "append", "-f", "/work/layer.tar", "-t", $tag], ["digest", "digest", $tag], ["pull", "validate", "--remote", $tag]]')"; then
  pushed=$(step_log harbor-push push | grep -o 'sha256:[0-9a-f]\{64\}' | tail -n 1)
  read_back=$(step_log harbor-push digest | grep -o 'sha256:[0-9a-f]\{64\}' | tail -n 1)
  if [ -n "$pushed" ] && [ "$pushed" = "$read_back" ]; then
    ok "an image pushed to $PROJECT with crane ($pushed) is read back with the same digest, and every blob pulls and matches its digest"
  else
    fail "the image was pushed as '$pushed' but reads back as '$read_back'"
  fi
else
  fail "push, read back or pull failed: push: $(step_log harbor-push push | tail -n 3) | digest: $(step_log harbor-push digest | tail -n 3) | pull: $(step_log harbor-push pull | tail -n 3)"
  pushed=
fi
if [ -n "${pushed:-}" ]; then
  out=$(api GET "/api/v2.0/projects/$PROJECT/repositories/hello/artifacts?page_size=50") || true
  if body_of "$out" | jq -e --arg d "$pushed" 'any(.[]; .digest == $d)' >/dev/null 2>&1; then
    ok "Harbor's API lists the artifact in $PROJECT/hello"
  else
    fail "Harbor's API does not list $pushed in $PROJECT/hello: $(body_of "$out" | head -c 300)"
  fi
fi

# 3b. The exporter (harbor-exporter) reports what Harbor holds: the pushed
# image's repository in the project, and every part up. Its values are cached
# for the chart's cacheDuration (23 s), so this waits for it. Control: no
# series for a project that was never made.
metrics() {
  bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -fsS --max-time 20 http://harbor-exporter:8001/metrics 2>/dev/null
}
exported() {
  local m
  m=$(metrics) || return 1
  grep -qE '^harbor_project_repo_total\{[^}]*project_name="'"$PROJECT"'"[^}]*\} [1-9]' <<<"$m" &&
    grep -qE '^harbor_up\{component="core"\} 1$' <<<"$m"
}
if [ -n "${pushed:-}" ]; then
  if eventually "$((TIMEOUT * 2))" exported; then
    ok "the exporter reports the repository pushed to $PROJECT, and the core up"
  else
    fail "the exporter does not report the repository in $PROJECT and the core up: $(metrics | grep -E '^harbor_(project_repo_total|up)' | head -n 8)"
  fi
  if metrics | grep -q 'project_name="never-made-'; then
    fail "control: the exporter reports a project that was never made"
  else
    ok "control: the exporter reports no project that was never made"
  fi
fi

# Controls: a wrong password, and no login at all, may not push.
refused() { # <pod>: the push failed and said why
  ! crane_pod "$1" "$2" "$(jq -cn --arg tag "$REPO:refused" '[["push", "append", "-f", "/work/layer.tar", "-t", $tag]]')" &&
    step_log "$1" push | grep -qiE 'unauthorized|denied|401|403'
}
if refused harbor-bad-password harbor-wrong-login; then
  ok "control: a push with a wrong password is refused ($(step_log harbor-bad-password push | grep -oiE 'unauthorized|denied|401|403' | head -n 1))"
else
  fail "control: a push with a wrong password was not refused as unauthorized: $(step_log harbor-bad-password push | tail -n 3)"
fi
if refused harbor-anonymous ""; then
  ok "control: an anonymous push to the private project is refused ($(step_log harbor-anonymous push | grep -oiE 'unauthorized|denied|401|403' | head -n 1))"
else
  fail "control: an anonymous push to the private project was not refused: $(step_log harbor-anonymous push | tail -n 3)"
fi

# 4. Delete the artifact, then garbage collection: the job service runs it,
# and deletes through the registry controller.
if [ -n "${pushed:-}" ]; then
  out=$(api DELETE "/api/v2.0/projects/$PROJECT/repositories/hello/artifacts/$pushed") || true
  [ "$(status_of "$out")" = 200 ] || fail "deleting the artifact answered $(status_of "$out")"
  out=$(api POST /api/v2.0/system/gc/schedule '{"schedule": {"type": "Manual"}, "parameters": {"delete_untagged": true, "dry_run": false, "workers": 1}}') || true
  if [ "$(status_of "$out")" = 201 ]; then
    gc_done() {
      local o
      o=$(api GET '/api/v2.0/system/gc?page=1&page_size=1&sort=-creation_time' 2>/dev/null) || return 1
      gc=$(body_of "$o" | jq -c '.[0] // empty' 2>/dev/null) || return 1
      case "$(jq -r '.job_status' <<<"$gc")" in Success | Error | Stopped) return 0 ;; *) return 1 ;; esac
    }
    gc=
    if eventually "$((TIMEOUT * 2))" gc_done && [ "$(jq -r '.job_status' <<<"$gc")" = Success ]; then
      id=$(jq -r '.id' <<<"$gc")
      out=$(api GET "/api/v2.0/system/gc/$id/log") || true
      log=$(body_of "$out")
      deleted=$(printf '%s\n' "$log" | sed -n 's/.* \([0-9][0-9]*\) blobs and \([0-9][0-9]*\) manifests are actually deleted.*/\1 \2/p' | tail -n 1)
      if [ -n "$deleted" ] && [ "${deleted#* }" -ge 1 ] && [ "${deleted% *}" -ge 1 ]; then
        ok "garbage collection $id ran in the job service and deleted the deleted artifact's manifest and blobs through the registry controller (${deleted% *} blobs, ${deleted#* } manifests)"
      else
        fail "garbage collection $id succeeded but deleted nothing: $(printf '%s\n' "$log" | grep -E 'eligible|deleted|error' | tail -n 5)"
      fi
    else
      fail "garbage collection did not run to Success: ${gc:-no garbage collection listed}"
    fi
  else
    fail "scheduling garbage collection answered $(status_of "$out"): $(body_of "$out" | head -c 300)"
  fi
fi

# 5. The portal.
page() { # <path> <text the page must contain>
  bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -fsS --max-time 20 "http://harbor-portal$1" 2>/dev/null | grep -q "$2"
}
if page / '<harbor-app>' && page /swagger-ui-index.html 'swagger'; then
  ok "the portal serves Harbor's web interface and the API reference page"
else
  fail "the portal does not serve Harbor's web interface (<harbor-app>) and the API reference page"
fi
