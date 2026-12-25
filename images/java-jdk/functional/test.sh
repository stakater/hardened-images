#!/usr/bin/env bash
# Functional test for java-jdk (ADR-010): what a JDK is for, in the image
# under test, under restricted pod security (an arbitrary UID, read-only root
# filesystem with an empty /tmp, no capabilities, no route to the internet).
#
# In the smoke test's pod (TEST_POD, the image running its own web server):
#   - javac compiles a program (a record, a stream, SHA-256) and java runs
#     it, from classes, from its source (the source launcher) and from a jar
#     made with jar; jlink makes a runtime of java.base alone, which runs it;
#   - https: a second pod of the image serves https with a certificate from
#     a test CA it makes with keytool, for its Service's name. The image's
#     cacerts is the system's and holds the public CAs; with the test CA
#     added to a copy of it, java's HTTP client fetches the page.
# Controls: a program that does not compile makes javac fail; a program that
# throws makes java exit non-zero; and without the test CA the same fetch is
# refused (PKIX path building failed).
# Everything it makes carries a suffix unique to this run, so it can run
# again in the same namespace (scripts/smoke-test.sh does, T.2, SA-9845).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:?TEST_POD must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
SRC=$(cd "$(dirname "$0")/src" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

RUN=$(date +%s)$RANDOM
W=/tmp/jdk-$RUN
TLS=tls-$RUN
TMPD=$(mktemp -d)
# SHA-256 of "stakater", which Hello prints.
SHA=2e4ba0d46dc3b4c837b02c6085c365f07f5290ad535e89d22b2d73e1396a517d
fails=0
ok() { echo "ok   - $*"; }
not_ok() {
  echo "not ok - $*" >&2
  fails=$((fails + 1))
}
cleanup() {
  kubectl -n "$NS" delete pod "$TLS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete service "$TLS" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "java-src-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" exec "$POD" -- rm -rf "$W" >/dev/null 2>&1 || true
  rm -rf "$TMPD"
}
trap cleanup EXIT

# bounded runs its command in the background, where bash gives it /dev/null
# as stdin: so a file is handed to kubectl exec by a redirection of its own.
exec_stdin() { # <pod> <file> <command...>: kubectl exec with the file as stdin, bounded
  local pod=$1 file=$2
  shift 2
  # shellcheck disable=SC2016 # the inner bash expands them
  bounded "$((TIMEOUT * 2))" bash -c 'f=$1; shift; exec "$@" <"$f"' _ "$file" kubectl -n "$NS" exec -i "$pod" -- "$@"
}
in_pod() { # <script>: run a bash script in the smoke pod, bounded; prints its output
  printf '%s\n' "$1" >"$TMPD/script.sh"
  exec_stdin "$POD" "$TMPD/script.sh" bash -s 2>&1 || true
}
has() { # <output> <line> <what it proves>
  if grep -qxF "$2" <<<"$1"; then ok "$3"; else not_ok "$3 (no line '$2' in: $(tr '\n' '|' <<<"$1" | cut -c1-600))"; fi
}

# The programs, into the smoke pod's /tmp.
for f in "$SRC"/*.java; do
  if ! exec_stdin "$POD" "$f" bash -c "mkdir -p '$W' && cat >'$W/${f##*/}' && [ -s '$W/${f##*/}' ]"; then
    echo "not ok - could not copy ${f##*/} into pod $POD" >&2
    exit 1
  fi
done
ok "the programs are in $POD:$W"

# javac, java, the source launcher, jar and jlink.
out=$(in_pod "cd '$W' || exit 1
javac -d out Hello.java && echo 'javac rc=0'
java -cp out Hello classes
java Hello.java source
jar --create --file app.jar --main-class Hello -C out . && java -jar app.jar jar
jlink --add-modules java.base --strip-java-debug-attributes --no-header-files --no-man-pages --output rt && rt/bin/java -cp out Hello jlink && rt/bin/java --list-modules | sed -e 's/@.*//' -e 's/^/module /'")
has "$out" "javac rc=0" "javac compiles a program"
has "$out" "hello classes sum=5050 sha256=$SHA java=25" "java runs the compiled classes"
has "$out" "hello source sum=5050 sha256=$SHA java=25" "java runs the program from its source (the source launcher)"
has "$out" "hello jar sum=5050 sha256=$SHA java=25" "jar makes an executable jar, which java -jar runs"
has "$out" "hello jlink sum=5050 sha256=$SHA java=25" "jlink makes a runtime of java.base, which runs the program"
if [ "$(grep -c '^module ' <<<"$out")" = 1 ] && grep -qx 'module java.base' <<<"$out"; then
  ok "the jlinked runtime holds java.base alone"
else
  not_ok "the jlinked runtime should hold java.base alone"
fi

# Controls: javac refuses a program that does not compile; java exits
# non-zero when the program throws.
out=$(in_pod "cd '$W' || exit 1
javac -d bad Broken.java >broken.log 2>&1; echo \"broken rc=\$?\"
grep -q 'Broken.java:[0-9]*: error:' broken.log && echo 'broken error=yes'
javac -d out Fail.java && { java -cp out Fail >fail.log 2>&1; echo \"fail rc=\$?\"; }
grep -q 'IllegalStateException: functional-test-expected-failure' fail.log && echo 'fail exception=yes'")
has "$out" "broken rc=1" "control: javac exits 1 on a program that does not compile"
has "$out" "broken error=yes" "control: javac names the compile error"
has "$out" "fail rc=1" "control: java exits 1 when the program throws"
has "$out" "fail exception=yes" "control: java reports the exception the program threw"

# https from a server in the namespace, with a certificate from a test CA.
kubectl -n "$NS" create configmap "java-src-$RUN" --from-file="$SRC/TlsServer.java" >/dev/null
jq -n --arg name "$TLS" --arg image "$IMAGE" --arg uid "$uid" --arg cm "java-src-$RUN" '{
  apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { app: $name, "stakater.com/no-internet": "true" } },
    spec: { restartPolicy: "Never", terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      containers: [ { name: "tls", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", ("set -e; k=/tmp/k; mkdir -p $k; p=changeit; cd $k
keytool -genkeypair -alias ca -dname CN=functional-test-ca -keyalg EC -groupname secp256r1 -ext bc:c -validity 2 -keystore ca.p12 -storepass $p
keytool -exportcert -rfc -alias ca -keystore ca.p12 -storepass $p >ca.pem
keytool -genkeypair -alias server -dname CN=" + $name + " -keyalg EC -groupname secp256r1 -validity 2 -keystore server.p12 -storepass $p
keytool -certreq -alias server -keystore server.p12 -storepass $p | keytool -gencert -rfc -alias ca -keystore ca.p12 -storepass $p -ext san=dns:" + $name + " -ext eku=serverAuth -validity 2 >server.pem
keytool -importcert -noprompt -alias ca -file ca.pem -keystore server.p12 -storepass $p
keytool -importcert -noprompt -alias server -file server.pem -keystore server.p12 -storepass $p
cat ca.pem
exec java /src/TlsServer.java $k/server.p12 $p tls-body-" + $name) ],
        readinessProbe: { tcpSocket: { port: 8443 }, periodSeconds: 2, failureThreshold: 60 },
        volumeMounts: [ { name: "src", mountPath: "/src", readOnly: true }, { name: "tmp", mountPath: "/tmp" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ],
      volumes: [ { name: "src", configMap: { name: $cm } }, { name: "tmp", emptyDir: {} } ] } },
  { apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { app: $name }, ports: [ { port: 8443, targetPort: 8443 } ] } } ] }' |
  kubectl -n "$NS" apply -f - >/dev/null
if kubectl -n "$NS" wait --for=condition=Ready "pod/$TLS" --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
  ok "a pod of the image serves https with a certificate from a test CA it made with keytool"
else
  not_ok "the https server pod did not become ready: $(kubectl -n "$NS" logs "$TLS" --tail=5 2>&1 | tr '\n' '|')"
fi
ca=$(kubectl -n "$NS" logs "$TLS" 2>/dev/null | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')
printf '%s\n' "$ca" >"$TMPD/ca.pem"
if [ -n "$ca" ] && exec_stdin "$POD" "$TMPD/ca.pem" bash -c "cat >'$W/ca.pem' && [ -s '$W/ca.pem' ]"; then
  ok "the test CA's certificate is in $POD"
else
  not_ok "the test CA's certificate could not be read from the server pod"
fi
url="https://$TLS:8443/"
out=$(in_pod "cd '$W' || exit 1
echo \"cacerts=\$(readlink -f \"\$JAVA_HOME/lib/security/cacerts\")\"
n=\$(keytool -list -cacerts -storepass changeit 2>/dev/null | grep -c trustedCertEntry); [ \"\$n\" -ge 100 ] && echo 'cacerts entries>=100'
cp \"\$JAVA_HOME/lib/security/cacerts\" trust && chmod u+w trust
keytool -importcert -noprompt -alias functional-test-ca -file ca.pem -keystore trust -storepass changeit >/dev/null 2>&1 && echo 'ca imported'
java TlsClient.java '$url' >untrusted.log 2>&1; echo \"untrusted rc=\$?\"
grep -q 'PKIX path building failed' untrusted.log && echo 'untrusted pkix=yes'
java -Djavax.net.ssl.trustStore=trust -Djavax.net.ssl.trustStorePassword=changeit TlsClient.java '$url'")
has "$out" "cacerts=/etc/pki/ca-trust/extracted/java/cacerts" "the image's cacerts is the system's trust store"
has "$out" "cacerts entries>=100" "the image's cacerts holds the public CAs (100 or more)"
has "$out" "ca imported" "keytool adds the test CA to a copy of cacerts"
has "$out" "status=200 body=tls-body-$TLS" "java's HTTP client fetches https from the server, trusting the test CA"
has "$out" "untrusted rc=1" "control: without the test CA the fetch fails"
has "$out" "untrusted pkix=yes" "control: it fails on the certificate (PKIX path building failed)"

[ "$fails" -eq 0 ] || {
  echo "java-jdk functional test: $fails failed" >&2
  exit 1
}
echo "java-jdk functional test: all passed"
