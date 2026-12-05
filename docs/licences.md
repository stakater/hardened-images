# Licences: what we may do with an upstream project

**In a hurry? Read [licences-tldr.md](licences-tldr.md), one page.**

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
| **Go ahead** | Apache-2.0, MIT, BSD-2-Clause, BSD-3-Clause, ISC | Admitted without sign-off. Keep the notices |
| **Ask first** | MPL-2.0, PostgreSQL License, LGPL, GPL, AGPL | Needs sign-off. Usable, with duties that grow from left to right |
| **Do not use** | BUSL / BSL, SSPL, Elastic License, "Commons Clause", anything "source-available", no licence at all | Not admitted. These forbid what the factory does |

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

## Ask first: licences with conditions

### PostgreSQL License

Permissive in substance: very close to MIT and BSD. It is on this list only
because our rule names three licences and this is not one of them. A person
confirms it once and it is done.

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
| **BUSL / BSL** (Business Source License) | HashiCorp Vault, Terraform, Consul since 2023 | Production use that competes with the vendor, as the vendor defines it. It becomes open source only after a set number of years, per version |
| **SSPL** (Server Side Public License) | MongoDB; Elasticsearch for a time | Offering it as a service unless you publish the source of your **entire** service stack |
| **Elastic License**, **Confluent Community License**, **Commons Clause** | Various | Offering it as a managed service, or selling it |
| **No licence file** | Abandoned or careless projects | Everything. Without a licence, nobody has permission to copy it at all |

- **This is why forks exist.** OpenBao is the open-source fork of Vault made
  when Vault moved to BUSL; OpenTofu is the same for Terraform; Valkey for
  Redis. Rebuild the fork, never the original.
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

## Where we stand

| Image | Licence | Status |
|---|---|---|
| Every other image built here | Apache-2.0 | Admitted |
| PostgreSQL | PostgreSQL License | Used from Red Hat, not built here |
| OpenBao | MPL-2.0 | Approved by the owner on 2026-11-28 |
| OpenBao's AWS KMS plugin (openbao/openbao-plugins, `kms/aws`) | MPL-2.0 | Same project and licence as OpenBao; added on the owner's decision on 2026-12-05. We change no upstream file |
| provider-vault, provider-keycloak (Crossplane) | Apache-2.0, with MPL-2.0 Terraform libraries compiled in, unchanged | provider-vault approved by the owner on 2026-11-29 |
| function-kcl and the KCL engine (kcl-lang/kcl) | Apache-2.0, both | Admitted. ⚠️ The engine's 500-odd Rust crates have their own licences, not checked |
| NetBird client | BSD-3-Clause | Requested 2026-11-28. Passes; NetBird already publishes a certified client |
| NetBird management, signal, relay | AGPL-3.0 | Approved by the owner on 2026-11-28. To be optional where a product installs it at a customer's |
| NetBird dashboard | AGPL-3.0 (⚠️ the repository does not say "only" or "or later"; recorded as `AGPL-3.0-only`, the narrower reading). Bundles npm packages under their own, mostly permissive, licences; the image carries their texts | Approved by the owner on 2026-12-04, when he asked for the build. To be optional where a product installs it at a customer's |

Sources: the licence texts themselves (spdx.org/licenses), the Mozilla MPL 2.0
FAQ, and the GNU licence FAQ. ⚠️ No lawyer has reviewed this page.
