#!/usr/bin/env bash
# Functional test for erlang (ADR-010), run by scripts/smoke-test.sh with
# TEST_NAMESPACE, TEST_IMAGE and TEST_TIMEOUT. Everything runs as pods of the
# image under test, under restricted pod security (non-root, read-only root
# filesystem, no capabilities), with the code from a ConfigMap:
#   1. a TLS server written with ssl (its key and certificate generated in
#      the node with public_key) answers curl in another pod (UBI minimal)
#      over TLS 1.3 with the sha256 of the request's path, computed by crypto;
#   2. two Erlang nodes in two pods with the same cookie connect over
#      distribution (epmd and the distribution port), and one runs crypto on
#      the other with erpc;
#   3. crypto runs on UBI's OpenSSL 3 and ssl offers TLS 1.3;
# Controls: a node with the wrong cookie is refused (pang), and code that
# raises exits 1 with its error.
# Every object carries a suffix unique to the run, so the test can run twice
# in one namespace; against an image without Erlang (the do-nothing stand-in)
# every case fails.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
RUN=$(date +%s)$RANDOM
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"
# The client's image (UBI minimal, which has curl): a pin of tools.env, which
# the smoke test hands every functional test.
UBI_MINIMAL_IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
COOKIE="c$RUN"

failures=0
ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  failures=$((failures + 1))
}
cleanup() {
  kubectl -n "$NS" delete pod "erl-tls-$RUN" "erl-client-$RUN" "erl-a-$RUN" "erl-b-$RUN" "erl-bad-$RUN" \
    "erl-crypto-$RUN" "erl-raise-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "erl-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NS" create configmap "erl-$RUN" \
  --from-literal=tls.escript='#!/usr/bin/env escript
%% A TLS 1.3 server: answers each request with the sha256 of its path.
main(_) ->
    {ok, _} = application:ensure_all_started(ssl),
    %% SHA-256 signatures: the UBI crypto policy refuses the SHA-1 that
    %% pkix_test_data signs with by default.
    Key = [{key, {namedCurve, secp256r1}}, {digest, sha256}],
    Chain = #{root => Key, intermediates => [], peer => Key},
    #{server_config := Conf} = public_key:pkix_test_data(#{server_chain => Chain, client_chain => Chain}),
    {ok, L} = ssl:listen(8443, [binary, {active, false}, {reuseaddr, true}, {versions, [list_to_atom("tlsv1.3")]} | Conf]),
    io:format("listening~n"),
    loop(L).
loop(L) ->
    {ok, T} = ssl:transport_accept(L),
    spawn(fun() -> serve(T) end),
    loop(L).
serve(T) ->
    case ssl:handshake(T, 5000) of
        {ok, S} ->
            Req = recv(S, <<>>),
            [Line | _] = binary:split(Req, <<"\r\n">>),
            [_, Path | _] = binary:split(Line, <<" ">>, [global]),
            {ok, [{protocol, P}]} = ssl:connection_information(S, [protocol]),
            Body = iolist_to_binary(io_lib:format("{\"sha256\":\"~s\",\"protocol\":\"~s\"}",
                [binary:encode_hex(crypto:hash(sha256, Path), lowercase), P])),
            ssl:send(S, [<<"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: ">>,
                integer_to_list(byte_size(Body)), <<"\r\n\r\n">>, Body]),
            ssl:close(S);
        _ -> ok
    end.
recv(S, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch -> {ok, D} = ssl:recv(S, 0, 5000), recv(S, <<Acc/binary, D/binary>>);
        _ -> Acc
    end.
' \
  --from-literal=peer.escript='#!/usr/bin/env escript
%% Started as a distributed node (ERL_FLAGS: -name and -setcookie): connects to
%% the node in PEER and runs crypto there.
main(_) ->
    Peer = list_to_atom("a" ++ os:getenv("RUN_ID") ++ "@" ++ os:getenv("PEER")),
    case net_adm:ping(Peer) of
        pong ->
            Remote = erpc:call(Peer, crypto, hash, [sha256, "stakater"]),
            Here = crypto:hash(sha256, "stakater"),
            Node = erpc:call(Peer, erlang, node, []),
            io:format("connected ~s same_hash=~p~n", [Node, Remote =:= Here]);
        pang ->
            io:format("refused~n")
    end.
' \
  --from-literal=crypto.escript='#!/usr/bin/env escript
main(_) ->
    [{_, _, Lib}] = crypto:info_lib(),
    true = lists:member(aes_256_gcm, proplists:get_value(ciphers, crypto:supports())),
    true = lists:member(list_to_atom("tlsv1.3"), proplists:get_value(supported, ssl:versions())),
    io:format("crypto ok: ~s, TLS ~p~n", [Lib, proplists:get_value(supported, ssl:versions())]).
' >/dev/null

# pod <name> <peer IP or ""> <command...>: a pod of the image under test,
# with its own IP in POD_IP.
pod() {
  local name=$1 peer=$2
  shift 2
  jq -n --arg name "$name" --arg image "$IMAGE" --arg cm "erl-$RUN" --arg uid "$UID_" --arg peer "$peer" --arg run "$RUN" \
    --argjson cmd "$(printf '%s\n' "$@" | jq -R . | jq -s .)" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: { "stakater.com/functional": "erlang" } },
    spec: ({ restartPolicy: "Never", terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ ({ name: "erlang", image: $image, imagePullPolicy: "IfNotPresent", command: $cmd,
        env: [ { name: "POD_IP", valueFrom: { fieldRef: { fieldPath: "status.podIP" } } },
               { name: "PEER", value: $peer }, { name: "RUN_ID", value: $run } ],
        volumeMounts: [ { name: "code", mountPath: "/app", readOnly: true } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } }) ],
      volumes: [ { name: "code", configMap: { name: $cm } } ] }) }' |
    kubectl -n "$NS" apply -f - >/dev/null
}
finished() { # <pod>: true once the pod has succeeded or failed
  case "$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" in Succeeded | Failed) return 0 ;; *) return 1 ;; esac
}
# run <name> <peer> <command...>: run a pod to its end; prints its exit code, then its log.
run() {
  local name=$1
  pod "$@"
  eventually "$TIMEOUT" finished "$name" || true
  kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || true
  echo
  kubectl -n "$NS" logs "$name" 2>&1 || true
}
ready_ip() { # <pod>: waits until the pod is Ready, prints its IP
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="${TIMEOUT}s" >/dev/null 2>&1 &&
    eventually 30 sh -c "kubectl -n '$NS' get pod '$1' -o jsonpath='{.status.podIP}' | grep -q ." &&
    kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.podIP}'
}

