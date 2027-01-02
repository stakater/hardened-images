#!/usr/bin/env bash
# The chart test's harbor-ha scenario (story C.4 step 4): charts/harbor
# installed after harbor-config, as in production, by images/harbor-core's
# charts entry harbor-ha (its preInstall runs this, in the test's namespace,
# under its restrictions: no route to the internet, the arbitrary UID).
#   1. The operators harbor-config needs, as the Barman Cloud plugin's own
#      smoke test brings them up (images/plugin-barman-cloud/smoke/deploy.sh):
#      cert-manager (a fixture), the factory's CloudNativePG and the factory's
#      Barman Cloud plugin and sidecar, each the newest on the approved list,
#      from upstream's manifests at the commits our images pin;
#   2. S3 (SeaweedFS, charts/harbor/tests/chart-test/fixtures.sh) with the
#      buckets harbor (images) and harbor-backups (the database's backups);
#   3. the cache: a release of charts/redis, <release>-cache, on the factory's
#      Valkey (image.flavor valkey), Sentinel, anonymous discovery for Harbor,
#      its NetworkPolicy admitting Harbor's pods (the release's instance label),
#      its users Secret made here (admin, app, probe, replication, sentinel);
#   4. the database, <release>-db: charts/cnpg-cluster
#      (db-values.yaml), a CloudNativePG Cluster of three on the factory's
#      PostgreSQL 17, WAL and a base backup to S3 by the plugin;
#   5. Crossplane and provider-upjet-harbor (scripts/xpkg-smoke.sh);
#   6. harbor-config, <release>-config (ha-values.yaml): day-2 only, as the
#      provider's resources: a private and a public project and a pull-only
#      robot, whose secret is made here.
# (The split of 2027-01-02: the database is its own release, the Route and
# certificate are charts/harbor's.)
# HARBOR_DB_INSTANCES sets the database's instances (harbor-restore: one, so a
# recovery fits in the re-test's time). Waits for the database to be healthy.
# harbor itself is the chart under test
# (chart-deploy.sh installs it after this). ha-cleanup.sh undoes 1.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
RELEASE=${CHART_RELEASE:?CHART_RELEASE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
HELM=${HELM:-helm}
# The plugin's deploy calls helm by name.
case "$HELM" in */*) PATH="$(dirname "$HELM"):$PATH" ;; esac
export PATH
die() {
  echo "harbor-ha: $*" >&2
  exit 1
}
rand() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$1"; }
secret_once() { # <name> <key>=<value>...: made once; a second run keeps it
  local name=$1 kv args=()
  shift
  kubectl -n "$NS" get secret "$name" >/dev/null 2>&1 && return 0
  for kv in "$@"; do args+=(--from-literal="$kv"); done
  kubectl -n "$NS" create secret generic "$name" "${args[@]}" >/dev/null
}

# 1. cert-manager, CloudNativePG, the Barman Cloud plugin.
plugin=$("$ROOT/scripts/approved.sh" newest plugin-barman-cloud) || die "no approved plugin-barman-cloud"
sidecar=$("$ROOT/scripts/approved.sh" newest plugin-barman-cloud-sidecar) || die "no approved plugin-barman-cloud-sidecar"
commit=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/images/plugin-barman-cloud/image.yaml" | jq -r '.upstream.commit')
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
curl -fsSL "https://raw.githubusercontent.com/cloudnative-pg/plugin-barman-cloud/$commit/manifest.yaml" -o "$src/manifest.yaml" ||
  die "could not fetch the Barman Cloud plugin's manifest at $commit"
(
  load_image_pins "$ROOT/images/plugin-barman-cloud"
  TEST_IMAGE=$plugin TEST_SOURCE=$src BARMAN_CLOUD_SIDECAR_IMAGE=$sidecar "$ROOT/images/plugin-barman-cloud/smoke/deploy.sh"
) | sed 's/$/ (harbor-config fixture)/' || die "the operators harbor-config needs did not come up"

# 2. S3.
HARBOR_FIXTURES=s3 HARBOR_BUCKETS="harbor harbor-backups" "$ROOT/charts/harbor/tests/chart-test/fixtures.sh"

# 3. The cache: charts/redis on Valkey, Sentinel.
secret_once "$RELEASE-cache-users" "admin=$(rand 24)" "app=$(rand 24)" "probe=$(rand 24)" "replication=$(rand 24)" "sentinel=$(rand 24)"
valkey=$("$ROOT/scripts/approved.sh" newest valkey) || die "no approved valkey"
"$HELM" upgrade --install "$RELEASE-cache" "$ROOT/charts/redis/chart" --namespace "$NS" \
  --set image.flavor=valkey --set-string image.registry="${valkey%%/*}" \
  --set-string image.repository="$(sed 's#^[^/]*/##; s#@.*##' <<<"$valkey")" --set-string image.digest="${valkey#*@}" \
  --set-string fullnameOverride="$RELEASE-cache" --set sentinel.anonymousDiscovery=true --set-string auth.existingSecret="$RELEASE-cache-users" \
  --set-json "networkPolicy.extraFrom=[{\"podSelector\":{\"matchLabels\":{\"app.kubernetes.io/instance\":\"$RELEASE\"}}}]" \
  --post-renderer "$ROOT/scripts/chart-postrender.sh" --wait --timeout "$((TIMEOUT * 4))s" >/dev/null ||
  die "the cache (charts/redis on Valkey, Sentinel) did not come up"
echo "ok   - the cache is up: charts/redis on $valkey, three Sentinels"

# 4. Harbor's database: a release of charts/cnpg-cluster,
# <release>-db (db-values.yaml): three instances, WAL and a base backup to S3
# by the plugin. On OpenShift, the test's own CA too (a self-signed Issuer,
# then a CA Issuer, in the namespace): charts/harbor's Route takes its
# certificate from it (the entry's openshiftValues).
if kubectl get --raw /apis/route.openshift.io/v1 >/dev/null 2>&1; then
  kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not make the test's own CA"
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: { name: $RELEASE-selfsigned }
spec: { selfSigned: {} }
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: $RELEASE-test-ca }
spec:
  isCA: true
  commonName: $RELEASE test CA
  secretName: $RELEASE-test-ca
  privateKey: { algorithm: ECDSA, size: 256 }
  issuerRef: { name: $RELEASE-selfsigned, kind: Issuer, group: cert-manager.io }
