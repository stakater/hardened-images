#!/usr/bin/env bats
# Functional test for provider-azuread (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package.
#
# Proves the provider does its job, which is to manage Microsoft Entra ID
# (Azure AD) objects from Kubernetes resources, without Microsoft: a stub of
# Microsoft's endpoints runs in this namespace and the provider is pointed at
# it. Nothing in this test reaches Microsoft or the internet; the provider's
# pod has no route there.
#   - given a Group, the provider logs in, creates the group in Microsoft
#     Graph (the stub records the POST and holds the group, with the name
#     asked for), and the Group is Synced and Ready;
#   - when the Group is deleted, the provider deletes the group (the stub
#     records the DELETE and no longer holds it).
# Controls: the stub holds no group before the provider acts; and a Group
# under a ProviderConfig with a wrong client secret is never made: the stub
# refuses the provider's login, the Group reports Synced=False, never Ready,
# and no group of that name is ever created.
#
# Proves the CRDs' conversion webhook (SA-10634). Upstream's package build
# gives every CRD a conversion webhook, served by the provider; six CRDs
# serve two versions whose schemas differ. A cluster-scoped Group is written
# at v1beta1 with dynamicMembership as a list (v1beta1's schema) and read
# back at v1beta2, its storage version, where dynamicMembership is an object
# with the same enabled and rule: only the provider's webhook turns one into
# the other; an API server converting by renaming the version leaves a list.
# It is read back at v1beta1 too, the same list. The Group is paused
# (crossplane.io/paused), so the provider never manages it and it reaches
# nothing; it is the only cluster-scoped object the test makes, and it is
# deleted. Controls: every CRD of the provider declares the webhook; and the
# smoke test's stand-in (an image that serves no webhook) must fail this case.
#
# How the provider is pointed at the stub. Its ProviderConfig names a cloud
# (`environment`) but takes no address. The Terraform provider it embeds
# reads one from the environment, ARM_METADATA_HOSTNAME: it then asks
# https://<that host>/metadata/endpoints where Microsoft's login and Graph
# endpoints are (go-azure-sdk, environments.FromEndpoint), over HTTPS. So the
# stub serves HTTPS with a certificate it makes when it starts, and the test
# gives the provider's pod three settings through the DeploymentRuntimeConfig
# scripts/xpkg-smoke.sh made for this run (xpkg-smoke-provider-azuread, which
# the run deletes when it ends): ARM_METADATA_HOSTNAME, SSL_CERT_FILE (the
# stub's certificate, from a ConfigMap in this namespace, which Go then
# trusts) and the certificate's fingerprint, so a new stub's certificate
# rolls the pod. Crossplane renders the pod from that config again when its
# deployment is deleted (as scripts/smoke-test.sh does for its stand-in).
#
# The stub is a small HTTPS server written here, run as a pod of
# GIT_SERVER_IMAGE (tools.env: Red Hat's ubi9/python-312, which has Python's
# standard library and openssl, and nothing of ours). It answers the
# metadata, the token request (only for the client secret below) and the
# Graph calls a group's create, read and delete make, keeps its groups in
# memory and a log of every call. Paths starting with /_ are the test's own
# view of that state and are left out of the log; the test reads them through
# the API server's pod proxy, so it needs only kubectl. The pod is made again
# on every run: a run does not depend on a clean namespace. The tenant, client
# and secret are made up for this test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export STUB=azuread-stub
  export STUB_HOST="azuread-stub.$NS.svc"
  export DRC=xpkg-smoke-provider-azuread
  export PROVIDER_LABEL=pkg.crossplane.io/provider=provider-azuread
  export TENANT=7d3f5c2e-1b4a-4c8e-9f60-2a1b3c4d5e6f
  export CLIENT=0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d
  export SECRET=functional-test-only-secret
  export GROUP=groups.groups.azuread.m.upbound.io/functional
  export CONTROL=groups.groups.azuread.m.upbound.io/wrong-secret
  export NAME=made-by-provider-azuread
  export DENIED_NAME=never-made-by-provider-azuread
  export CONVERTED=functional-conversion
  export RULE='user.department -eq "Stakater functional test"'
}