# 1. A TLS 1.3 server, asked by curl in another pod.
pod "erl-tls-$RUN" "" escript /app/tls.escript
if ip=$(ready_ip "erl-tls-$RUN") && client_pod "$NS" "erl-client-$RUN" "$UID_" "$UBI_MINIMAL_IMAGE"; then
  want=$(printf '%s' "/hello-$RUN" | sha256sum | cut -d' ' -f1)
  url="https://$ip:8443/hello-$RUN"
  eventually 30 sh -c "kubectl -n '$NS' exec 'erl-client-$RUN' -- curl -fsSk --tlsv1.3 --max-time 5 '$url' >/dev/null" || true
  answer=$(kubectl -n "$NS" exec "erl-client-$RUN" -- curl -fsSk --tlsv1.3 --max-time 5 "$url" 2>&1 || true)
  if [ "$(jq -r '.sha256' <<<"$answer" 2>/dev/null)" = "$want" ] && [ "$(jq -r '.protocol' <<<"$answer" 2>/dev/null)" = "tlsv1.3" ]; then
    ok "an Erlang TLS server answers curl in another pod over TLS 1.3 with the sha256 it computed"
  else
    fail "the TLS server's answer is not what it should compute: $(head -c 300 <<<"$answer")"
    kubectl -n "$NS" logs "erl-tls-$RUN" 2>&1 | tail -5 >&2 || true
  fi
else
  fail "the Erlang TLS server did not become Ready, or the client pod did not start"
  kubectl -n "$NS" logs "erl-tls-$RUN" 2>&1 | tail -5 >&2 || true
fi

# 2. Distribution: a node in another pod with the same cookie, and (control)
# one with the wrong cookie.
pod "erl-a-$RUN" "" sh -c "exec erl -noshell -name a$RUN@\$POD_IP -setcookie $COOKIE -eval 'receive stop -> ok end.'"
if a_ip=$(ready_ip "erl-a-$RUN"); then
  out=""
  for _ in 1 2 3 4 5 6; do # the node needs a moment to register with epmd
    out=$(run "erl-b-$RUN" "$a_ip" sh -c "ERL_FLAGS=\"-setcookie $COOKIE -name b$RUN@\$POD_IP\" exec escript /app/peer.escript")
    grep -q '^connected ' <<<"$out" && break
    kubectl -n "$NS" delete pod "erl-b-$RUN" --wait=true --timeout=60s >/dev/null 2>&1 || true
    sleep 5
  done
  if [ "$(head -n1 <<<"$out")" = "0" ] && grep -q "^connected a$RUN@$a_ip same_hash=true$" <<<"$out"; then
    ok "two Erlang nodes in two pods connect over distribution with the same cookie, and erpc runs crypto on the other"
  else
    fail "the nodes did not connect, or the remote call did not answer: $(tail -n 5 <<<"$out" | tr '\n' ' ')"
  fi
  out=$(run "erl-bad-$RUN" "$a_ip" sh -c "ERL_FLAGS=\"-setcookie wrong$COOKIE -name c$RUN@\$POD_IP\" exec escript /app/peer.escript")
  if [ "$(head -n1 <<<"$out")" = "0" ] && grep -q '^refused$' <<<"$out"; then
    ok "(control) a node with the wrong cookie is refused"
  else
    fail "(control) a node with the wrong cookie was not refused: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
  fi
else
  fail "the first Erlang node did not become Ready"
  kubectl -n "$NS" logs "erl-a-$RUN" 2>&1 | tail -5 >&2 || true
fi

# 3. crypto and ssl.
out=$(run "erl-crypto-$RUN" "" escript /app/crypto.escript)
if [ "$(head -n1 <<<"$out")" = "0" ] && grep -q '^crypto ok: OpenSSL 3' <<<"$out"; then
  ok "crypto runs on UBI's OpenSSL 3 and ssl offers TLS 1.3: $(grep '^crypto ok' <<<"$out" | cut -c12-)"
else
  fail "the crypto checks did not pass: $(tail -n 5 <<<"$out" | tr '\n' ' ')"
fi

# Control: code that raises.
out=$(run "erl-raise-$RUN" "" erl -noshell -eval "erlang:error(control_raised_$RUN)")
if [ "$(head -n1 <<<"$out")" = "1" ] && grep -q "control_raised_$RUN" <<<"$out"; then
  ok "(control) code that raises exits 1 with its error"
else
  fail "(control) code that raises did not exit 1 with its error: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
fi

[ "$failures" -eq 0 ] || {
  echo "erlang functional test: $failures case(s) failed" >&2
  exit 1
}
echo "erlang functional test: all cases passed"
