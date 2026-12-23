#!/usr/bin/env bats
# Functional test for provider-upjet-github (ADR-010), in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to manage GitHub from Kubernetes
# resources, without reaching GitHub: the test namespace has no route out.
# The provider's ProviderConfig takes a base_url, meant for GitHub Enterprise
# Server; any host but github.com and ghe.com is treated as one, and its REST
# API is read under /api/v3/ (terraform-provider-github v6.13.0,
# github/config.go: getBaseURL). So a small stand-in for GitHub's REST API
# runs in this namespace, and the test points the provider at it:
#   - given a Team, the provider looks up the organization, creates the team
#     (POST /api/v3/orgs/<org>/teams) with the name, description and privacy
#     asked for, reads it back, and the Team is Synced and Ready;
#   - when the Team is deleted, the provider deletes the team
#     (DELETE /api/v3/organizations/<org id>/team/<id>).
# Controls: the stand-in holds no team before the provider acts, and refuses
# a request without its token; and a Team under a ProviderConfig with a wrong
# token is never made: the provider asks, is refused, reports Synced=False,
# never Ready, and the stand-in never gets a create.
#
# The stand-in is a small HTTP server written here, run as a pod of
# GIT_SERVER_IMAGE (tools.env: Red Hat's ubi9/python-312, which has Python's
# standard library and nothing of ours), as provider-http's test does. It
# answers only the calls this test needs, keeps its teams in memory and logs
# every call with whether it carried the right token. Paths starting with /_
# are the test's own view of that state and are left out of the log; the test
# reads them through the API server's pod proxy, so it needs only kubectl,
# and never kubectl exec. The pod is made again on every run: a run does not
# depend on a clean namespace.
#
# The organization, its id and the tokens are made up for this test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export SERVER=github-api
  export ORG=functional-org
  export ORG_ID=4242
  export TOKEN=functional-only-token
  export TEAM=teams.team.github.m.upbound.io/functional
  export DENIED=teams.team.github.m.upbound.io/functional-denied
  export PROVIDER_LABEL=pkg.crossplane.io/provider=provider-upjet-github
  # The provider caches what a ProviderConfig resolves to for half an hour,
  # by its name (internal/clients/github.go). The wrong-token control ends by
  # giving its ProviderConfig the right token, so that its Team can go: a
  # second run (the test runs twice in a row) gets a ProviderConfig of a new
  # name, or it would find the right token in the cache and make the team.
  RUN=$(date +%s)
  export RUN
  export DENIED_CONFIG="wrong-token-$RUN"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# server_view <path>: the stand-in's own view of its state, through the pod
# proxy. A request through the API server has no deadline of its own: bounded
# gives it one.
server_view() {
  bounded 30 kubectl get --request-timeout=20s --raw "/api/v1/namespaces/$NS/pods/$SERVER:8080/proxy/_$1"
}

# calls <method> <path> <auth>: how many calls the stand-in logged with that
# method, path and token ("good", "bad" or "none").
calls() {
  server_view log | jq --arg m "$1" --arg p "$2" --arg a "$3" \
    '[.[] | select(.method == $m and .path == $p and .auth == $a)] | length'
}

# conditions <resource>: its conditions and the provider's last lines, on stderr.
conditions() {
  kubectl -n "$NS" get "$1" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
}

# wait_crds: a provider with a hundred and fifty resource kinds has its CRDs
# created a while after Crossplane reports it healthy. Wait for the ones this
# test uses.
wait_crds() {
  local deadline=$(($(date +%s) + TIMEOUT * 3)) crd
  for crd in teams.team.github.m.upbound.io providerconfigs.github.m.upbound.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] || return 1
      sleep 3
    done
  done
}

# config <name> <token> <team resource> <team name>: a Secret with the
# stand-in's address, the organization and a token, a ProviderConfig that
# reads it, and a Team under that ProviderConfig.
config() {
  jq -n --arg ns "$NS" --arg name "$1" --arg token "$2" --arg team "$3" --arg teamName "$4" \
    --arg url "http://$SERVER.$NS.svc.cluster.local:8080/" --arg org "$ORG" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: ("functional-github-" + $name), namespace: $ns },
      stringData: { credentials: ({ base_url: $url, owner: $org, token: $token } | tojson) } },
    { apiVersion: "github.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: { credentials: { source: "Secret",
        secretRef: { namespace: $ns, name: ("functional-github-" + $name), key: "credentials" } } } },
    { apiVersion: "team.github.m.upbound.io/v1alpha1", kind: "Team",
      metadata: { name: $team, namespace: $ns },
      spec: {
        providerConfigRef: { name: $name, kind: "ProviderConfig" },
        forProvider: { name: $teamName, description: "Made by provider-upjet-github", privacy: "closed" } } }
  ] }' | kubectl apply -f - >/dev/null
}

