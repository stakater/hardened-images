# Licences: what we may do with an upstream project

**In a hurry? Read [licences-tldr.md](licences-tldr.md), one page.**

**The policy itself is data: [licences.yaml](licences.yaml).** Each licence's group (allowed, ask-first, never) and each image's sign-off live there, and `scripts/check-image.sh` rule 37 fails an image whose licence is not listed, is never, or is ask-first without the owner's sign-off for that image (story Q.1, gate 6). This page explains the groups; when they differ, change both in one pull request. Every build also scans the fetched source (`scripts/check-source-licence.sh`, trivy offline): it must find `upstream.license`, and nothing in 'never', anywhere in what is fetched, extra sources included. Its report, each licence and the files it was found in, is in the build's evidence (`source-licences.txt`).

**When upstream offers a choice of licences** (story Q.2, SA-10506), we take one, and `image.yaml` says so: `upstream.license` is the licence we take, and `upstream.licenseChoice` lists every licence upstream offers (`offers`) and the file of the source that offers them (`statedIn`). Rule 38 checks that the licence taken is one of the offers, that every offer is in [licences.yaml](licences.yaml) (a 'never' one included), and that `statedIn` is a file in the source. Rule 37 applies to the licence taken as to any other: an ask-first one needs the owner's sign-off. The source scan then requires the licence taken to be found in `statedIn`, and sets aside, and names in its output, a 'never' licence found in `statedIn` **only** if it is one of the offers. The same licence found in any other file, or a 'never' licence that is not offered, still fails. Redis 8 is the example: its `LICENSE.txt` at 8.12.2 offers "your choice of: (a) the Redis Source Available License v2 (RSALv2);or (b) the Server Side Public License v1 (SSPLv1); or (c) the GNU Affero General Public License v3 (AGPLv3)" (read 2026-12-21). We take AGPLv3 (owner's sign-off, SA-10461). The pinned trivy (0.76.2, the gate's own offline scan, 2026-12-21) reports `AGPL-3.0` and `SSPL-1.0` in `LICENSE.txt` and does not name RSALv2; SPDX has no identifier for RSALv2, so this policy calls it `LicenseRef-RSALv2` (never). Redis's `image.yaml` declares:

```yaml
upstream:
  license: AGPL-3.0-only
  licenseChoice:
    offers: [LicenseRef-RSALv2, SSPL-1.0, AGPL-3.0-only]
    statedIn: LICENSE.txt
```

Every image in this factory is someone else's software, rebuilt and given to
customers. The upstream licence decides whether we may do that, and what we owe
in return. This page says, for each licence we are likely to meet, what is
allowed, what is required, and what is forbidden.

**This is a working guide, not legal advice.** It tells you when to stop and ask.
Where it says "needs sign-off", a person at Stakater with the authority to
accept legal risk decides, not the factory team and not an agent. The decision
is recorded in the image's `image.yaml`.

## The short version

| | Licences | For the factory |
|---|---|---|
| **Go ahead** | Apache-2.0, MIT, BSD-2-Clause, BSD-3-Clause, ISC, BSL-1.0 (Boost) | Admitted without sign-off. Keep the notices |
| **Ask first** | MPL-2.0, PostgreSQL License, LGPL, GPL, AGPL | Needs sign-off. Usable, with duties that grow from left to right |
| **Do not use** | BUSL (Business Source License; not Boost's BSL-1.0), SSPL, RSAL, Elastic License, "Commons Clause", anything "source-available", no licence at all | Not admitted. These forbid what the factory does |

What the factory does with every image, and what each licence has to permit:

1. **Copy** the source at a pinned commit.
2. **Change** it slightly: dependency versions only, to fix vulnerabilities.
3. **Build** it and **give the result to others**: customers pull the image.
4. A Stakater **product deploys it** next to its own, commercial, software.
5. Customers **run it**, sometimes as a service that their own users reach.

## Words used on this page

- **Distribute.** To give someone a copy. Publishing an image on a registry is
  distributing it. Running software on your own servers is not.
- **Permissive.** You may do nearly anything, as long as you keep the
  copyright notice and the licence text.
- **Copyleft.** If you distribute the software, changed or not, you must also
  make its source available under the same licence. "Weak" copyleft covers only
  the files you changed; "strong" copyleft covers the whole program.
- **Offered over a network.** People use the software through a browser or an
  API, without ever receiving a copy. Ordinary copyleft is not triggered by
  that, because nothing was distributed. The AGPL exists to close that gap.
- **Source-available.** You can read the code, but the licence restricts what
  you may do with it, usually commercial or competing use. It is not open
  source, whatever the repository looks like.

## Go ahead: permissive licences

**Apache-2.0, MIT, BSD-2-Clause, BSD-3-Clause, ISC**

| You may | You must | You may not |
|---|---|---|
| Rebuild, modify, redistribute, sell, combine with closed software | Ship the licence text and the copyright notices with the image | Use the project's name or logo to suggest they endorse us |
| Keep your own changes private | Apache-2.0 only: ship the `NOTICE` file if there is one, and say which files you changed | Remove or alter the notices |

- **Apache-2.0 also grants patent rights**, and withdraws them from anyone who
  sues over patents in the software. MIT and BSD say nothing about patents.
- Every image we build today is Apache-2.0.
- **BSL-1.0, the Boost Software License** (allowed; owner's approval of story
  Q.2, 2026-12-21, SA-10507). Not to be confused with BUSL, the Business Source
  License, which is never. Its text at boost.org/LICENSE_1_0.txt (read
  2026-12-21) grants "to any person or organization obtaining a copy of the
  software ... to use, reproduce, display, distribute, execute, and transmit
  the Software, and to prepare derivative works of the Software, and to permit
  third-parties to whom the Software is furnished to do so". The one condition:
  the copyright notices and the licence text "must be included in all copies
  of the Software, in whole or in part, and all derivative works of the
  Software, unless such copies or derivative works are solely in the form of
  machine-executable object code". It is OSI-approved and permissive. Redis
  8.12.2 compiles it in (`deps/fpconv`); keep its licence file in `/licenses`
  anyway.

## Ask first: licences with conditions

### PostgreSQL License

Permissive in substance: very close to MIT and BSD. It is on this list only
because our rule names three licences and this is not one of them. A person
confirms it once and it is done.

**Signed off by the owner on 2026-12-15 (SA-10362)** for PostgreSQL, pgvector
and pgaudit, built here as `images/postgresql-16`, `-17` and `-18`
(story D.2). What we owe: the licence files, in `/licenses` of each image.
The build tools those images use (Bison, GPL-3.0 with its exception for the
parsers it writes; Flex, BSD-style) are not shipped, and neither licence
reaches the generated grammar and scanner.

### MPL-2.0 (Mozilla Public License) — for example OpenBao

Weak copyleft, per file.

| You may | You must | You may not |
|---|---|---|
| Rebuild, modify, redistribute, sell | Make the source of any MPL file **you changed** available, under MPL | Put a changed MPL file under a different licence |
| Combine it with closed software; your own separate files stay yours | Tell whoever receives the binary where to get the source | Remove the licence notices |

What it means for us: our dependency patches change `go.mod` and `go.sum`,
which are MPL files of the project. They are public in this repository, and
the image's labels name the upstream repository and commit, so both duties are
met by how the factory already works. A product that only **deploys** an MPL
image is not affected: its own code stays under its own licence.

### LGPL

Weak copyleft, per library. Like the GPL for the library itself, but a program
that merely **uses** the library can keep its own licence, provided the user
can swap in a changed version of the library. Rare for the Go programs we
build; common in the base image's C libraries, which Red Hat ships and
handles.

### GPL-2.0 and GPL-3.0

Strong copyleft.

| You may | You must | You may not |
|---|---|---|
| Rebuild, modify, redistribute, sell | Give everyone who receives the binary the **complete** source of that exact build, or a written offer of it | Distribute it under any other licence |
| Run it, changed or not, without telling anyone | Keep the whole program under the GPL, including your changes | Link or compile it into closed software and distribute the result |

What it means for us: a GPL program as its **own container**, deployed beside a
closed product, is generally treated as separate from that product. Compiling
GPL code **into** a Stakater product would put the product under the GPL. The
first needs sign-off; the second is not something this factory does.

Signed off so far: **Hermeto** (GPL-3.0), the factory's own patched build at
`ghcr.io/stakater/tools/hermeto`, public by the owner's decision of
2026-12-04 (ADR-003 decision 12). It is a build tool, never part of an image.
Its complete source is public: upstream's, at the version in the `FROM` line
of `tools/hermeto/Containerfile`, plus the patches next to it.

### AGPL-3.0 — for example NetBird's management, signal and relay servers, and its dashboard

The GPL, plus one clause about networks.

| You may | You must | You may not |
|---|---|---|
| Everything the GPL allows | Everything the GPL requires | Everything the GPL forbids |
| Run it **unmodified** as a service without further duty | If you **modify** it and let people **use it over a network**, offer those users the source of your modified version | Run a modified version as a service and keep the changes private |

What it means for us, in three cases:

- **We rebuild it and publish the image.** That is distribution: we owe the
  source of our exact build. Upstream's source at the pinned commit plus our
  public patches is that source.
- **A Stakater product or a customer runs our build as a service.** Our build
  differs from upstream by its dependency patches, so the network clause
  applies to whoever runs it: their users must be able to get the source. The
  image must therefore say where its source is, in a way a user of the running
  service can find.
- **A customer changes it further and runs that.** The duty is the customer's.
  We should tell them so.

Many companies refuse AGPL software outright, as a policy. Whether Stakater
ships it is a business decision as much as a legal one.

## Do not use

These are not admitted. Each one forbids something the factory does, so no
amount of care makes them safe.

| Licence | Seen on | What it forbids |
|---|---|---|
| **BUSL** (Business Source License, SPDX `BUSL-1.1`; not Boost's `BSL-1.0`, which is allowed) | HashiCorp Vault, Terraform, Consul since 2023 | Production use that competes with the vendor, as the vendor defines it. It becomes open source only after a set number of years, per version |
| **SSPL** (Server Side Public License) | MongoDB; Elasticsearch for a time | Offering it as a service unless you publish the source of your **entire** service stack |
| **RSAL** (Redis Source Available License v2; `LicenseRef-RSALv2` here, as SPDX has no identifier for it) | Redis 7.4 and later, as one of its choices | Offering it as a managed service, among others. Source-available |
| **Elastic License**, **Confluent Community License**, **Commons Clause** | Various | Offering it as a managed service, or selling it |
| **No licence file** | Abandoned or careless projects | Everything. Without a licence, nobody has permission to copy it at all |

- **This is why forks exist.** OpenBao is the open-source fork of Vault made
  when Vault moved to BUSL; OpenTofu is the same for Terraform; Valkey for
  Redis. Rebuild the fork, never the original, while the original's licence
  is source-available only. **Redis is the exception that came back:** Redis
  7.4 to 7.8 is RSALv2/SSPLv1 only (never), but Redis 8 and later is offered
  under RSALv2, SSPLv1 **or AGPLv3**, the user's choice, and AGPLv3 is OSI
  open source (redis.io/legal/licenses, checked 2026-12-19). Taken under
  AGPLv3, Redis 8 is "ask first", like any AGPL software, and its `image.yaml`
  declares the choice (`upstream.licenseChoice`, above) so the SSPL text in its
  `LICENSE.txt` is not mistaken for the licence we take. Valkey (BSD) stays
  the default where it does the job: it has no conditions and is already
  built here.
- **A licence can change between versions.** Vault 1.14 is MPL-2.0; later
  versions are BUSL. The licence is re-checked on every upstream bump.

## Whatever the licence

- **Trademarks are separate.** No open-source licence lets us use a project's
  name or logo as our own. Our images are named "Stakater build of X" and carry
  no upstream logos (ADR-002 rule 3).
- **"As is."** Every one of these licences disclaims warranty. Upstream owes us
  nothing; what we promise customers is our own promise.
- **Mixed licences exist.** One repository can hold several. NetBird's client
  is BSD-3-Clause and its servers are AGPL-3.0. Check the licence of the
  **directory you build**, not only the file at the top.
- **Dependencies have licences too.** A Go program compiles its dependencies
  into one binary, each under its own licence. ⚠️ The factory does not check
  those today. The SBOM lists the modules but for Go it carries almost no
  licence information: for Prometheus, 1 of 243 modules has one stated. A
  copyleft dependency inside a permissively licensed program would not be
  noticed.

## Helm charts

A chart is a work of its own, with a licence of its own. It is usually the
project's licence, but not always: the chart may live in another repository,
be written by other people, or keep an older licence when the application
changes its own. HashiCorp's Vault is the case to remember: the application
is BUSL, its chart is still MPL-2.0. NetBird is the reverse: the chart is
BSD-3-Clause, the servers it installs are AGPL-3.0. So a chart's licence is
read from the chart's repository, and it says nothing about the images the
chart installs; those are checked as images.

**What we do with a chart.** A Stakater product ships a *wrapper chart*: a
chart of the product's own whose dependency is the upstream chart, and whose
values are the product's defaults (ADR-012). When the wrapper is packaged,
upstream's chart is inside it, **unmodified**. Giving that package to a
customer is distributing upstream's chart. We do not change upstream's
templates; our values are our own file.

**What each licence then requires:**

| Chart's licence | For an unmodified copy inside our wrapper |
|---|---|
| Apache-2.0 | Keep its `LICENSE`, and its `NOTICE` if it has one, in the packaged chart. Nothing else |
| MIT, BSD-2-Clause, BSD-3-Clause | Keep the copyright notice and the licence text in the packaged chart |
| MPL-2.0 | Keep the licence notices, and tell whoever receives the chart where its source is: the upstream repository and version, which the wrapper's dependency entry names. Unmodified, there is no changed file to publish. If a file of upstream's chart is ever changed (a fork, ADR-012 rule 12), that file must be made available under MPL |
| GPL | The complete source of what is shipped goes with it, under the GPL. A chart is its own source, so shipping it unmodified with its licence meets that. ⚠️ Whether our wrapper, which only depends on the chart and sets values, is a separate work or part of a GPL whole has not been judged by anyone qualified. Sign-off decides |
| BUSL, SSPL, Confluent Community, no licence | Not used, as for images |

⚠️ One thing to check per wrapper, not checked anywhere today: that the
packaged wrapper still contains upstream's licence file. A chart's
`.helmignore` or its release process can leave `LICENSE` out of the `.tgz`,
and then the notice has to be added to the wrapper.

**The rule.**

1. Each wrapper records its upstream chart's licence (SPDX), read from the
   chart's own repository **at the version the wrapper pins**, with the
   file it was read from. In the wrapper's ledger (ADR-012 rule 9).
2. A chart whose licence is not in "Go ahead" needs the owner's sign-off
   before the wrapper ships, as an image does. The sign-off for an
   application does not cover its chart, and the other way round.
3. Checked again on every bump of the upstream chart.
4. The licence of the chart and of each image it installs are separate
   questions. A "Go ahead" chart that installs a "Do not use" application is
   not fine; the application decides.

**The upstream charts SCO's wrappers use, read on 2026-12-11.** Each licence
was read from the chart's repository on GitHub (`gh api`: the repository's
licence file, and the chart's `Chart.yaml` where it states one), on the
default branch. ⚠️ Not read at the version each wrapper pins, because the
wrappers' pins are in a private repository; rule 1 does that per wrapper.
Groups are those of [licences-tldr.md](licences-tldr.md).

| Chart | Repository (path) | Chart's licence | Read from | Group | Application's licence, and what needs the owner |
|---|---|---|---|---|---|
| cert-manager | `cert-manager/cert-manager` (`deploy/charts/cert-manager`) | Apache-2.0 | `LICENSE`; `Chart.yaml`: `artifacthub.io/license: Apache-2.0` | ✅ Fine | Same |
| cloudnative-pg | `cloudnative-pg/charts` (`charts/cloudnative-pg`) | Apache-2.0 | `LICENSE`; SPDX header in `Chart.yaml` | ✅ Fine | Same. The PostgreSQL it runs is under the PostgreSQL License, used from Red Hat |
| plugin-barman-cloud | `cloudnative-pg/charts` (`charts/plugin-barman-cloud`) | Apache-2.0 | `LICENSE`; SPDX header in `Chart.yaml` | ✅ Fine | Same (`cloudnative-pg/plugin-barman-cloud`: Apache-2.0) |
| crossplane | `crossplane/crossplane` (`cluster/charts/crossplane`) | Apache-2.0 | `LICENSE` in the chart's own directory, and the repository's | ✅ Fine | Same |
| openbao | `openbao/openbao-helm` (`charts/openbao`) | MPL-2.0 | `LICENSE`; `Chart.yaml`: `SPDX-License-Identifier: MPL-2.0` | ⚠️ Ask first | Same, MPL-2.0. **Owner:** the application was approved on 2026-11-28; the chart is not named in that approval |
| netbird | `netbirdio/helms` (`charts/netbird`) | BSD-3-Clause | `LICENSE` | ✅ Fine | ⚠️ **Differs.** The servers it installs (management, signal, relay) are AGPL-3.0 (`netbirdio/netbird`, `LICENSE` and `management/LICENSE`), approved by the owner on 2026-11-28 |
| stunner | `l7mp/stunner-helm` (`helm/stunner`) | MIT | `LICENSE`; `Chart.yaml`: `artifacthub.io/license: MIT License` | ✅ Fine | Same (`l7mp/stunner`: MIT). ⚠️ That the chart repository at `l7mp.io/stunner` is published from this repository was not checked |
| kcp-operator | `kcp-dev/helm-charts` (`charts/kcp-operator`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same (`kcp-dev/kcp-operator`: Apache-2.0) |
| etcd-druid | `gardener/etcd-druid` (`charts/`) | Apache-2.0 | `LICENSE`; `REUSE.toml`: every file Apache-2.0, Markdown files CC-BY-4.0 | ✅ Fine | Same |
| opencost | `opencost/opencost-helm-chart` (`charts/opencost`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same |
| prometheus-pushgateway | `prometheus-community/helm-charts` (`charts/prometheus-pushgateway`) | Apache-2.0 | `LICENSE`; `Chart.yaml`: `artifacthub.io/license: Apache-2.0` | ✅ Fine | Same |
| prometheus-blackbox-exporter | `prometheus-community/helm-charts` (`charts/prometheus-blackbox-exporter`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same |
| external-dns | `kubernetes-sigs/external-dns` (`charts/external-dns`) | Apache-2.0 | `LICENSE.md` | ✅ Fine | Same |
| ingress-nginx | `kubernetes/ingress-nginx` (`charts/ingress-nginx`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same. Not a licence matter, but found while reading: the repository is archived (GitHub, last push 2026-03-23) |
| kyverno | `kyverno/kyverno` (`charts/kyverno`) | Apache-2.0 | `LICENSE`; `Chart.yaml`: `artifacthub.io/license: Apache-2.0` | ✅ Fine | Same |
| vcluster | `loft-sh/vcluster` (`chart/`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same for what this repository builds. ⚠️ Whether the image the chart installs by default is built only from it was not checked |
| vault | `hashicorp/vault-helm` (the repository's root) | MPL-2.0 | `LICENSE`; `Chart.yaml`: `SPDX-License-Identifier: MPL-2.0` | ⚠️ Ask first, for the chart | ⚠️ **Differs: ⛔ Never.** The application is under the Business Source License (`hashicorp/vault`, `LICENSE`: "Licensed Work: Vault Version 1.15.0 or later"), and the chart's default `appVersion` is 2.2.2. **Owner:** a wrapper of this chart installs BUSL software unless its image is replaced; OpenBao and its chart are the fork to use |
| actions-runner-controller | `actions/actions-runner-controller` (`charts/`, five charts) | Apache-2.0 | `LICENSE` | ✅ Fine | Same. ⚠️ Which of the five charts the wrapper uses is not known here |
| tailscale-operator | `tailscale/tailscale` (`cmd/k8s-operator/deploy/chart`) | BSD-3-Clause | `LICENSE`; `Chart.yaml`: `SPDX-License-Identifier: BSD-3-Clause` | ✅ Fine | Same |
| wazuh | ⚠️ **Not identified.** No Helm chart repository was found in Wazuh's GitHub organisation; `wazuh/wazuh-kubernetes` holds Kustomize manifests, not a chart | GPL-2.0 for `wazuh/wazuh-kubernetes` (`LICENSE`); the chart the wrapper uses: not read | `wazuh/wazuh-kubernetes` `LICENSE` | ⚠️ Ask first, if it is that repository's | Application (`wazuh/wazuh`, `LICENSE`): GPL-2.0, with the engine under AGPL-3.0-or-later. **Owner:** which chart the wrapper uses, and sign-off for GPL and AGPL |
| pgadmin4 | `rowanruseler/helm-charts` (`charts/pgadmin4`; the "runix" chart) | Apache-2.0 | `LICENSE`; `Chart.yaml`: `artifacthub.io/license: Apache-2.0` | ✅ Fine | ⚠️ **Differs.** pgAdmin 4 is under the PostgreSQL licence (`pgadmin-org/pgadmin4`, `LICENSE`): "Ask first" by our rule, permissive in substance |
| nfs-server-provisioner | `kubernetes-sigs/nfs-ganesha-server-and-external-provisioner` (`charts/nfs-server-provisioner`) | Apache-2.0 | `LICENSE` | ✅ Fine | The provisioner: same. Its image carries NFS-Ganesha (LGPL-3.0), signed off |
| cp-schema-registry | ⚠️ **Not read.** `confluentinc/cp-helm-charts` answered 404 on 2026-12-11, and no repository of that name is listed in Confluent's organisation | Not read | — | ⚠️ Not assessed | ⚠️ **⛔ Never** for the application: Schema Registry is under the Confluent Community License, except its client and Avro libraries (`confluentinc/schema-registry`, `LICENSE`). **Owner:** this wrapper installs software in "Do not use", from a chart whose source is no longer public |
| aws-iam-webhook | ⚠️ **Not identified** from the name. Read as candidates: `kubernetes-sigs/aws-iam-authenticator` and `aws/amazon-eks-pod-identity-webhook`, both Apache-2.0 (`LICENSE`), neither with a chart directory at its top level | Not read | — | ⚠️ Not assessed | **Owner or the product's team:** which upstream chart this wrapper uses |
| cert-utils-operator | `redhat-cop/cert-utils-operator` (`config/helmchart`) | Apache-2.0 | `LICENSE` | ✅ Fine | Same |

Needing the owner, in short: **openbao** (MPL-2.0 chart: confirm), **vault**
(the application is BUSL), **wazuh** (GPL and AGPL; chart not identified),
**cp-schema-registry** (Confluent Community License; chart not readable),
**aws-iam-webhook** (chart not identified).

**Charts the factory writes itself** (ADR-012 revision 6, rule 41). Such a
chart is ours, contains none of the software's source, and carries its own
`LICENSE` in the packaged chart. The software it deploys is checked as an
image, and its licence obligations travel with the image, not the chart.

| Chart | Where | Chart's licence | Decided by | Application's licence |
|---|---|---|---|---|
| redis (name subject to the trademark check, ADR-012 rule 48) | `charts/redis/` in this repository (story C.3; not written yet) | Apache-2.0 | The owner, 2026-12-24 | Redis 8, AGPL-3.0-only of the three it offers, signed off by the owner (SA-10461); see "When upstream offers a choice of licences" above |

## How to check an upstream

1. Read `LICENSE` (or `COPYING`) **at the tag you pin**, not on the default
   branch.
2. Look for more: a `LICENSES/` directory, licence files in subdirectories,
   SPDX headers in source files, a `REUSE.toml`.
3. Find the SPDX identifier and look it up in the tables above.
4. If it is not in "Go ahead", stop, do not scaffold the image, and take it to
   the person who signs off, with: the licence, which of the factory's five
   steps above it restricts, and which product needs it.
5. Record the outcome in `image.yaml` next to `upstream.license`, with who
   decided and when.
6. On every upstream bump, check it again.

## Check before you claim

A licence statement goes stale: projects relicense, both away from open source
and back to it. Redis went BSD, then source-available only, then added AGPLv3
again; this page said "never Redis" after that stopped being true (corrected
2026-12-19, at the owner's challenge). So:

- **A claim about a licence names the version and the date it was checked,**
  and the source: the project's own licence page or `LICENSE` at that tag.
  "Redis 8 offers AGPLv3 (redis.io/legal/licenses, checked 2026-12-19)", not
  "Redis is not open source".
- **This page is policy, not a register of projects.** It says what needs a
  sign-off. What a project's licence *is* at a version is read from the
  project, every time it matters: before telling the owner or a customer
  "allowed" or "not allowed", and on every bump.
- **"Never" is for a licence, not for a project.** BUSL, SSPL, RSAL and Elastic
  License are never. A project under one today may offer an open-source
  licence tomorrow (Redis 8, Elasticsearch); one under an open-source licence
  may move away (Vault, Terraform). Re-check the project; don't rule it out
  by name.

**Projects whose licence changed** (each row checked at the date shown; check
again before relying on it):

| Project | Versions | Licence | Checked | Source |
|---|---|---|---|---|
| Redis | 7.2 and earlier | BSD-3-Clause | 2026-12-19 | redis.io/legal/licenses |
| Redis | 7.4 to 7.8 | RSALv2 or SSPLv1 (never) | 2026-12-19 | redis.io/legal/licenses |
| Redis | 8 and later | RSALv2, SSPLv1 **or AGPLv3**, the user's choice: **ask first** under AGPLv3. Its modules (RediSearch, RedisJSON, RedisTimeSeries, RedisBloom) likewise | 2026-12-19 | redis.io/legal/licenses; redis.io/blog/agplv3 |
| Valkey | all | BSD-3-Clause (the Linux Foundation fork of Redis 7.2) | 2026-12-19 | valkey-io/valkey `COPYING` (built here) |
| Elasticsearch, Kibana | 7.11 to before the 8.16 line | SSPL or Elastic License (never) | 2026-12-19 | elastic.co/blog/elasticsearch-is-open-source-again |
| Elasticsearch, Kibana | from the 8.16 line (announced 2024-08-29) | SSPL, Elastic License **or AGPLv3**: ask first under AGPLv3 | 2026-12-19 | same |
| Grafana, Loki, Tempo | Grafana 7.5.5 and earlier; Loki 2.2.1; Tempo 0.6.0 | Apache-2.0 | 2026-12-19 | grafana.com/licensing; Grafana's community forum (version boundaries) |
| Grafana, Loki, Tempo | Grafana 8 and later; the next Loki and Tempo releases | AGPL-3.0: ask first (Grafana signed off 2026-12-18) | 2026-12-19 | grafana.com/blog/2021/04/20/grafana-loki-tempo-relicensing-to-agplv3 |
| Terraform | 1.5.7 and earlier | MPL-2.0 | 2026-12-19 | HashiCorp licensing FAQ; OpenTofu is the MPL fork |
| Terraform | 1.6.0 and later | BUSL-1.1 (never) | 2026-12-19 | same |
| Vault | 1.14.x and earlier | MPL-2.0 (⚠️ the last MPL patch release is disputed, 1.14.1 or 1.14.8: read `LICENSE` at the tag) | 2026-12-19 | HashiCorp licensing FAQ; OpenBao is the MPL fork (built here) |
| Vault | 1.15 and later | BUSL-1.1 (never) | 2026-12-19 | same |

## Where we stand

| Image | Licence | Status |
|---|---|---|
| Every other image built here | Apache-2.0 | Admitted |
| PostgreSQL, pgvector, pgaudit (`postgresql-16`, `postgresql-17`, `postgresql-18`) | PostgreSQL License | Approved by the owner on 2026-12-15 (SA-10362), story D.2. Red Hat's `hi/postgresql` is still used where D.1 decided |
| NFS-Ganesha, nfs-utils, userspace-rcu, dbus (`nfs-server-provisioner`) | LGPL-3.0, GPL-2.0, LGPL-2.1, AFL-2.1 or GPL-2.0 | Approved by the owner on 2026-12-15 (SA-10293), story G.1. Shipped: NFS-Ganesha and nfs-utils' rpc.statd, unmodified but for upstream's own edit of the recovery directory; of the other two only headers are used. ntirpc and rpcbind are BSD-3-Clause |
| OpenBao | MPL-2.0 | Approved by the owner on 2026-11-28 |
| OpenBao's AWS KMS plugin (openbao/openbao-plugins, `kms/aws`) | MPL-2.0 | Same project and licence as OpenBao; added on the owner's decision on 2026-12-05. We change no upstream file |
| provider-vault, provider-keycloak (Crossplane) | Apache-2.0, with MPL-2.0 Terraform libraries compiled in, unchanged | provider-vault approved by the owner on 2026-11-29 |
| provider-azuread (Crossplane), v2.5.0 | Apache-2.0 (`LICENSE` at v2.5.0, read 2026-12-21), with HashiCorp's Terraform provider for Azure AD (compiled in from Upbound's copy, `upbound/terraform-provider-azuread` at `042c15e`, by upstream's `go.mod` replace; MPL-2.0, `LICENSE` at that commit), HashiCorp's plugin libraries and go-azure-sdk (MPL-2.0), compiled in, unchanged: the same case as provider-vault. Upstream's `NOTICE`, which names them, is shipped in `/licenses` | Admitted on its own licence (SA-10348, SCO deploys it). ⚠️ The owner signed off provider-vault, whose Terraform provider is also MPL-2.0; whether that covers this one is for the owner to say in review |
| provider-grafana (Crossplane), v2.21.0 | Apache-2.0 (`LICENSE` at v2.21.0, read 2026-12-21), with Grafana's Terraform provider (`grafana/terraform-provider-grafana` v5.2.0, MPL-2.0, `LICENSE` at v5.2.0) and HashiCorp's plugin libraries (MPL-2.0) compiled in, unchanged: the same case as provider-vault | Admitted on its own licence (SA-10336, SCO deploys it). ⚠️ The owner signed off provider-vault, whose Terraform provider is also MPL-2.0; whether that covers this one is for the owner to say in review |
| provider-upjet-github (Crossplane), v0.24.0 | Apache-2.0 (`LICENSE` at v0.24.0, read 2026-12-21), with GitHub's Terraform provider (`integrations/terraform-provider-github` v6.13.0, MIT, `LICENSE` at v6.13.0) and HashiCorp's plugin libraries (`hashicorp/terraform-plugin-sdk` v2.40.1 and others, MPL-2.0) compiled in, unchanged: the same case as provider-vault, except that the Terraform provider itself is MIT | Admitted on its own licence (SA-10351, SCO deploys it). ⚠️ The owner signed off provider-vault, which compiles in the same MPL-2.0 HashiCorp libraries; whether that covers this one is for the owner to say in review |
| provider-family-aws (Crossplane, provider-upjet-aws family) | Apache-2.0 (LICENSE at v2.10.0, read 2026-12-21), with MPL-2.0 Terraform components compiled in, unchanged, as its NOTICE says: terraform-provider-aws, which go.mod replaces with Upbound's fork, and HashiCorp's plugin libraries. `/licenses` has LICENSE and NOTICE | Admitted on its own licence, like provider-keycloak (SA-10341) |
| keycloak | Apache-2.0. Its distribution bundles 473 jars, read on 2026-12-16 from their POMs and manifests: most Apache-2.0, EDL-1.0, BSD or MIT. "Ask first": `mysql-connector-j` (GPL-2.0 with the Universal FOSS exception), `mariadb-java-client` and `jfreechart` (LGPL), `h2` (MPL-2.0 or EPL-1.0), `nashorn-core` and `jdk-classfile-backport` (GPL-2.0 with the Classpath exception), the Jakarta APIs and their implementations (EPL-2.0, mostly or GPL-2.0 with the Classpath exception), `javax.servlet-api` (CDDL or GPL-2.0 with the Classpath exception). None changed; all are in upstream's own distribution. None on the "never" list. Its web UI bundles 177 npm packages (read 2026-12-17): MIT, ISC, BSD, 0BSD, Apache-2.0, Zlib, and one under OFL-1.1 and MIT (fonts). `/licenses` has Keycloak's licence and two files of notices, Java and UI, made in the build, which fails on a component without a licence: each component, its licence and where its source is, and the licence texts | Approved by the owner on 2026-12-16, for the public image |
| operaton | Apache-2.0 (LICENSE at v2.2.3, read 2026-12-20; its start scripts from operaton/operaton-docker Apache-2.0, wait-for-it and tini MIT). ⚠️ The libraries its distribution bundles are not read yet: the build writes their list (`LICENSE_BOOK.md`, shipped in `/licenses`). The trivy licence scan of the source (2026-12-20) found nothing on the "never" list. Its assembly (`distro/run/assembly/assembly.xml`) puts `h2` (MPL-2.0 or EPL-1.0) in `configuration/userlib`, "ask first" as for Keycloak if the image is made public | Admitted on its own licence (SA-10470); the bundled ones to be read from the first build's `LICENSE_BOOK.md` before anyone makes it public |
| function-kcl and the KCL engine (kcl-lang/kcl) | Apache-2.0, both | Admitted. ⚠️ The engine's 500-odd Rust crates have their own licences, not checked |
| NetBird client | BSD-3-Clause | Requested 2026-11-28. Passes; NetBird already publishes a certified client |
| NetBird management, signal, relay | AGPL-3.0 | Approved by the owner on 2026-11-28. To be optional where a product installs it at a customer's |
| NetBird dashboard | AGPL-3.0 (⚠️ the repository does not say "only" or "or later"; recorded as `AGPL-3.0-only`, the narrower reading). Bundles npm packages under their own, mostly permissive, licences; the image carries their texts | Approved by the owner on 2026-12-04, when he asked for the build. To be optional where a product installs it at a customer's |
| Grafana Mimir (`mimir`), mimir-3.2.7 | AGPL-3.0-only, the project's licence (`LICENSING.md` at mimir-3.2.7, read 2026-12-20); only `vendor/` and `operations/` are under licences of their own. The image is built from `cmd/mimir`, which is AGPL. It carries the AGPL text, `LICENSING.md`, and where the source of its exact build is (`/licenses/SOURCE`) | Approved by the owner on 2026-12-20 (SA-10467). Admitted to the catalogue; no Stakater product deploys it yet |
| Grafana Loki (`loki`), v3.7.11 | AGPL-3.0-only, the project's default (`LICENSING.md` at v3.7.11, read 2026-12-20); `clients/`, `tools/`, `production/` and some libraries under `pkg/` are Apache-2.0, and the image links those libraries into `cmd/loki`, which is AGPL. The image carries both texts, `LICENSING.md`, and where the source of its exact build is (`/licenses/SOURCE`) | Approved by the owner on 2026-12-19 (SA-10464), with his decision to build ours although Red Hat ships `hi/loki`. Admitted to the catalogue; no Stakater product deploys it yet |
| Grafana Tempo (`tempo`), v3.1.2 | AGPL-3.0-only, the project's default (`LICENSING.md` at v3.1.2, read 2026-12-20); `operations/` and `pkg/tempopb` are Apache-2.0, and the image links `pkg/tempopb` into `cmd/tempo`, which is AGPL. The image carries both texts, `LICENSING.md`, and where the source of its exact build is (`/licenses/SOURCE`) | Approved by the owner on 2026-12-19 (SA-10465), with his decision to build ours although Red Hat ships `hi/tempo`. Admitted to the catalogue; no Stakater product deploys it yet |
| Redis (`redis-8-12`), 8.12.2 | Redis 8's `LICENSE.txt` at 8.12.2 (read 2026-12-23) offers RSALv2, SSPLv1 or AGPLv3, the user's choice; we take AGPL-3.0-only (`upstream.licenseChoice`, story Q.2). Code before Redis 8 stays BSD-3-Clause (`REDISCONTRIBUTIONS.txt`); what `deps/` vendors and the build compiles in is permissive (jemalloc's BSD-2, Lua's MIT, hiredis, linenoise, hdr_histogram, xxhash, tre, CRoaring, and fpconv's BSL-1.0). The image carries `LICENSE.txt`, `REDISCONTRIBUTIONS.txt`, each `deps/` licence, and where the source of its exact build is (`/licenses/SOURCE`). Server only: the modules are not built | Approved by the owner on 2026-12-23 (SA-10461). Admitted to the catalogue; no Stakater product deploys it yet |
| Redis (`redis-8-2`), 8.2.13 | Redis 8's `LICENSE.txt` at 8.2.13 (read 2026-12-24) offers RSALv2, SSPLv1 or AGPLv3, the user's choice; we take AGPL-3.0-only (`upstream.licenseChoice`, story Q.2). Code before Redis 8 stays BSD-3-Clause (`REDISCONTRIBUTIONS.txt`); what `deps/` vendors and the build compiles in is permissive (jemalloc's BSD-2, Lua's MIT, hiredis, linenoise, hdr_histogram, fast_float's MIT, and fpconv's BSL-1.0; 8.2 has no xxhash, no tre and no CRoaring). The image carries `LICENSE.txt`, `REDISCONTRIBUTIONS.txt`, each `deps/` licence (fast_float's and linenoise's from their source's header), and where the source of its exact build is (`/licenses/SOURCE`). Server only: the modules are not built | Approved by the owner on 2026-12-23 (SA-10542), with the same decisions as SA-10461. Admitted to the catalogue; no Stakater product deploys it yet |
| memcached (`memcached`), 1.6.47 | BSD-3-Clause (`LICENSE`, the same text as `COPYING`, at 1.6.47, read 2026-12-24); the code in its own tree is BSD-3-Clause too (`LICENSE.bipbuffer`, `LICENSE.itoa_ljust`, `vendor/mcmc/LICENSE`). It links UBI's libevent, OpenSSL and Cyrus SASL. The image carries all four licence files and where the source of its exact build is (`/licenses/SOURCE`) | Admitted without sign-off (SA-10469). Admitted to the catalogue; no Stakater product deploys it yet |

Sources: the licence texts themselves (spdx.org/licenses), the Mozilla MPL 2.0
FAQ, and the GNU licence FAQ. ⚠️ No lawyer has reviewed this page.
