#!/usr/bin/env bash
# Functional test for java-jre (ADR-010): what a Java runtime is for, in the
# image under test, under restricted pod security (an arbitrary UID,
# read-only root filesystem with an empty /tmp, no capabilities, no route to
# the internet).
#
# A JRE has no javac: a builder pod of a JDK (OPENJDK_BUILDER_IMAGE,
# test-pins.env) compiles the programs in src/ into jars, which this test
# copies into the smoke test's pod (TEST_POD, the image running its own web
# server). There:
#   - java -jar runs a program (a record, a stream, SHA-256), and java -cp
#     runs it from the same jar;
#   - https: a second pod of the image serves https with a certificate from
#     a test CA it makes with keytool, for its Service's name. The image's
#     cacerts is the system's and holds the public CAs; with the test CA
#     added to a copy of it, java's HTTP client fetches the page.
# Controls: a jar whose Main-Class is missing does not run; a program that
# throws makes java exit non-zero; and without the test CA the same fetch is
# refused (PKIX path building failed).
# Everything it makes carries a suffix unique to this run, so it can run
# again in the same namespace (scripts/smoke-test.sh does, T.2, SA-9845).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:?TEST_POD must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
BUILDER=${OPENJDK_BUILDER_IMAGE:?OPENJDK_BUILDER_IMAGE must be set (images/java-jre/test-pins.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
SRC=$(cd "$(dirname "$0")/src" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

RUN=$(date +%s)$RANDOM
W=/tmp/jre-$RUN
TLS=tls-$RUN
BUILD=jdk-builder-$RUN
JARS=$(mktemp -d)
# SHA-256 of "stakater", which Hello prints.
SHA=2e4ba0d46dc3b4c837b02c6085c365f07f5290ad535e89d22b2d73e1396a517d
fails=0
ok() { echo "ok   - $*"; }
not_ok() {
  echo "not ok - $*" >&2
  fails=$((fails + 1))
}
cleanup() {
  kubectl -n "$NS" delete pod "$TLS" "$BUILD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete service "$TLS" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "java-jars-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" exec "$POD" -- rm -rf "$W" >/dev/null 2>&1 || true
  rm -rf "$JARS"
}
trap cleanup EXIT

restricted_pod() { # <name> <image> <bash script> [configmap]: a pod under restricted pod security, /tmp empty
  jq -n --arg name "$1" --arg image "$2" --arg script "$3" --arg cm "${4:-}" --arg uid "$uid" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { app: $name, "stakater.com/no-internet": "true" } },
    spec: { restartPolicy: "Never", terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      containers: [ ({ name: "main", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", $script ],
        volumeMounts: ([ { name: "tmp", mountPath: "/tmp" } ]
          + (if $cm == "" then [] else [ { name: "jars", mountPath: "/jars", readOnly: true } ] end)),
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } }
        + (if $cm == "" then {} else { readinessProbe: { tcpSocket: { port: 8443 }, periodSeconds: 2, failureThreshold: 60 } } end)) ],
      volumes: ([ { name: "tmp", emptyDir: {} } ]
        + (if $cm == "" then [] else [ { name: "jars", configMap: { name: $cm } } ] end)) } }' |
    kubectl -n "$NS" apply -f - >/dev/null
}
# bounded runs its command in the background, where bash gives it /dev/null
# as stdin: so a file is handed to kubectl exec by a redirection of its own.
exec_stdin() { # <pod> <file> <command...>: kubectl exec with the file as stdin, bounded
  local pod=$1 file=$2
  shift 2
  # shellcheck disable=SC2016 # the inner bash expands them
  bounded "$((TIMEOUT * 2))" bash -c 'f=$1; shift; exec "$@" <"$f"' _ "$file" kubectl -n "$NS" exec -i "$pod" -- "$@"
}
in_pod() { # <pod> <script>: run a bash script in a pod, bounded; prints its output
  printf '%s\n' "$2" >"$JARS/script.sh"
  exec_stdin "$1" "$JARS/script.sh" bash -s 2>&1 || true
}
has() { # <output> <line> <what it proves>
  if grep -qxF "$2" <<<"$1"; then ok "$3"; else not_ok "$3 (no line '$2' in: $(tr '\n' '|' <<<"$1" | cut -c1-600))"; fi
}

