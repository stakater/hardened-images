# harbor-config: Harbor's day-2 configuration

Story C.4 (`docs/planning/c4-harbor-chart.md` in
[stakater/hardened-images](https://github.com/stakater/hardened-images),
"The split"). The design choices are in the ledger, `charts/harbor-config/chart.yaml`.

This is Harbor's config chart (the internal handbook's ADR-0087): what you
configure inside a running Harbor, applied by a Job through Harbor's API. It
installs nothing Harbor runs on. Those are their own releases, installed
first:

| What | Chart |
|---|---|
| PostgreSQL | `charts/cloudnative-postgres-instance` (database `registry`, owner `harbor`) |
| The cache | `charts/redis`, `image.flavor: valkey`, Sentinel, `sentinel.anonymousDiscovery: true` |
| Harbor, its Route or Ingress and certificate | `charts/harbor` (`expose.type`, `tls`) |

## What it applies

- `projects`: each project, private unless `public: true`.
- `robotAccounts`: system robot accounts that never expire, each with its
  permissions (project, resource and action; pull only is
  `{ resource: repository, action: pull }`), and its secret from a Secret you
  own (`secretRef`), so Harbor generates none and a second run changes
  nothing. Every permission of one robot takes the same access.

The keys follow the resources of Harbor's Crossplane provider
(`globallogicuki/provider-harbor`: `Project`, `RobotAccount`), which is not
used: it fails the factory's admission (no release, one maintainer). A later
switch to it changes the engine, not these values.

The Job logs in as admin from the harbor chart's `<fullname>-internal` Secret
(or `harbor.adminSecret`), waits for Harbor to be healthy
(`bootstrap.waitSeconds`), and runs again for each new configuration.

```yaml
harbor:
  fullname: harbor
projects:
  - name: products
robotAccounts:
  - name: customer-a
    permissions:
      - kind: project
        namespace: products
        access:
          - { resource: repository, action: pull }
    secretRef:
      name: customer-a-robot
```