teardown_file() {
  # The control's Group made nothing, and its login is refused: its
  # management policies leave Delete out, so it goes without a call to the stub.
  kubectl -n "$NS" delete "$CONTROL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # Cluster-scoped, and paused, so it holds no finalizer of the provider's.
  kubectl delete "groups.v1beta2.groups.azuread.upbound.io/$CONVERTED" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# stub_view <name>: the stub's own view of its state, through the pod proxy.
stub_view() { bounded 30 kubectl get --raw "/api/v1/namespaces/$NS/pods/https:$STUB:8443/proxy/_$1"; }

# conditions <resource>: its conditions and the provider's last lines, on stderr.
conditions() {
  kubectl -n "$NS" get "$1" -o json 2>/dev/null | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
}

# group_ids <displayName>: the ids of the stub's groups of that name.
group_ids() { stub_view groups | jq -r --arg n "$1" 'to_entries[] | select(.value.displayName == $n) | .key'; }
# The stub answers and holds no group named <displayName>.
group_absent() {
  local groups
  groups=$(stub_view groups) || return 1
  [ "$(jq --arg n "$1" '[.[] | select(.displayName == $n)] | length' <<<"$groups")" = 0 ]
}

# refused: how many logins the stub has refused. refused_more_than <n>: more than n.
refused() { stub_view log | jq -e '[.[] | select(. == "POST token: refused")] | length'; }
refused_more_than() {
  local n
  n=$(refused) || return 1
  [ "$n" -gt "$1" ]
}

# provider_ready <fingerprint>: a provider pod that has the stub's
# certificate (its fingerprint in the environment) is Ready, and none other is left.
provider_ready() {
  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o json | jq -e --arg fp "$1" '
    [.items[] | select(.metadata.deletionTimestamp == null)] as $pods
    | ($pods | length) > 0 and all($pods[];
        ([.spec.containers[] | select(.name == "package-runtime") | .env[]? | select(.name == "AZUREAD_STUB_CA_SHA256") | .value] | index($fp)) != null
        and any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null
}

# wait_crds: a provider with hundreds of resource kinds has its CRDs created a
# while after Crossplane reports it healthy. Wait for the ones this test uses.
wait_crds() {
  local deadline=$(($(date +%s) + TIMEOUT * 3)) crd
  for crd in groups.groups.azuread.m.upbound.io providerconfigs.azuread.m.upbound.io groups.groups.azuread.upbound.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] || return 1
      sleep 3
    done
  done
}

# config <name> <client secret> <group resource name> <displayName> [management policies as JSON]:
# a Secret with the service principal's login, a ProviderConfig that reads it,
# and a Group under that ProviderConfig.
config() {
  jq -n --arg ns "$NS" --arg name "$1" --arg secret "$2" --arg group "$3" --arg display "$4" \
    --arg tenant "$TENANT" --arg client "$CLIENT" --argjson policies "${5:-null}" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: ("functional-azuread-" + $name), namespace: $ns },
      stringData: { credentials: ({ clientId: $client, clientSecret: $secret, tenantId: $tenant } | tojson) } },
    { apiVersion: "azuread.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: { credentials: { source: "Secret",
        secretRef: { namespace: $ns, name: ("functional-azuread-" + $name), key: "credentials" } } } },
    { apiVersion: "groups.azuread.m.upbound.io/v1beta1", kind: "Group",
      metadata: { name: $group, namespace: $ns },
      spec: ({
        providerConfigRef: { name: $name, kind: "ProviderConfig" },
        forProvider: { displayName: $display, securityEnabled: true } }
        + (if $policies == null then {} else { managementPolicies: $policies } end)) }
  ] }' | kubectl apply -f - >/dev/null
}