# The stand-in holds no team named <name>.
no_team_named() {
  local teams
  teams=$(server_view teams) || return 1
  jq -e --arg n "$1" '[.[] | select(.name == $n)] | length == 0' <<<"$teams" >/dev/null
}

# The stand-in holds no team at all.
no_teams() { [ "$(server_view teams | jq 'length')" = 0 ]; }

@test "control: the stand-in starts with no team, and refuses a request without its token" {
  read -r -d '' script <<'PY' || true
import http.server, json, os
ORG, ORG_ID, TOKEN = os.environ["ORG"], int(os.environ["ORG_ID"]), os.environ["TOKEN"]
teams, log, seq = {}, [], [100]

def team_json(t):
    return dict(t, url="", html_url="", members_url="", repositories_url="",
                permission="pull", parent=None,
                organization={"login": ORG, "id": ORG_ID})

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, code, obj=None):
        data = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        if obj is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n)) if n else {}

    def serve(self):
        path = self.path.split("?")[0].rstrip("/")
        if path.startswith("/_"):
            views = {"/_healthz": {"ok": True}, "/_teams": teams, "/_log": log}
            if self.command == "GET" and path in views:
                return self.reply(200, views[path])
            return self.reply(404, {"message": "Not Found"})
        given = self.headers.get("Authorization") or ""
        auth = "good" if given in ("Bearer " + TOKEN, "token " + TOKEN) else ("bad" if given else "none")
        log.append({"method": self.command, "path": path, "auth": auth})
        if auth != "good":
            return self.reply(401, {"message": "Bad credentials"})
        if self.command == "GET" and path == "/api/v3/orgs/" + ORG:
            return self.reply(200, {"login": ORG, "id": ORG_ID, "type": "Organization"})
        if self.command == "POST" and path == "/api/v3/orgs/%s/teams" % ORG:
            b = self.body()
            seq[0] += 1
            key = str(seq[0])
            teams[key] = {"id": seq[0], "node_id": "T_" + key, "name": b.get("name"),
                          "slug": (b.get("name") or "").lower().replace(" ", "-"),
                          "description": b.get("description") or "",
                          "privacy": b.get("privacy") or "secret",
                          "notification_setting": b.get("notification_setting") or "notifications_enabled",
                          "members_count": 0}
            return self.reply(201, team_json(teams[key]))
        prefix = "/api/v3/organizations/%d/team/" % ORG_ID
        key = path[len(prefix):] if path.startswith(prefix) else None
        if key in teams:
            if self.command == "GET":
                return self.reply(200, team_json(teams[key]))
            if self.command == "PATCH":
                b = self.body()
                for f in ("name", "description", "privacy", "notification_setting"):
                    if b.get(f) is not None:
                        teams[key][f] = b[f]
                return self.reply(200, team_json(teams[key]))
            if self.command == "DELETE":
                del teams[key]
                return self.reply(204)
        self.reply(404, {"message": "Not Found"})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = serve

