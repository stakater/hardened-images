# Harbor on Stakater's hardened Harbor images

Story C.4 (`docs/planning/c4-harbor-chart.md` in
[stakater/hardened-images](https://github.com/stakater/hardened-images)). Not
published yet. The design choices, and why each differs from upstream's
chart, are in the ledger, `charts/harbor/chart.yaml`.

This is Harbor's product chart: the core, job service, portal and registry
(with its controller) and the Trivy adapter, two of each, and Harbor's exporter, on the factory's images by approved
digest, with no fixed UID, a read-only root filesystem and a NetworkPolicy.
It runs no database, cache or ingress of its own. Those come from
`harbor-config` (story C.4 step 4), or from you:

| What | Values | From |
|---|---|---|
| The address clients use | `externalURL` (required) | your Route or Ingress, with TLS |
| PostgreSQL | `database.host`, `database.existingSecret` (key `password`) | a CloudNativePG cluster |
| Redis or Valkey | `redis.addr` (`host:port`, or the Sentinels with `redis.sentinelMasterSet`), `redis.existingSecret` | `charts/redis` on Valkey, Sentinel |
| Object storage | `storage.s3.bucket`, `storage.s3.regionendpoint`, `storage.s3.existingSecret` (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) | an ObjectBucketClaim on OpenShift Data Foundation |
| A private CA (ODF's service CA) | `caBundleSecret` | a Secret of `.crt` files |

Every password is read from a Secret you name; none is taken in values.

## The chart's own keys

The keys Harbor's parts share are generated on the first install into
`<fullname>-internal` and kept (`helm.sh/resource-policy: keep`), so an
upgrade changes none of them. `helm template` and Argo CD cannot read an
earlier install, so there give your own Secret, `internal.existingSecret`,
with every key: `secretKey` (exactly 16 characters, the key Harbor
encrypts with), `CORE_SECRET`, `JOBSERVICE_SECRET`, `REGISTRY_HTTP_SECRET`,
`CSRF_KEY`, `REGISTRY_CREDENTIAL_PASSWORD`, `REGISTRY_HTPASSWD` (the htpasswd
line of user `harbor_registry_user` with that password), `tls.key` and
`tls.crt` (the token service's key pair), and `HARBOR_ADMIN_PASSWORD` unless
`admin.existingSecret` names another.

## What is tested

- `make verify`: the chart rules (`scripts/check-chart.sh`), the strict
  schema, the unit tests (`charts/harbor/tests/unit`), the helm test's script
  tests (`charts/harbor/tests/scripts`).
- The chart test, for each of the five Harbor images (`images/harbor-*`,
  `charts:`), on kind in every pull request that changes one: the chart
  installed under restricted pod security with no route to the internet,
  against PostgreSQL, Valkey and SeaweedFS's S3 in the namespace; its helm
  test; Harbor's functional test (push, pull, garbage collection, the
  portal, a wrong password and an anonymous push refused, the blobs in S3, a
  pull with a core and a registry pod deleted, the job logs in the
  database), twice; and the same with the image under test replaced by one
  that does nothing, which must fail.

## Air-gapped

The Trivy adapter downloads two databases, Trivy's vulnerability database
and its Java database, as OCI artifacts. By default (`trivy.dbRepository`,
`trivy.javaDBRepository`) from upstream's repositories, `mirror.gcr.io`
first, then `ghcr.io`: each is a list, tried in order (the adapter's
`SCANNER_TRIVY_DB_REPOSITORY` and `SCANNER_TRIVY_JAVA_DB_REPOSITORY`,
goharbor/harbor-scanner-trivy `pkg/etc/config.go` at v0.40.0, read
2026-12-31). A cluster with no route to the internet takes both from a
mirror it can reach (`ci/airgap-values.yaml`):

```yaml
trivy:
  dbRepository:
    - registry.stakater.io/mirror/trivy-db
  javaDBRepository:
    - registry.stakater.io/mirror/trivy-java-db
```

The mirror is kept current by copying `ghcr.io/aquasecurity/trivy-db:2` and
`ghcr.io/aquasecurity/trivy-java-db:1` into it (for example with `oras copy`)
at least daily (upstream publishes a new one several times a day). With
no mirror at all, set `skipUpdate`, `skipJavaDBUpdate` and `offlineScan`, and
the scans use what the adapter has, which goes stale.