@test "control: the stub of Microsoft's endpoints starts, and holds no group" {
  read -r -d '' script <<'PY' || true
import base64, hashlib, http.server, json, os, ssl, subprocess, threading, urllib.parse, uuid

host, tenant, client, secret = (os.environ[k] for k in ("STUB_HOST", "STUB_TENANT", "STUB_CLIENT", "STUB_SECRET"))
base = "https://" + host + ":8443"
subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
                "-days", "2", "-subj", "/CN=" + host, "-addext", "subjectAltName=DNS:" + host,
                "-keyout", "/tmp/key.pem", "-out", "/tmp/cert.pem"], check=True, capture_output=True)
cert = open("/tmp/cert.pem").read()
fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert)).hexdigest()
caller = str(uuid.uuid4())
groups, owners, log, tokens, lock = {}, {}, [], set(), threading.Lock()

def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).rstrip(b"=").decode()

def token():
    # Unsigned: the Azure SDK reads the claims and does not check a signature.
    return b64({"alg": "none", "typ": "JWT"}) + "." + b64({
        "aud": base + "/", "iss": "https://sts.windows.net/" + tenant + "/", "tid": tenant,
        "oid": caller, "appid": client, "idtyp": "app"}) + ".stub"

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, obj=None, ctype="application/json"):
        data = b"" if obj is None else (obj.encode() if isinstance(obj, str) else json.dumps(obj).encode())
        self.send_response(code)
        if obj is not None:
            self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def not_found(self):
        self.reply(404, {"error": {"code": "Request_ResourceNotFound", "message": "Resource does not exist."}})

    def serve(self):
        path = urllib.parse.urlsplit(self.path).path.rstrip("/")
        raw = self.body()
        if path.startswith("/_"):
            views = {"/_healthz": {"ok": True}, "/_groups": groups, "/_log": log}
            if self.command == "GET" and path == "/_ca":
                return self.reply(200, cert, "text/plain")
            if self.command == "GET" and path == "/_fingerprint":
                return self.reply(200, fingerprint, "text/plain")
            if self.command == "GET" and path in views:
                with lock:
                    return self.reply(200, views[path])
            return self.reply(404, {"error": "not found"})
        if self.command == "GET" and path == "/metadata/endpoints":
            log.append("GET /metadata/endpoints")
            return self.reply(200, {
                "name": "StakaterFunctionalStub", "resourceManager": base + "/arm/",
                "microsoftGraphResourceId": base + "/", "graph": base + "/",
                "authentication": {"loginEndpoint": base, "audiences": [base + "/"], "tenant": "common",
                                   "identityProvider": "AAD"},
                "suffixes": {}})
        if self.command == "POST" and path == "/" + tenant + "/oauth2/v2.0/token":
            form = urllib.parse.parse_qs(raw.decode())
            if form.get("client_id") == [client] and form.get("client_secret") == [secret]:
                t = token()
                with lock:
                    tokens.add(t)
                    log.append("POST token: issued")
                return self.reply(200, {"access_token": t, "token_type": "Bearer", "expires_in": "3600"})
            log.append("POST token: refused")
            return self.reply(401, {"error": "invalid_client",
                                    "error_description": "AADSTS7000215: Invalid client secret provided."})
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer ") or auth[7:] not in tokens:
            log.append(self.command + " " + path + ": unauthorized")
            return self.reply(401, {"error": {"code": "InvalidAuthenticationToken", "message": "Access token is empty or invalid."}})
        parts = path.split("/")[2:]  # without the API version
        with lock:
            log.append(self.command + " /" + "/".join(parts))
            if parts == ["groups"] and self.command == "POST":
                g = json.loads(raw)
                gid = str(uuid.uuid4())
                owners[gid] = [o.rsplit("/", 1)[-1] for o in g.pop("owners@odata.bind", [])]
                g.pop("members@odata.bind", None)
                g["id"] = gid
                groups[gid] = g
                return self.reply(201, g)
            if parts == ["groups"] and self.command == "GET":
                return self.reply(200, {"value": list(groups.values())})
            if len(parts) >= 2 and parts[0] == "groups" and parts[1] in groups:
                gid = parts[1]
                if len(parts) == 2 and self.command == "GET":
                    return self.reply(200, groups[gid])
                if len(parts) == 2 and self.command == "PATCH":
                    groups[gid].update(json.loads(raw or b"{}"))
                    return self.reply(204)
                if len(parts) == 2 and self.command == "DELETE":
                    del groups[gid]
                    owners.pop(gid, None)
                    return self.reply(204)
                if len(parts) == 3 and parts[2] == "owners" and self.command == "GET":
                    return self.reply(200, {"value": [{"@odata.type": "#microsoft.graph.servicePrincipal", "id": o} for o in owners.get(gid, [])]})
                if len(parts) == 3 and parts[2] in ("members", "memberOf", "transitiveMembers") and self.command == "GET":
                    return self.reply(200, {"value": []})
        return self.not_found()

    do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = serve

