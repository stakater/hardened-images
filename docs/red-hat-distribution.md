# Red Hat and the factory's images: not a distribution channel

**From 2026-12-28 no factory image is distributed, listed or certified through
Red Hat** (ADR-002 revision 27, story DS.5, Jira SA-10993). The owner:

> "we stop publishing to redhat registry going onwards; as the decision has
> been made that we will keep them on our registry and then just publish the
> product there and we won't use redhat registry to distribute; so, we are now
> removing the components from Red Hat registry"

Asked the same day, the owner chose no Red Hat certification of the images at
all, also not for images that would stay on our registry while Red Hat lists
them (what this page called setup B).

## Where an image goes now

```mermaid
sequenceDiagram
  autonumber
  participant CI as Our pipeline (publish.yaml)
  participant GH as GHCR, private (ghcr.io/stakater/ubi/NAME)
  participant OS as OpenShift test cluster
  actor C as Customer cluster

  CI->>GH: Push by digest, sign, attest (SBOMs, provenance, test result), then tag
  CI->>OS: Run the tagged release under restricted-v2 (level 2)
  OS-->>CI: Result
  CI->>GH: Attest the OpenShift test result
  Note over C,GH: Customers pull from Stakater, with credentials
  C->>GH: Pull by digest (the distribution channel, story DS.2)
  Note over C: Later: registry.stakater.io (Harbor, story DS.1)
```

- **One registry: ours.** Every release is published to GHCR (private, but for the few a shipped product pulls without credentials, ADR-002 rev 29: opencost), signed
  and attested there. Customers get it from Stakater with credentials: on
  GHCR (the distribution channel, story DS.2) until Stakater's own registry is
  available. The owner: "it will be eventually registry.stakater.io once the
  harbor is available! until then it will be private and available on ghcr
  only".
- **Nothing goes to Red Hat.** No copy to Red Hat's registry, no preflight
  submission, no lookup in Red Hat's API, no Red Hat secret in any publish.
- **Nothing is certified.** No factory image is called certified. What we
  claim is what our evidence shows: built from source offline, scanned by two
  scanners, tested on kind and on OpenShift, signed, with SBOMs, provenance
  and a signed test result. Say "passed on OpenShift <version> on <date>" only
  when the image's test history holds that run (ADR-010).

## What "publish the product there" means

Only the Stakater product (its operator) is published at Red Hat. The factory's
images are its operands, and they stay on Stakater's registry. ⚠️ Whether Red
Hat certifies the product with operands that Red Hat does not certify, and
which address its bundle may give them, is not known to this repository: the
product teams ask Red Hat (Jira SA-10994). Until that is answered, nothing here
says Red Hat accepts the product's operands.

## What stays from Red Hat

- **The UBI bases** (ADR-004), pulled from `registry.access.redhat.com` with no
  login, and Red Hat's hardened images where one is an image's base.
- **Red Hat's labels and `/licenses`** (ADR-009), checked by
  `scripts/check-labels.sh` and `scripts/test-image.sh`.
- **preflight, as a local dry run only** (`scripts/preflight-dry-run.sh`): Red
  Hat's container checks against a throwaway local registry, with no
  credentials and nothing submitted. A quality check, never reported as
  certification (ADR-002 revision 27 says why it stays).
- **The "From Red Hat" page of the catalogue site** (`site/external.json`):
  Red Hat images our products *use* instead of a factory build (ADR-002 rule
  1). That is about images we take from Red Hat, not images we give to it.

## What Red Hat held before 2026-12-28

59 images had a Partner Connect component. For most, Red Hat hosted a copy of
each release at `registry.connect.redhat.com/stakater/<name>` (setup A); for a
few, Red Hat listed the image from our GHCR without hosting it (setup B, whose
pull through Red Hat's address never worked, story P.2d). The owner removes
those components in Partner Connect; this repository never calls Red Hat to
remove anything. Every copy at Red Hat was made by digest, unchanged, so a
cluster that pulled from Red Hat's address pins the same digest from Stakater's
registry.

How the setups worked, and what was proven about each, is in the earlier
revision of this page (`git log -p docs/red-hat-distribution.md`) and in
`docs/adr/archive/ADR-002-certified-ubi-rebuilds.v26.md`.