---
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: { name: $RELEASE-test-ca }
spec: { ca: { secretName: $RELEASE-test-ca } }
YAML
  kubectl -n "$NS" wait "certificates.cert-manager.io/$RELEASE-test-ca" --for=condition=Ready --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    die "the test's own CA ($RELEASE-test-ca) was not issued"
  echo "ok   - OpenShift: the test's own CA $RELEASE-test-ca is issued, for Harbor's Route"
fi
"$HELM" upgrade --install "$RELEASE-db" "$ROOT/charts/cnpg-cluster/chart" --namespace "$NS" \
  --values "$HERE/db-values.yaml" --set-string "inheritedMetadata.labels.stakater\.com/no-internet=true" \
  ${HARBOR_DB_INSTANCES:+--set instances=$HARBOR_DB_INSTANCES} \
  --post-renderer "$ROOT/scripts/chart-postrender.sh" --timeout "$((TIMEOUT * 2))s" >/dev/null ||
  die "the database chart (charts/cnpg-cluster) did not install"
if ! kubectl -n "$NS" wait "clusters.postgresql.cnpg.io/$RELEASE-db" --for=condition=Ready --timeout="$((TIMEOUT * 8))s" >/dev/null 2>&1; then
  kubectl -n "$NS" get clusters.postgresql.cnpg.io,pods -o wide >&2 || true
  die "the database ($RELEASE-db) did not become Ready"
fi
echo "ok   - the database $RELEASE-db is Ready: charts/cnpg-cluster on $("$ROOT/scripts/yaml-to-json.sh" "$ROOT/charts/cnpg-cluster/chart/values.yaml" | jq -r '.image | "\(.repository):\(.tag)"')"

# HARBOR_NO_CONFIG=1 (harbor-restore): no Crossplane, provider or
# harbor-config; the scenario is the database's, and its time is the
# re-test's limit.
if [ -n "${HARBOR_NO_CONFIG:-}" ]; then
  echo "ok   - harbor-config and its provider left out (HARBOR_NO_CONFIG: the restore scenario)"
  exit 0
fi

# 5. Crossplane and provider-upjet-harbor, the factory's builds, in the
# namespace, as the provider's own smoke test installs them
# (scripts/xpkg-smoke.sh: Crossplane from its pinned chart, the package
# through a registry in the namespace, run restricted). ha-cleanup.sh removes
# them.
prov=$("$ROOT/scripts/approved.sh" newest provider-upjet-harbor) || die "no approved provider-upjet-harbor"
pver=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/images/provider-upjet-harbor/image.yaml" | jq -r '.upstream.version')
"$ENGINE" pull "$prov" >/dev/null 2>&1 || die "could not pull $prov"
(
  load_image_pins "$ROOT/images/provider-upjet-harbor"
  TEST_IMAGE=$prov TEST_NAME=provider-upjet-harbor TEST_PACKAGE_TYPE=provider TEST_PACKAGE_VERSION=$pver \
    "$ROOT/scripts/xpkg-smoke.sh"
) 2>&1 | sed 's/$/ (harbor-config fixture)/' || die "Crossplane and provider-upjet-harbor did not come up"
echo "ok   - Crossplane and provider-upjet-harbor ($prov) are installed"

# 6. harbor-config: day-2 configuration (ha-values.yaml) as the provider's
# resources, which the provider applies once Harbor answers and its login
# Secret (harbor-provider) exists: the functional test makes it from the
# admin password charts/harbor generates (h1). Harbor itself is the chart
# under test, installed next by chart-deploy.sh.
secret_once customer-a-robot "secret=Rb$(rand 22)9"
"$HELM" upgrade --install "$RELEASE-config" "$ROOT/charts/harbor-config/chart" --namespace "$NS" \
  --values "$HERE/ha-values.yaml" --set-string harbor.fullname="$RELEASE" \
  --post-renderer "$ROOT/scripts/chart-postrender.sh" --timeout "$((TIMEOUT * 2))s" >/dev/null ||
  die "harbor-config did not install"
echo "ok   - harbor-config is installed: a ProviderConfig, two Projects and a robot Account"