http.server.ThreadingHTTPServer(("", 8080), Handler).serve_forever()
PY
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # A stand-in left by an earlier run holds that run's state: make it again.
  kubectl -n "$NS" delete pod "$SERVER" --ignore-not-found --wait=true --timeout=90s >/dev/null
  jq -n --arg name "$SERVER" --arg image "${GIT_SERVER_IMAGE:?GIT_SERVER_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" --arg script "$script" --argjson init "$init_list" \
    --arg org "$ORG" --arg orgId "$ORG_ID" --arg token "$TOKEN" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
        spec: {
          restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
          securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
          initContainers: $init,
          containers: [ {
            name: "server", image: $image, imagePullPolicy: "IfNotPresent",
            command: [ "python3", "-c", $script ],
            env: [ { name: "PYTHONDONTWRITEBYTECODE", value: "1" }, { name: "PYTHONUNBUFFERED", value: "1" },
                   { name: "ORG", value: $org }, { name: "ORG_ID", value: $orgId }, { name: "TOKEN", value: $token } ],
            ports: [ { containerPort: 8080 } ],
            readinessProbe: { httpGet: { path: "/_healthz", port: 8080 }, periodSeconds: 2 },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "stakater.com/functional": $name }, ports: [ { port: 8080 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$SERVER" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs "$SERVER" --all-containers --tail=20 >&2 || true
    fail "the stand-in for GitHub's API did not become Ready"
  }
  run server_view teams
  assert_success
  assert_output '{}'
  run server_view log
  assert_success
  assert_output '[]'
  # Without this, the wrong-token control below means nothing: the stand-in
  # refuses a caller without its token (the pod proxy does not send it).
  run bounded 30 kubectl get --request-timeout=20s --raw "/api/v1/namespaces/$NS/pods/$SERVER:8080/proxy/api/v3/orgs/$ORG"
  assert_failure
  run server_view log
  assert_success
  run jq -c '[.[] | select(.auth != "good") | {method, path}]' <<<"$output"
  assert_output "[{\"method\":\"GET\",\"path\":\"/api/v3/orgs/$ORG\"}]"
}

@test "the provider created the team: the stand-in got one create with the right token and holds the team asked for; the Team is Synced and Ready" {
  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o name | grep -q . || fail "no provider-upjet-github pod in namespace $NS"
  wait_crds || fail "the provider's Team and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  config functional "$TOKEN" functional made-by-provider

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$TEAM" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      conditions "$TEAM"
      fail "the Team did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run server_view teams
  assert_success
  run jq -c '[.[] | {name, description, privacy}]' <<<"$output"
  assert_output '[{"name":"made-by-provider","description":"Made by provider-upjet-github","privacy":"closed"}]'

  # The Team names the team the stand-in made, and the provider read it back.
  id=$(kubectl -n "$NS" get "$TEAM" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
  run server_view teams
  run jq -r 'keys[0]' <<<"$output"
  assert_output "$id"
  run calls POST "/api/v3/orgs/$ORG/teams" good
  assert_output 1
  run calls GET "/api/v3/organizations/$ORG_ID/team/$id" good
  [ "$output" -ge 1 ] || fail "the provider never read the team back"
}

@test "deleting the Team deleted the team on the stand-in" {
  id=$(kubectl -n "$NS" get "$TEAM" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
  [ -n "$id" ] || fail "the Team names no team"
  kubectl -n "$NS" delete "$TEAM" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "the Team was not deleted within $((TIMEOUT * 2))s"
  eventually "$TIMEOUT" no_teams || fail "the stand-in still holds the team ${TIMEOUT}s after its Team was deleted"
  run calls DELETE "/api/v3/organizations/$ORG_ID/team/$id" good
  assert_output 1
}

@test "control: a Team under a ProviderConfig with a wrong token is never made, and never Ready" {
  wait_crds || fail "the provider's Team and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  config "$DENIED_CONFIG" not-the-token functional-denied never-made

  # The provider asked and was refused: Synced=False, and the stand-in logged
  # the wrong token. A provider that did nothing would show neither.
  kubectl -n "$NS" wait "$DENIED" --for=condition=Synced=False --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Team with a wrong token did not report Synced=False within $((TIMEOUT * 2))s"
  }
  run calls GET "/api/v3/orgs/$ORG" bad
  [ "$output" -ge 1 ] || fail "the stand-in never saw the provider's wrong token"
  run kubectl -n "$NS" get "$DENIED" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run calls POST "/api/v3/orgs/$ORG/teams" bad
  assert_output 0
  run no_team_named never-made
  assert_success

  # Clean up without ever making it: delete the Team first, then give its
  # ProviderConfig the right token, so the provider can see the team does not
  # exist and let the Team go.
  kubectl -n "$NS" delete "$DENIED" --wait=false >/dev/null
  jq -n --arg ns "$NS" --arg name "functional-github-$DENIED_CONFIG" --arg org "$ORG" --arg token "$TOKEN" \
    --arg url "http://$SERVER.$NS.svc.cluster.local:8080/" '{ apiVersion: "v1", kind: "Secret",
    metadata: { name: $name, namespace: $ns },
    stringData: { credentials: ({ base_url: $url, owner: $org, token: $token } | tojson) } }' |
    kubectl apply -f - >/dev/null
  kubectl -n "$NS" wait "$DENIED" --for=delete --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Team with a wrong token was not deleted within $((TIMEOUT * 2))s"
  }
  run no_team_named never-made
  assert_success
  run calls POST "/api/v3/orgs/$ORG/teams" good
  assert_output 1
}
