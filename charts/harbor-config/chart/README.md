# harbor-config: Harbor's day-2 configuration

Story C.4 (`docs/planning/c4-harbor-chart.md` in
[stakater/hardened-images](https://github.com/stakater/hardened-images),
"The split"). The design choices are in the ledger, `charts/harbor-config/chart.yaml`.

This is Harbor's config chart (the internal handbook's ADR-0087): what you
configure inside a running Harbor, as the resources of Harbor's Crossplane
provider, `crossplane-contrib/provider-upjet-harbor` (the factory's build;
the owner, 2027-01-02: "move harbor-config to CRs"). The provider applies
them through Harbor's API. This chart installs nothing Harbor runs on, and no
pod of its own. Install first:

| What | Chart or package |
|---|---|
| PostgreSQL | `charts/cnpg-cluster` (database `registry`, owner `harbor`) |
| The cache | `charts/redis`, `image.flavor: valkey`, Sentinel, `sentinel.anonymousDiscovery: true` |
| Harbor, its Route or Ingress and certificate | `charts/harbor` (`expose.type`, `tls`) |
| Crossplane and `provider-upjet-harbor` | the factory's builds (`ghcr.io/stakater/ubi/crossplane`, `ghcr.io/stakater/ubi/provider-upjet-harbor`) |

## What it makes

- A `ProviderConfig` (`harbor.m.crossplane.io`) with Harbor's address
  (`harbor.url`, default `http://<harbor.fullname>-core`) and the provider's
  login, a Secret of yours (`harbor.credentialsSecret`) holding
  `{"username": "admin", "password": "..."}`.
- A `Project` per entry of `projects`, private unless `public: true`.
- A robot `Account` (`robot.harbor.m.crossplane.io`) per entry of
  `robotAccounts`: system level, never expiring, its permissions per project
  with their own access, and its secret from a Secret you own (`secretRef`),
  so Harbor generates none.

```yaml
harbor:
  fullname: harbor
  credentialsSecret:
    name: harbor-provider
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
