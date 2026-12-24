# Licences in one page

Every image here is someone else's software. Its licence says what we are
allowed to do with it. This page is the short version;
[licences.md](licences.md) has the detail.

Not legal advice. When in doubt, ask before you build.

## The three groups

| | Licences | In plain words |
|---|---|---|
| ✅ **Fine** | Apache-2.0, MIT, BSD, ISC, Zlib, Unicode-3.0 (ICU), CC0-1.0, OFL-1.1 (fonts), BSL-1.0 (Boost; not BUSL) | Use it, change it, ship it, sell it. Just keep the licence file and the credits |
| ⚠️ **Ask first** | MPL-2.0, PostgreSQL, LGPL, GPL, AGPL | Allowed, but you owe something back. A person at Stakater must say yes |
| ⛔ **Never** | BUSL, SSPL, Elastic License, "source-available", no licence file | Not allowed for what we do. Do not build it |

## What you owe, licence by licence

| Licence | You can | You must | You must not |
|---|---|---|---|
| **Apache-2.0, MIT, BSD, ISC, Zlib, Unicode-3.0, CC0-1.0, BSL-1.0** | Do almost anything, including sell it | Keep the licence file and the credits | Pretend the original project backs you |
| **PostgreSQL** | Same as above | Same as above | Same as above |
| **MPL-2.0** | Change it, ship it, sell it | Share the files **you changed** | Hide your changes to their files |
| **GPL** | Change it, ship it, sell it | Share the **whole** source of what you ship | Build it into closed software and ship that |
| **AGPL** | Everything GPL allows | Everything GPL requires. Plus: if you **change it and run it as a service**, let the users of that service get your version's source | Run a changed version as a service and keep the changes secret |
| **BUSL, SSPL, Elastic** | Read the code | — | Use it the way we would: ship it, or run it as a service |

## Three rules that cover most cases

1. **Keep the paperwork.** Every image carries the licence file and the credits.
   The pipeline does this for you.
2. **Our changes are public.** We only change dependency versions, and those
   changes live in this repository. That is what MPL, GPL and AGPL ask for.
3. **Run it next to your product, not inside it.** A component in its own
   container, talking over an API, keeps its licence to itself. Copying its code
   into your own product does not.

## Things that catch people out

- **The name is not included.** No licence lets us use a project's name or logo
  as our own. We say "Stakater build of X".
- **One repository can have two licences.** NetBird's client is BSD; its servers
  are AGPL. Check the part you are building.
- **Licences change, both ways.** Vault went from MPL to BUSL; Redis went to
  source-available and then added AGPLv3 again in Redis 8. Check the project's
  own licence page, at the version, before saying "allowed" or "not allowed",
  and write the date you checked ([licences.md](licences.md), "Check before
  you claim").
- **A Helm chart has its own licence.** Usually the project's, not always:
  Vault's chart is MPL while Vault is BUSL; NetBird's chart is BSD while its
  servers are AGPL. Record each wrapped chart's licence; one that is not in
  "Fine" needs a yes, like an image ([licences.md](licences.md), "Helm charts").
- **AGPL and customers.** Some companies do not allow AGPL software on their own
  systems. If a product installs an AGPL component at the customer's, make it
  optional.

## Who said yes to what

The sign-offs the checks read are in [licences.yaml](licences.yaml) (check-image rule 37); this table explains them.

| Software | Licence | Decision |
|---|---|---|
| The ten images built here | Apache-2.0 | ✅ Fine |
| PostgreSQL (from Red Hat) | PostgreSQL | ✅ Used from Red Hat |
| PostgreSQL, pgvector, pgaudit (built here, story D.2) | PostgreSQL | ⚠️ Approved by the owner, 2026-12-15 (SA-10362) |
| OpenBao | MPL-2.0 | ⚠️ Approved by the owner, 2026-11-28 |
| OpenBao's AWS KMS plugin (openbao-plugins) | MPL-2.0 | ⚠️ Same project and licence as OpenBao; added on the owner's decision, 2026-12-05 |
| RabbitMQ Cluster Operator (rabbitmq/cluster-operator) | MPL-2.0 | ⚠️ Approved by the owner, 2026-12-21 (SA-10601) |
| RabbitMQ Messaging Topology Operator (rabbitmq/messaging-topology-operator) | MPL-2.0 | ⚠️ Approved by the owner, 2026-12-21 (SA-10602) |
| NetBird servers | AGPL-3.0 | ⚠️ Approved by the owner, 2026-11-28 |
| NetBird dashboard | AGPL-3.0 | ⚠️ Approved by the owner, 2026-12-04 |
| Grafana Mimir (built here) | AGPL-3.0 | ⚠️ Approved by the owner, 2026-12-20 (SA-10467) |
| Grafana Loki (built here) | AGPL-3.0 | ⚠️ Approved by the owner, 2026-12-19 (SA-10464) |
| Grafana Tempo (built here) | AGPL-3.0 | ⚠️ Approved by the owner, 2026-12-19 (SA-10465) |
| Redis 8.12 (built here) | AGPL-3.0 (the AGPLv3 option of RSALv2, SSPLv1 or AGPLv3) | ⚠️ Approved by the owner, 2026-12-23 (SA-10461) |
| Redis 8.4 (built here) | AGPL-3.0 (the AGPLv3 option of RSALv2, SSPLv1 or AGPLv3) | ⚠️ Approved by the owner, 2026-12-23 (SA-10541) |
| NetBird client | BSD-3-Clause | ✅ Fine |
| Compiled into the Valkey modules: ICU 76.1 (valkey-search) | Unicode-3.0 (the ICU licence) | ✅ Fine: permissive, added to the group by the owner, 2026-12-09 |
| Compiled into the Valkey modules: zlib (valkey-search, through gRPC) | Zlib | ✅ Fine: permissive, added by the owner, 2026-12-09 |
| Compiled into the Valkey modules: HdrHistogram_c (valkey-search) | CC0-1.0 or BSD-2-Clause | ✅ Fine: permissive, added by the owner, 2026-12-09 |
| Bundled in Keycloak's web UI: Font Awesome's fonts | OFL-1.1 | ✅ Fine: permissive, added by the owner, 2026-12-17. The fonts may be shipped inside software, not sold on their own |
| Compiled into Redis 8: fpconv (`deps/fpconv`) | BSL-1.0 (Boost) | ✅ Fine: permissive, approved by the owner with story Q.2, 2026-12-21 (SA-10507) |
| Bundled in Keycloak, unchanged: MySQL's driver (GPL-2.0 with the Universal FOSS exception), MariaDB's driver and JFreeChart (LGPL), H2 (MPL-2.0 or EPL-1.0), Nashorn and jdk-classfile-backport (GPL-2.0 with the Classpath exception), the Jakarta APIs (EPL-2.0) | as named | ⚠️ Approved by the owner, 2026-12-16, for the public image ([detail](licences.md)) |