server = http.server.ThreadingHTTPServer(("", 8443), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/tmp/cert.pem", "/tmp/key.pem")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # A stub left by an earlier run holds that run's state and certificate: make it again.
  kubectl -n "$NS" delete pod "$STUB" --ignore-not-found --wait=true --timeout=90s >/dev/null
  jq -n --arg name "$STUB" --arg image "${GIT_SERVER_IMAGE:?GIT_SERVER_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" --arg script "$script" --argjson init "$init_list" \
    --arg host "$STUB_HOST" --arg tenant "$TENANT" --arg client "$CLIENT" --arg secret "$SECRET" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
        spec: {
          restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
          securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
          initContainers: $init,
          containers: [ {
            name: "stub", image: $image, imagePullPolicy: "IfNotPresent",
            command: [ "python3", "-c", $script ],
            env: [ { name: "PYTHONDONTWRITEBYTECODE", value: "1" }, { name: "PYTHONUNBUFFERED", value: "1" },
                   { name: "STUB_HOST", value: $host }, { name: "STUB_TENANT", value: $tenant },
                   { name: "STUB_CLIENT", value: $client }, { name: "STUB_SECRET", value: $secret } ],
            ports: [ { containerPort: 8443 } ],
            readinessProbe: { httpGet: { scheme: "HTTPS", path: "/_healthz", port: 8443 }, periodSeconds: 2 },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
            volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ]
          } ],
          volumes: [ { name: "tmp", emptyDir: {} } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "stakater.com/functional": $name }, ports: [ { port: 8443 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$STUB" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs "$STUB" --all-containers --tail=20 >&2 || true
    fail "the stub of Microsoft's endpoints did not become Ready"
  }
  run stub_view groups
  assert_success
  assert_output '{}'
}

@test "the provider is pointed at the stub: its pod trusts the stub's certificate and is Ready" {
  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o name | grep -q . || fail "no provider-azuread pod in namespace $NS"
  fp=$(stub_view fingerprint) || fail "could not read the stub's certificate fingerprint"
  [[ "$fp" =~ ^[0-9a-f]{64}$ ]] || fail "the stub's certificate fingerprint is not a SHA-256 in hex: '$fp'"
  ca=$(stub_view ca) || fail "could not read the stub's certificate"
  jq -n --arg ns "$NS" --arg ca "$ca" '{ apiVersion: "v1", kind: "ConfigMap",
    metadata: { name: "azuread-stub-ca", namespace: $ns }, data: { "ca.crt": $ca } }' |
    kubectl apply -f - >/dev/null

  drc=$(kubectl get deploymentruntimeconfig.pkg.crossplane.io "$DRC" -o json) ||
    fail "no DeploymentRuntimeConfig $DRC: this test runs after scripts/xpkg-smoke.sh"
  if ! provider_ready "$fp"; then
    pointed=$(jq --arg host "$STUB_HOST:8443" --arg fp "$fp" '
      def setenv($n; $v): .env = ((.env // []) | map(select(.name != $n)) + [{ name: $n, value: $v }]);
      .spec.deploymentTemplate.spec.template.spec |= (
        .containers |= map(if .name == "package-runtime" then
            setenv("ARM_METADATA_HOSTNAME"; $host) | setenv("SSL_CERT_FILE"; "/etc/azuread-stub/ca.crt")
            | setenv("AZUREAD_STUB_CA_SHA256"; $fp)
            | .volumeMounts = ((.volumeMounts // []) | map(select(.name != "azuread-stub-ca"))
                + [{ name: "azuread-stub-ca", mountPath: "/etc/azuread-stub", readOnly: true }])
          else . end)
        | .volumes = ((.volumes // []) | map(select(.name != "azuread-stub-ca"))
            + [{ name: "azuread-stub-ca", configMap: { name: "azuread-stub-ca" } }]))' <<<"$drc") ||
      fail "could not write the provider's settings into $DRC"
    kubectl replace -f - <<<"$pointed" >/dev/null || fail "could not point the provider at the stub in $DRC"
    # Crossplane renders the package's deployment from its runtime config again
    # when it reconciles the package; deleting the deployment makes it do so now.
    deployments=$(kubectl -n "$NS" get deployments -o json | jq -r \
      '.items[] | select(.spec.template.metadata.labels["pkg.crossplane.io/provider"] == "provider-azuread") | .metadata.name')
    [ -n "$deployments" ] || fail "no deployment of provider-azuread in namespace $NS to render again"
    for d in $deployments; do
      kubectl -n "$NS" delete deployment "$d" --wait=false >/dev/null || fail "could not delete the provider's deployment $d"
    done
  fi
  eventually "$((TIMEOUT * 3))" provider_ready "$fp" || {
    kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" >&2 || true
    kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
    fail "no Ready provider pod with the stub's certificate within $((TIMEOUT * 3))s"
  }
}

@test "the conversion webhook: a Group written at v1beta1 reads back at v1beta2 converted, and at v1beta1 unchanged" {
  wait_crds || fail "the provider's Group and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  # Control: every CRD of the provider converts through the webhook, as upstream's package says.
  crds=$(kubectl get crd -o json | jq -r '.items[]
    | select(.spec.group | test("(^|[.])azuread([.]m)?[.]upbound[.]io$"))
    | "\(.metadata.name) \(.spec.conversion.strategy // "None")"') || fail "could not list the provider's CRDs"
  [ "$(printf '%s\n' "$crds" | grep -c .)" -gt 1 ] || fail "found no CRDs of the provider: '$crds'"
  if printf '%s\n' "$crds" | grep -v ' Webhook$' >&2; then fail "the CRDs above have no conversion webhook"; fi
  # Two versions, so there is something to convert.
  run kubectl get crd groups.groups.azuread.upbound.io -o jsonpath='{.spec.versions[*].name}'
  assert_output 'v1beta1 v1beta2'

  kubectl delete "groups.v1beta2.groups.azuread.upbound.io/$CONVERTED" --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null ||
    fail "could not delete the Group $CONVERTED an earlier run left"
  jq -n --arg name "$CONVERTED" --arg rule "$RULE" '{
    apiVersion: "groups.azuread.upbound.io/v1beta1", kind: "Group",
    metadata: { name: $name, annotations: { "crossplane.io/paused": "true" } },
    spec: { forProvider: { displayName: $name, securityEnabled: true, types: ["DynamicMembership"],
      dynamicMembership: [ { enabled: true, rule: $rule } ] } } }' |
    kubectl create --request-timeout=60s -f - >/dev/null ||
    fail "could not create a Group at v1beta1: the API server could not convert it to v1beta2, its storage version"

  v2=$(kubectl get --request-timeout=60s "groups.v1beta2.groups.azuread.upbound.io/$CONVERTED" -o json) ||
    fail "could not read the Group at v1beta2"
  jq -e --arg rule "$RULE" --arg name "$CONVERTED" '.apiVersion == "groups.azuread.upbound.io/v1beta2"
    and .spec.forProvider.dynamicMembership == { enabled: true, rule: $rule }
    and .spec.forProvider.displayName == $name' <<<"$v2" >/dev/null ||
    fail "read at v1beta2, the Group was not converted (dynamicMembership must be an object): $(jq -c '.spec.forProvider' <<<"$v2")"
  v1=$(kubectl get --request-timeout=60s "groups.v1beta1.groups.azuread.upbound.io/$CONVERTED" -o json) ||
    fail "could not read the Group at v1beta1"
  jq -e --arg rule "$RULE" '.apiVersion == "groups.azuread.upbound.io/v1beta1"
    and .spec.forProvider.dynamicMembership == [ { enabled: true, rule: $rule } ]' <<<"$v1" >/dev/null ||
    fail "read at v1beta1, the Group did not come back as written: $(jq -c '.spec.forProvider' <<<"$v1")"

  kubectl delete "groups.v1beta2.groups.azuread.upbound.io/$CONVERTED" --timeout="${TIMEOUT}s" >/dev/null ||
    fail "the paused Group $CONVERTED was not deleted within ${TIMEOUT}s"
}

@test "the provider created the group: the stub got the login and the create, holds the group, and the Group is Synced and Ready" {
  wait_crds || fail "the provider's Group and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  config functional "$SECRET" functional "$NAME"

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$GROUP" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      conditions "$GROUP"
      stub_view log | jq -c '.[-15:]' >&2 || true
      fail "the Group did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run group_ids "$NAME"
  assert_success
  [ "$(printf '%s\n' "$output" | grep -c .)" = 1 ] || fail "the stub holds not one group named $NAME: '$output'"
  id=$output
  # The Group carries the object ID the stub gave the group.
  run kubectl -n "$NS" get "$GROUP" -o jsonpath='{.status.atProvider.objectId}'
  assert_output "$id"
  run stub_view log
  assert_success
  log=$output
  for call in "GET /metadata/endpoints" "POST token: issued" "POST /groups" "GET /groups/$id"; do
    jq -e --arg c "$call" 'index($c) != null' <<<"$log" >/dev/null || fail "the stub never got '$call': $log"
  done
  [ "$(jq '[.[] | select(. == "POST /groups")] | length' <<<"$log")" = 1 ] ||
    fail "the stub was asked to create a group more than once: $log"
}

@test "deleting the Group deleted the group in the stub" {
  id=$(group_ids "$NAME") || fail "could not read the stub's groups"
  [ -n "$id" ] || fail "the stub holds no group named $NAME to delete"
  kubectl -n "$NS" delete "$GROUP" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "the Group was not deleted within $((TIMEOUT * 2))s"
  eventually "$TIMEOUT" group_absent "$NAME" || fail "the stub still holds the group ${TIMEOUT}s after its Group was deleted"
  run stub_view log
  jq -e --arg c "DELETE /groups/$id" 'index($c) != null' <<<"$output" >/dev/null ||
    fail "the stub never got a DELETE for the group ($output)"
}

@test "control: a Group under a ProviderConfig with a wrong client secret is never made, and never Ready" {
  wait_crds || fail "the provider's Group and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  refused_before=$(refused) || fail "could not read the stub's log"
  # No Delete among its management policies: it can be deleted without a login.
  config wrong-secret not-the-secret wrong-secret "$DENIED_NAME" '["Observe","Create","Update","LateInitialize"]'

  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=False --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$CONTROL"
    fail "the Group with a wrong client secret did not report Synced=False within $((TIMEOUT * 2))s"
  }
  # The provider tried and the stub refused it: a provider that did nothing
  # would not have asked.
  eventually "$TIMEOUT" refused_more_than "$refused_before" ||
    fail "the stub never refused a login after the Group with a wrong client secret was made"
  run kubectl -n "$NS" get "$CONTROL" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run group_absent "$DENIED_NAME"
  assert_success

  kubectl -n "$NS" delete "$CONTROL" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    conditions "$CONTROL"
    fail "the Group with a wrong client secret was not deleted within $((TIMEOUT * 2))s"
  }
  run group_absent "$DENIED_NAME"
  assert_success
}