# The jars, compiled by the builder: app.jar runs Hello; fail.jar runs Fail;
# nomain.jar names a Main-Class it does not hold; tls.jar holds the https
# server and client.
restricted_pod "$BUILD" "$BUILDER" 'trap "exit 0" TERM; while :; do sleep 1; done'
kubectl -n "$NS" wait --for=condition=Ready "pod/$BUILD" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  echo "not ok - the builder pod ($BUILDER) did not become ready" >&2
  exit 1
}
for f in "$SRC"/*.java; do
  exec_stdin "$BUILD" "$f" bash -c "mkdir -p /tmp/b && cat >'/tmp/b/${f##*/}' && [ -s '/tmp/b/${f##*/}' ]"
done
out=$(in_pod "$BUILD" "cd /tmp/b || exit 1
javac --release 25 -d app Hello.java && jar --create --file app.jar --main-class Hello -C app . &&
javac --release 25 -d fail Fail.java && jar --create --file fail.jar --main-class Fail -C fail . &&
printf 'Main-Class: NoSuchMain\n' >nomain.mf && jar --create --file nomain.jar --manifest nomain.mf -C app . &&
javac --release 25 -d tls TlsServer.java TlsClient.java && jar --create --file tls.jar -C tls . && echo 'jars built'")
grep -qx 'jars built' <<<"$out" || {
  echo "not ok - the builder could not make the jars: $out" >&2
  exit 1
}
for j in app fail nomain tls; do
  bounded "$TIMEOUT" kubectl -n "$NS" exec "$BUILD" -- cat "/tmp/b/$j.jar" >"$JARS/$j.jar" || true
  [ -s "$JARS/$j.jar" ] || {
    echo "not ok - could not read $j.jar from the builder" >&2
    exit 1
  }
done
ok "a JDK pod compiled the programs into jars (app, fail, nomain, tls)"

# The jars, into the smoke pod's /tmp.
for j in app fail nomain tls; do
  if ! exec_stdin "$POD" "$JARS/$j.jar" bash -c "mkdir -p '$W' && cat >'$W/$j.jar' && [ -s '$W/$j.jar' ]"; then
    echo "not ok - could not copy $j.jar into pod $POD" >&2
    exit 1
  fi
done
ok "the jars are in $POD:$W"

# java -jar and java -cp; and the controls.
out=$(in_pod "$POD" "cd '$W' || exit 1
java -jar app.jar jar
java -cp app.jar Hello classpath
java -XshowSettings:properties -version 2>&1 | grep -q 'java.vm.specification.version = 25' && echo 'runtime 25'
[ ! -e \"\$JAVA_HOME/bin/javac\" ] && echo 'no javac'
java -jar nomain.jar >nomain.log 2>&1; echo \"nomain rc=\$?\"
grep -q 'NoSuchMain' nomain.log && echo 'nomain named=yes'
java -jar fail.jar >fail.log 2>&1; echo \"fail rc=\$?\"
grep -q 'IllegalStateException: functional-test-expected-failure' fail.log && echo 'fail exception=yes'")
has "$out" "hello jar sum=5050 sha256=$SHA java=25" "java -jar runs a program"
has "$out" "hello classpath sum=5050 sha256=$SHA java=25" "java -cp runs the same program from the jar"
has "$out" "runtime 25" "the runtime is Java 25"
has "$out" "no javac" "it is a runtime: there is no javac"
has "$out" "nomain rc=1" "control: java exits 1 on a jar whose Main-Class is missing"
has "$out" "nomain named=yes" "control: java names the missing main class"
has "$out" "fail rc=1" "control: java exits 1 when the program throws"
has "$out" "fail exception=yes" "control: java reports the exception the program threw"

# https from a server in the namespace, with a certificate from a test CA.
kubectl -n "$NS" create configmap "java-jars-$RUN" --from-file="$JARS/tls.jar" >/dev/null
restricted_pod "$TLS" "$IMAGE" "set -e; k=/tmp/k; mkdir -p \$k; p=changeit; cd \$k
keytool -genkeypair -alias ca -dname CN=functional-test-ca -keyalg EC -groupname secp256r1 -ext bc:c -validity 2 -keystore ca.p12 -storepass \$p
keytool -exportcert -rfc -alias ca -keystore ca.p12 -storepass \$p >ca.pem
keytool -genkeypair -alias server -dname CN=$TLS -keyalg EC -groupname secp256r1 -validity 2 -keystore server.p12 -storepass \$p
keytool -certreq -alias server -keystore server.p12 -storepass \$p | keytool -gencert -rfc -alias ca -keystore ca.p12 -storepass \$p -ext san=dns:$TLS -ext eku=serverAuth -validity 2 >server.pem
keytool -importcert -noprompt -alias ca -file ca.pem -keystore server.p12 -storepass \$p
keytool -importcert -noprompt -alias server -file server.pem -keystore server.p12 -storepass \$p
cat ca.pem
exec java -cp /jars/tls.jar TlsServer \$k/server.p12 \$p tls-body-$TLS" "java-jars-$RUN"
jq -n --arg name "$TLS" '{ apiVersion: "v1", kind: "Service", metadata: { name: $name },
  spec: { selector: { app: $name }, ports: [ { port: 8443, targetPort: 8443 } ] } }' | kubectl -n "$NS" apply -f - >/dev/null
if kubectl -n "$NS" wait --for=condition=Ready "pod/$TLS" --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
  ok "a pod of the image serves https with a certificate from a test CA it made with keytool"
else
  not_ok "the https server pod did not become ready: $(kubectl -n "$NS" logs "$TLS" --tail=5 2>&1 | tr '\n' '|')"
fi
ca=$(kubectl -n "$NS" logs "$TLS" 2>/dev/null | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')
printf '%s\n' "$ca" >"$JARS/ca.pem"
if [ -n "$ca" ] && exec_stdin "$POD" "$JARS/ca.pem" bash -c "cat >'$W/ca.pem' && [ -s '$W/ca.pem' ]"; then
  ok "the test CA's certificate is in $POD"
else
  not_ok "the test CA's certificate could not be read from the server pod"
fi
url="https://$TLS:8443/"
out=$(in_pod "$POD" "cd '$W' || exit 1
echo \"cacerts=\$(readlink -f \"\$JAVA_HOME/lib/security/cacerts\")\"
n=\$(keytool -list -cacerts -storepass changeit 2>/dev/null | grep -c trustedCertEntry); [ \"\$n\" -ge 100 ] && echo 'cacerts entries>=100'
cp \"\$JAVA_HOME/lib/security/cacerts\" trust && chmod u+w trust
keytool -importcert -noprompt -alias functional-test-ca -file ca.pem -keystore trust -storepass changeit >/dev/null 2>&1 && echo 'ca imported'
java -cp tls.jar TlsClient '$url' >untrusted.log 2>&1; echo \"untrusted rc=\$?\"
grep -q 'PKIX path building failed' untrusted.log && echo 'untrusted pkix=yes'
java -Djavax.net.ssl.trustStore=trust -Djavax.net.ssl.trustStorePassword=changeit -cp tls.jar TlsClient '$url'")
has "$out" "cacerts=/etc/pki/ca-trust/extracted/java/cacerts" "the image's cacerts is the system's trust store"
has "$out" "cacerts entries>=100" "the image's cacerts holds the public CAs (100 or more)"
has "$out" "ca imported" "keytool adds the test CA to a copy of cacerts"
has "$out" "status=200 body=tls-body-$TLS" "java's HTTP client fetches https from the server, trusting the test CA"
has "$out" "untrusted rc=1" "control: without the test CA the fetch fails"
has "$out" "untrusted pkix=yes" "control: it fails on the certificate (PKIX path building failed)"

[ "$fails" -eq 0 ] || {
  echo "java-jre functional test: $fails failed" >&2
  exit 1
}
echo "java-jre functional test: all passed"
