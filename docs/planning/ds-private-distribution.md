# DS.1–DS.4 — private images, one customer address, Red Hat from our registry

> **2026-12-28, story DS.5 (ADR-002 revision 27):** the owner decided that no
> factory image is distributed, listed or certified through Red Hat. DS.4 is
> killed, and every Red Hat step below (setup B credentials before DS.3,
> DS.4's design) no longer applies. The customer address is
> `registry.stakater.io`, not `.com` (owner, 2026-12-28: "it will be eventually
> registry.stakater.io once the harbor is available! until then it will be
> private and available on ghcr only"). Quotes of 2026-12-20 below keep the
> name the owner used then. Plan: [ds5-no-redhat-distribution](ds5-no-redhat-distribution.md).

Status: 📝 Draft. Jira: SA-10502 (DS.1), SA-10503 (DS.2), SA-10504 (DS.3), SA-10505 (DS.4), under SA-9843; the private details are there. Raised by the owner on 2026-12-19 ("I decided to make them
private") and 2026-12-20 (the steps, and the customer address, now registry.stakater.io). Nothing here
is built; every step needs the owner's approval of its story first. Facts are
dated; ⚠️ marks what is not checked yet, with what would check it.

## Why (one paragraph)

The factory's 61 images are public on GHCR today (`ghcr.io/stakater/ubi/<name>`,
every `image.yaml` declares `staging.visibility: public`), and the owner now
sells the catalogue as a product (ADR-002 revision 22). Access is what
customers buy, so the images must become private, and customers must get them
from Stakater with credentials Stakater issues. Stakater already runs a
distribution channel for SCO, a GHCR namespace whose access follows read
access to the private repository that owns it (named in Jira, not here). The owner wants to
get there in steps, and to give customers one address, `registry.stakater.io`,
that does not change when the storage behind it moves from GHCR to Harbor.

## Governing constraints

- ADR-002: release tags are never changed or removed; consumers reference
  digests; a package submitted to Red Hat is never made private without first
  giving Red Hat a read credential (ADR-002, "Decision"). DS.3 revises the
  visibility rule; that revision comes first.
- `CLAUDE.md` boundaries: never make a public package private (until the ADR
  revision); never put a GHCR reference in a bundle submitted to Red Hat;
  secrets by reference only; human steps stay human (Partner Connect, DNS,
  package settings).
- The distribution channel's repository is private and owned by another team:
  this public repository never names it (`scripts/check-public.sh`); it is
  "the distribution channel" here. Changes to it are proposed to its owners,
  not made from this repository.
- Customers must not have to change their address or credentials again after
  DS.1 (owner, 2026-12-20).

## Where things stand (2026-12-20)

| What | Today |
|---|---|
| Factory images | 61, all public at `ghcr.io/stakater/ubi/<name>`; 59 have a Red Hat component |
| Red Hat | per component, either Red Hat hosts a copy (setup A) or lists the image from GHCR (setup B); `scripts/rh-component-info.sh` says which. ⚠️ Setup B's pull through Red Hat's address is not proven yet (`docs/red-hat-distribution.md`) |
| The distribution channel | copies released artifacts, bit-identical and checked by digest, from Stakater's internal GHCR namespaces into the channel's namespace when its order book lists them; it reads from a fixed list of sources, which does not include the factory's; it copies by tag, not the signatures and attestations beside the image (details in Jira) |
| Customers' credentials | GitHub accounts with read access to the channel's repository; a GitHub token as the registry password |
| GHCR | names its own token service and paths: `WWW-Authenticate: Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:stakater/ubi/opencost:pull"` (seen 2026-12-20). A DNS name pointed at it does not work: TLS, the token realm and the paths all say ghcr.io |
| Products | `approved/images.yaml` lists 62 `ghcr.io/stakater/ubi/…` references that products use |
| Our own CI | the daily re-test and re-scan, the OpenShift tests and the parity check read published images without logging in |

## The order (decided by the owner, 2026-12-20)

**DS.2 first, then DS.3, then DS.4; DS.1 later.** The owner: "lets continue
with stakater/registry as first step for now; as deploying production ready
harbor will take sometime and will need to be exposed ... in start we serve
them through stakater/registry but we need to bring in registry.stakater.com
later". So customers get the distribution channel's GHCR address and GitHub
tokens first.

What that costs, recorded so DS.1 plans for it: when registry.stakater.io
arrives, every customer changes address and credentials once more (from the
channel's GHCR address and a GitHub token to registry.stakater.io and a
Stakater-issued credential), and so does Red Hat's read credential if DS.4 is
done against GHCR. DS.1's planning doc owns that migration: announce it, run
both addresses side by side, and keep the digests identical so manifests that
pin by digest only change their registry host. (Recommended before, and not
chosen: DS.1 first, so customers change once.)

## Design, by step

### DS.1 — registry.stakater.io, with credentials Stakater issues

A registry of our own at `registry.stakater.io`, from the start, not a name
pointed at GHCR:

- **Harbor** (CNCF, Apache-2.0), with customer access as Harbor robot accounts
  (or OIDC users) that Stakater issues, per customer and revocable.
- **Phase 1, GHCR stays the store.** Harbor replicates from the channel (pull
  replication, by digest) or serves it as a proxy cache. ⚠️ Which of the two
  keeps cosign signatures and attestations with the image (Harbor treats them
  as "accessories"): to try with one image.
- **Phase 2, Harbor becomes the store.** The channel pushes to Harbor instead;
  customers see no change: the same address, the same robot account, the same
  digests.
- Harbor's own image comes from the factory: admitting Harbor is already
  ticketed (SA-10325), so Stakater's registry runs Stakater's hardened build.
- Where it runs (a Stakater-operated cluster, with object storage for blobs),
  its backups, TLS and availability are part of the story: the registry
  becomes something customers depend on.
- Prior art: Iron Bank serves its hardened images from `registry1.dso.mil`, a
  Harbor (⚠️ recalled, not re-checked: read its about page); Chainguard
  (`cgr.dev`) and Docker Hardened Images issue their own pull tokens in front
  of their own storage (⚠️ to read their docs). All three put a registry of
  their own in front, not a name over someone else's.
- Not chosen: a thin proxy (a Cloudflare Worker or nginx rewriting paths and the
  token realm to GHCR). It keeps the address, but customers would still log in
  with GitHub tokens, and those change at the switch to Harbor.

### DS.2 — the factory's images in the channel

What the channel needs, proposed to its owners:
1. A source for the factory's images, read from `ghcr.io/stakater/ubi/…` and
   published under the channel's namespace as `ubi/<name>`, so they stay apart
   from images of the same name already in the channel. *Changed by ADR-013
   (2026-12-29, story DS.6):* read from `ghcr.io/stakater/hardened/…` and
   published as `hardened/images/<name>` and `hardened/charts/<name>`: the
   same separation, under the product's name, and charts included.
2. Its read token able to read the factory's packages once they are private
   (package settings: give the channel's repository read access; a person).
3. Its copy to include what is signed beside the image: the cosign signature
   and attestations (SBOMs, test results, provenance). Without them a customer
   cannot verify what we sign. ⚠️ Whether `crane copy` of the tag, or a copy of
   the `sha256-<digest>.sig`/`.att` tags and OCI referrers, is needed: to try.
4. Which images and tags: every release the approved list (ADR-011) approves,
   or what a product bundle pins (its propose job). The owner chooses.

On our side: a script that adds a published release to the channel's order
book through a pull request, like `scripts/approved-pr.sh` does for the approved
list; it never merges.

### DS.3 — private

1. **ADR-002 revision:** visibility is private for every factory image; the
   `staging.visibility: public` rule, the public catalogue site's source and
   `CLAUDE.md`'s "never make a public package private" change with it.
2. **The catalogue site**: decided by the owner on 2026-12-21, a product
   catalogue. It lists every image, public or private, browsable and
   searchable, with its evidence, and gives no address that pulls a private
   image without credentials (ADR-002 rev 24, `docs/planning/s1-catalog-site.md`).
3. **Our CI logs in** before it reads a published image: the re-test, re-scan,
   parity check, check sweep and OpenShift jobs (the workflow token can read
   the organisation's packages; ⚠️ to confirm per workflow), and the OpenShift
   test cluster gets a pull secret (a person adds it).
4. **Products** move from `ghcr.io/stakater/ubi/…` to the customer address
   (DS.1), or remap it in the cluster (an IDMS or registry mirror: the digests
   are the same). `approved/images.yaml` records the new address.
5. ~~**Setup B components first:**~~ (no longer needed: DS.5 removes every Red Hat component) Red Hat pulls those from GHCR. Before each is
   made private, Red Hat gets a read credential (Partner Connect, a person),
   or the component moves to Red Hat hosting.
6. **The switch** is per package, by a person, in the package's settings:
   ⚠️ GitHub's REST API has no endpoint to change a package's visibility, as far
   as we know (to check in GitHub's package API docs). 61 packages. Then
   `image.yaml` drops `staging.visibility: public`, and `assert-visibility.sh`
   checks every publish from then on.

### DS.4 — Red Hat lists the images from our registry (killed by DS.5, 2026-12-28)

Red Hat's "listed, not hosted" model (setup B) with our registry as the source:
Red Hat's address serves what `registry.stakater.io` holds, with a read
credential we give Red Hat. Needs: DS.1 (the registry) and DS.3 (private);
⚠️ setup B proven first, with one image pulled through Red Hat's address
(`docs/red-hat-distribution.md` has the two commands; they need a Red Hat
login); Partner Connect changes per component (a person); `rh-component-info.sh`
and the publish workflow follow. Red Hat-hosted copies already made stay
(their tags are never removed).

## Checks (red first)

Per step, in its own planning doc once approved: DS.1, a pull with a robot
account works and an anonymous pull fails, and the digest equals GHCR's; DS.2,
the order-book pull request names exactly the approved releases; DS.3,
`assert-visibility.sh` fails on a public package, and every workflow that reads
a published image passes while the package is private; DS.4, a pull through
Red Hat's address returns our digest.

## Human steps and outward-facing actions

DNS for registry.stakater.io; where Harbor runs and who operates it; changes
to the distribution channel (its owners); package visibility (61, by hand);
pull secrets on clusters; Partner Connect per component; telling customers.

## Decisions for the owner

1. ~~The order~~: decided 2026-12-20, DS.2, DS.3, DS.4, then DS.1.
2. DS.1: Harbor, and where it runs and who runs it.
3. DS.2: which releases go to the channel (every approved release, or what
   products pin).
4. ~~DS.3: the catalogue site, as a product catalogue or retired~~: decided
   2026-12-21, a product catalogue of every image (ADR-002 rev 24).
5. DS.4: every component, or only new ones.

## Out of scope

Stakater's own products' images (the channel already carries them); charts
(the factory publishes none, ADR-012).
