# What Stakater's Harbor chart needs

Story C.4 (`docs/planning/c4-harbor-chart.md` in
[stakater/hardened-images](https://github.com/stakater/hardened-images)). Not
published yet. The design choices, and why, are in the ledger,
`charts/harbor-config/chart.yaml`.

This is Harbor's config chart: what Harbor needs from other products, beside
the product chart `charts/harbor`. Install it first, in the same namespace.

| What | Made from | Needs on the cluster |
|---|---|---|
| The address with TLS | a Route per path (`expose.type: route`) or an Ingress (`ingress`): `/api/`, `/service/`, `/v2/`, `/c/` to Harbor's core, the rest to its portal; edge TLS, HTTP redirected | OpenShift 4.19 or later for a Route with your certificate (`externalCertificate`); an ingress controller for an Ingress |
| The certificate | a cert-manager `Certificate` for `host` (`tls.source: certManager`), or your `kubernetes.io/tls` Secret (`secret`), or the router's own (`routerDefault`, Route only) | cert-manager, for `certManager` |
| PostgreSQL | a CloudNativePG `Cluster` of three on the factory's PostgreSQL 17, one per node, with the database `registry` owned by `harbor` | CloudNativePG |
| Its backups | the Barman Cloud plugin: WAL continuously and a base backup daily (and one at install) to `database.backup.destinationPath`, the keys from `database.backup.existingSecret` | the Barman Cloud plugin |
| Projects and robot accounts | a Job, once Harbor is healthy: each project of `bootstrap.projects`, each system robot of `bootstrap.robots` with its access (pull only by default) and the secret from its own Secret | nothing |

## Then the cache

The chart has no dependencies (ADR-012 rule 37), so Harbor's cache is its own
release of `charts/redis` on the factory's Valkey, with Sentinel:

```yaml
# helm install harbor-cache charts/redis/chart -f cache.yaml
fullnameOverride: harbor-cache
image:
  flavor: valkey
  repository: stakater/ubi/valkey
  digest: sha256:<the approved digest>
sentinel:
  # Harbor sends no password to Sentinel.
  anonymousDiscovery: true
auth:
  existingSecret: harbor-cache-users   # keys admin, app, probe, replication, sentinel
# Its NetworkPolicy admits only its own pods and those labelled
# harbor-cache-client: let Harbor's parts in (the harbor release's label).
networkPolicy:
  extraFrom:
    - podSelector:
        matchLabels:
          app.kubernetes.io/instance: harbor
```

## Then Harbor

`helm install` prints what to give `charts/harbor`; with the release name
`harbor-config`:

```yaml
externalURL: https://registry.example.com
database:
  host: harbor-config-db-rw
  existingSecret: harbor-config-db-app
redis:
  addr: harbor-cache-sentinel-0.harbor-cache-sentinel-headless:26379,harbor-cache-sentinel-1.harbor-cache-sentinel-headless:26379,harbor-cache-sentinel-2.harbor-cache-sentinel-headless:26379
  sentinelMasterSet: mymaster
  username: app
  existingSecret: harbor-cache-users
  existingSecretKey: app
storage:
  s3:
    bucket: harbor
    regionendpoint: https://s3.openshift-storage.svc
    existingSecret: harbor-bucket
```

## Robot accounts

Each robot's secret is yours: a Secret with the key `secret` (or
`secretKey`), 8 to 128 characters with an upper and a lower case letter and a
digit. The Job sets it in Harbor at every run, so rotating it is changing the
Secret and running the Job again (a change of `bootstrap` values makes a new
Job; or delete the finished Job and upgrade the release). A robot whose
projects or access change gets them at the next run.

## What is tested

- `make verify`: the chart rules (`scripts/check-chart.sh`, kubeconform with
  the CRDs' schemas), the strict schema, the unit tests
  (`charts/harbor-config/tests/unit`), the bootstrap script's tests
  (`charts/harbor-config/tests/scripts`, against a fake Harbor API).
- The chart test's `harbor-ha` scenario, on kind in every pull request that
  changes either chart (`images/harbor-core/image.yaml`, `charts:`): the
  operators, the cache and this chart installed, then `charts/harbor` on them;
  Harbor's functional test, and
  `charts/harbor-config/tests/chart-test/ha-checks.sh`: the bootstrap's
  projects and robot, the robot pulling and refused a push and another
  project, the WAL archived and a base backup completed, and Harbor healthy
  after a switchover of the database.
