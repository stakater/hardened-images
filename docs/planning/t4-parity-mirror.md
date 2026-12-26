# T.4 — the parity check reads upstream's image from our mirror

Story: `docs/roadmap.md` T.4 (👍 approved by the owner 2026-12-26). Driver:
Jira SA-10785; the image job of amazon-eks-pod-identity-webhook failing with
"TOOMANYREQUESTS: Data limit exceeded" on #833, #866, #874, #883 and #899.

## Why (one paragraph)

`scripts/check-parity.sh` compares our image with upstream's published one
(`image.yaml` `upstream.image`) and downloads it with crane. Anonymous
downloads from public.ecr.aws are limited per source IP (500 GB a month,
`docs/references.md` §36), and GitHub's shared runners share IPs, so the
allowance is often used up by others. #899 waited 450 s with backoff and still
failed. In those runs asking the tag's digest (a HEAD request) answered; every
download was refused. So the check reads a copy of the same digest from our
own registry.

## Governing constraints

- ADR-002 rev 23: the mirror's packages are private; the workflow checks it
  (`scripts/assert-visibility.sh`).
- Invariant 3 and 4: pinned by digest. The copy is made and read by digest
  only; crane is `CRANE_IMAGE` from `tools.env`.
- ADR-002 rule 7: the reference is `docs/references.md` §36.
- `docs/hardened-actions.md`: the new workflow uses only `stakater/actions` by
  SHA, `permissions: contents: read` at the top, `packages: write` on its one
  job, harden-runner first, `persist-credentials: false`.
- A check that cannot run fails: a copy with another digest fails; no copy is
  said on the output, and upstream is read as before.

## Prior art

Kubernetes' image promoter (registry.k8s.io) copies by digest with
`crane.Copy`, which keeps the digest; `crane copy`; ECR Public's quotas.
`docs/references.md` §36. Nobody we read reads a comparison image from a
mirror; listed under Gaps.

## Design

- `scripts/lib.sh`: `UPSTREAM_MIRROR` (default `ghcr.io/stakater/mirror`) and
  `mirror_of <registry/repository@digest>`, which prefixes it.
- `scripts/mirror-upstream.sh images/<name>` (or `<ref@sha256:…>`): resolves
  `upstream.image` at `upstream.version` to its digest, refuses a reference
  without one, `crane copy <up>@<d> <mirror>@<d>`, checks the copy's digest,
  prints the mirror reference. No tag.
- `.github/workflows/mirror-upstream.yaml`: `workflow_dispatch` with input
  `image`; logs in to GHCR with `GITHUB_TOKEN`; runs the script, then
  `assert-visibility.sh <mirror repository> private`.
- `scripts/check-parity.sh`: after the digest is resolved (exact tag or the
  SA-10738 earlier patch), `crane digest <mirror>@<digest>`. Same digest:
  read the copy, line `--- parity: upstream's image read from our mirror …`.
  Another digest: `FAIL - parity: our mirror's copy … has digest …`. No copy
  (or no read access): line `--- parity: upstream's image read from upstream,
  …: no copy in our mirror (<error>)`, then upstream is read as before.
- CI already logs in to GHCR for reads (`build-certify.yaml` "Log in to GHCR",
  `check-sweep.yaml`), with `packages: read`.
- Scope now: `grep public.ecr.aws images/*/image.yaml`, one image,
  amazon-eks-pod-identity-webhook. Not changing: `image.yaml` fields, the
  comparison itself.

## Checks (red first)

`tests/run.sh`, section `check-parity.sh`, with a stand-in crane that logs
every read:

- a mirror copy of the same digest is read and upstream's image is not;
- a copy with another digest fails;
- no copy: upstream is read, and it says so;
- `mirror-upstream.sh` copies an image directory's upstream image and a
  `@sha256` reference to the same digest, and refuses a tag-only reference.

## Human steps and outward-facing actions

After merge, a person runs Actions → `mirror-upstream` → Run workflow on
`main` with `image=amazon-eks-pod-identity-webhook` (it pushes to GHCR). If
the first push creates the package public, the visibility step fails: an org
admin makes `mirror/public.ecr.aws/eks/amazon-eks-pod-identity-webhook`
private. Check that the package's Manage Actions access lists
`hardened-images` (a package pushed by a workflow is linked to its
repository ⚠️ not yet seen for this package), or CI's reads fall back to
upstream. Run it again after each upstream version bump merges.

## Out of scope

Filling the mirror automatically when a bump merges (publish.yaml or the bump
pull request itself): a follow-up ticket. Mirroring other registries' images:
only when one starts failing the same way.

## Done means

The workflow has run once, and the webhook's next image job prints
`--- parity: upstream's image read from our mirror`.
