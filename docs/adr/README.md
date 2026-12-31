# Decisions (ADRs)

How we record them: [ADR-001](ADR-001-record-architecture-decisions.md). Each ADR's own status line says whether it is accepted, proposed or superseded.

| ADR | Decision |
|---|---|
| [001](ADR-001-record-architecture-decisions.md) | How we record decisions: ADR format, revise or supersede, ⚠️ for unverified claims |
| [002](ADR-002-certified-ubi-rebuilds.md) | Umbrella: one factory, admission, allowed deviations, versions, patch SLA, governance |
| [003](ADR-003-hermetic-builds.md) | Commit-pinned source, Hermeto prefetch, `--network=none`, dependency-only patches |
| [004](ADR-004-base-images.md) | `BASE_REGISTRY/BASE_IMAGE/BASE_TAG`, digest-pinned UBI (or `hi/<name>`, rev 4) and toolchain, Renovate |
| [005](ADR-005-artifact-kinds-crossplane.md) | `kind: container / xpkg`; SCO Crossplane wrappers (Proposed) |
| [006](ADR-006-stakater-owned-upstreams.md) | Our own repos carry `Containerfile.ubi` + call the reusable workflow (Proposed) |
| [007](ADR-007-build-platform.md) | GitHub Actions; Konflux re-evaluated when a trigger fires |
| [009](ADR-009-image-labels.md) | Image labels: what built it, what is inside, what it is based on (Proposed) |
| [008](ADR-008-supply-chain-evidence.md) | SBOMs, cosign, provenance, CVE gate + daily re-scan, OpenVEX exceptions |
| [010](ADR-010-proving-an-image-works.md) | How an image is proven to work: functional tests, checks for every image, daily re-test (Proposed) |
| [011](ADR-011-approved-image-list.md) | One approved list of image digests for Stakater products, read by every check. Revision 2 is proposed and not built: the list moves to a private repository (story A.3) |
| [012](ADR-012-hardened-helm-charts.md) | Hardened Helm charts, in three cases: a chart a product wraps is hardened in the product's own wrapper, one pull request per chart, with the images, the approved list and the checks from the factory; a chart no product wraps is wrapped and published by the factory (revision 4); where no upstream chart passes the bar, the factory writes one from scratch (revision 6). Factory charts are private (revision 5) (Proposed revision 6) |
| [013](ADR-013-artifact-addresses.md) | Where the factory's artifacts live: `ghcr.io/stakater/hardened/images/<name>` and `ghcr.io/stakater/hardened/charts/<name>`, one product prefix, an image and its chart side by side under the same name; `ghcr.io/stakater/ubi/` frozen, never moved (Accepted 2026-12-29, not built yet: story DS.6) |
| [014](ADR-014-release-tags.md) | Release tags are `<upstream-version>-<release>` (`v0.84.0-16`): a counter of the factory's builds of one upstream version, never moved; why no other form works, what it costs each updater (Renovate's default reads `-16` as a variant) and the setting that fixes each, in [docs/consuming-releases.md](../consuming-releases.md) (Accepted 2026-12-31, story R.3) |
