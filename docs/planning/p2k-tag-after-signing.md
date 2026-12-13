# P.2k — no release tag until the image is signed and attested

Story: `docs/roadmap.md` P.2k (👍 Approved by the owner, 2026-12-13). Driver:
publish run 48767719087 (2026-12-11); Jira SA-10295, which closes SA-10264.
Decision: ADR-002 revision 16, rule 3.

## Why (one paragraph)

Until now the `build` job pushed the image **with its release tag** to GHCR,
then signed it, then attested it. On 2026-12-11 Sigstore did not answer
during publish run 48767719087: `cosign-retry.sh` gave up after four
attempts, and every image in the run was left with a public release tag on an
image that has no signature. ADR-002 rule 3 says a release tag is never
changed or removed, so those tags stay for good (for example
`ghcr.io/stakater/ubi/api-syncagent:v0.9.0-2`), and a re-run could only
build the next release number. Anyone who verifies before use refuses those
releases. Anyone who does not uses an image whose signature never existed.
The owner decided on 2026-12-13 that a release tag must not exist until its
image is signed and attested.

## Governing constraints

- ADR-002 rule 3 (rev 16): a release tag is never overwritten or removed, and
  now is created only after the signature and the attestations exist. GHCR is
  still the single source of release numbers: an untagged digest takes no
  number.
- ADR-002 rev 5 and rev 8: the Red Hat stage gets the same digest the staging
  stage pushed, copied unchanged.
- ADR-007: one step, one script. Workflows only call scripts.
- ADR-008: the evidence is the signature, both SBOMs, the test result and the
  build provenance, all bound to the digest.
- ADR-010: the OpenShift result is attached to the tagged release, after the
  tag; it adds evidence.
- CLAUDE.md: workflows use only `stakater/actions` pinned by full SHA; never
  weaken a check; never merge or publish from an agent.

## Prior art

`docs/references.md` §27: the OCI spec's push by digest; crane's
`digest --tarball` and push to a digest reference (tried locally on
2026-12-13); cosign's sign-by-digest warning; Docker's push-by-digest then
`imagetools create -t`; Chainguard's apko build by digest, sign, then
`oci_tag`; Konflux's release pipeline, which verifies signatures and
attestations before it pushes the release tags. Quay keeps a manifest pushed
by digest only for a few hours, which shapes the Red Hat stage.

## Design

### The new order on GHCR

```mermaid
sequenceDiagram
  autonumber
  participant B as build job
  participant R as release job
  participant GH as GHCR
  participant SIG as Sigstore
  B->>GH: list-tags.sh, next-release.sh gives VERSION-N
  B->>B: build with release N, every check
  B->>GH: assert-tag-free.sh VERSION-N, then push-image.sh by digest, no tag
  GH-->>B: digest D (job output, and the evidence artifact)
  R->>SIG: sign-image.sh D: sign, both SBOMs, test result
  R->>GH: build provenance for D
  R->>GH: promote-image.sh D to VERSION-N (refuses another digest, resumes this one)
  R-->>R: record, Slack, approved-list artifact
  Note over R,GH: only now: the openshift job, then the redhat job
```

1. **`build`** (unchanged up to the scan and preflight) ends with "Push to
   GHCR by digest (no tag)": `assert-visibility.sh`, `assert-tag-free.sh` for
   `VERSION-N` (the number is still free), then
   `scripts/push-image.sh <local-ref> <staging>`, which saves the image,
   reads its digest with `crane digest --tarball` and pushes it with
   `crane push <tar> <staging>@<digest>`. It prints `<staging>@<digest>`. No
   tag is written. `assert-visibility.sh` runs again after the push. The
   digest is the job output `ref`.
2. **`release`** (new job, `needs: build`, only when publishing) downloads the
   build's evidence artifact, logs in to GHCR, then:
   - `scripts/sign-image.sh "$REF" <evidence>`: `cosign sign`, then attest
     `sbom.image.spdx.json`, `sbom.deps.spdx.json` and `test-result.json`,
     every call through `cosign-retry.sh`. It refuses a reference that is not
     a digest.
   - build provenance (`stakater/actions/attest`, pushed to the registry).
   - `scripts/promote-image.sh "$REF" "$STAGING" "$TAG"`: the tag, in the same
     repository. A free tag is created; a tag that already holds this digest
     is a re-run and carries on; a tag holding anything else is refused.
   - then, as before: the test record, Slack, the summary and the
     approved-list artifact.
3. **`openshift`** needs `[build, release]`; **`redhat`** needs
   `[build, release, openshift]`. Neither runs without the tag.
4. **`publish.yaml`** puts the whole call for one image in one concurrency
   group, `publish-<dir>`, queued. Without it, a second publish of the same
   image could compute the same release number while the first one's
   `release` job has not tagged yet (the `build` job's own group ends with the
   build job).
5. **`tools.yaml`** (the patched Hermeto) follows the same order in its one
   job: push by digest, sign, then `promote-image.sh` to the tag.

### How a re-run resumes

- **Signing failed** (Sigstore down): the `release` job fails; no tag exists.
  "Re-run failed jobs" runs `release` again (and the jobs after it), not
  `build`. It reads `needs.build.outputs.ref`, the same digest, from the
  build that succeeded, and its evidence artifact from the same run. Signing
  again is safe (`cosign-retry.sh`: signatures are added, never replaced).
  ⚠️ That a re-run of failed jobs keeps the outputs of the jobs it does not
  re-run is how GitHub documents re-runs; the first real re-run confirms it.
- **The tag was made, a later step failed:** `promote-image.sh` finds the tag
  holding the same digest and resumes.
- **Re-run from scratch** ("Re-run all jobs", or a new run): `build` builds
  again. The build is not proven reproducible, so the digest may differ. The
  release number is still free (the failed run made no tag), so the new
  digest is signed and tagged as `VERSION-N`. The old digest stays in GHCR as
  an untagged version that nothing names; it may carry a partial signature.
  Nothing is overwritten and no tag is removed.
- **Pushing the same image again** gives the same digest: crane compresses
  the saved image the same way each time (tried on 2026-12-13: two saves, one
  digest; the second push reported "existing manifest").

### The Red Hat stage

Setup A (Red Hat hosts it) gets the same order:

1. `scripts/copy-image.sh "$STAGED" "$REPOSITORY"`: copies the staged digest
   to Red Hat's registry **by digest, with no tag** (the tag argument is now
   optional), and checks the digest arrived unchanged.
2. `scripts/sign-image.sh` on that reference, with the OpenShift test result
   as an extra predicate; then the build provenance.
3. `scripts/promote-image.sh "$REF" "$REPOSITORY" "$TAG"`: the tag, last.
4. `preflight-submit.sh` with the tag.

Why it still matters there: Red Hat's inbound registry,
`quay.io/redhat-isv-containers/<component>`, is not what customers pull, which
is `registry.connect.redhat.com` after the submission. But the owner's rule is
that no tag exists unsigned, and the copy is ours. ⚠️ Two things only the
first setup A publish can show: whether that registry accepts a manifest
pushed by digest (OCI allows it; Quay keeps it under a hidden temporary tag
that expires after hours, `docs/references.md` §27), and that the tag then
lands within that window (it does in the same job, minutes later). If it
refuses the push by digest, the job fails before any tag exists there, and
the fallback is to copy with the tag first again, there only, recorded as a
deviation from this rule with the reason.

Setup B (Red Hat lists it, we host it) changes nothing: it submits the GHCR
tag, which now exists only once signed.

### What is not changing

The release numbering (`next-release.sh` reads the tags), `assert-tag-free.sh`
before the push, the evidence the image carries, the PR pipeline (it does not
publish), the daily re-test and re-scan (they read tags, which now always
name signed images).

## Checks (red first)

All in `tests/run.sh` (unit and static), plus the rehearsal:

- `push-image.sh`: with a stub engine and crane, it never tags or pushes
  through the engine, pushes with crane to `<repo>@<digest>` from
  `crane digest --tarball`, and prints that reference; a failed save, a
  digest that is not one, or a failed push fails.
- `sign-image.sh`: with a stub cosign, the calls are `sign`, then the two
  SBOMs and the test result, then each extra predicate, all on the digest; a
  reference that is not a digest is refused with no call; a failing cosign
  fails it.
- `copy-image.sh`: with no tag it copies to `<repo>@<digest>`.
- The workflow, read as text: in `build`, `push-image.sh` takes no tag and
  `build` signs nothing; in `release`, `sign-image.sh` comes before the
  provenance, and both come before `promote-image.sh`; `openshift` and
  `redhat` need `release`; in `redhat`, `copy-image.sh` by digest, then
  `sign-image.sh`, provenance, `promote-image.sh`, then the submission;
  `tools.yaml` pushes, signs, then tags; `publish.yaml` groups one image's
  publishes.
- `scripts/publish-rehearsal.sh` (CI, on every pull request that builds an
  image): against a local registry, push by digest and see no tag; sign with a
  cosign that fails as Sigstore did and see still no tag; re-run, get the
  same digest, sign, tag, and see the tag hold that digest. The stub cosign
  stands in for Sigstore: the rehearsal proves the order and the resume, not
  cosign itself.

## Human steps and outward-facing actions

- A person reviews and merges the PR; the merge publishes the next time an
  image changes. No agent merges or dispatches `publish.yaml`.
- The first publish after the merge is the first real run of the new order:
  a person watches it, and, for a setup A image, whether Red Hat's registry
  accepted the push by digest.

## Known history: tags published before signing (never removed)

Read on 2026-12-13 from GHCR with no login, public packages only. For each
release tag: its digest, and what is attached to that digest under the OCI
referrers tag (`sha256-<digest>`), read from each Sigstore bundle's
predicate type: the signature, the SBOMs, the test results, the provenance.
Private packages were not read (no login with `read:packages` was available
to the agent).

Of 330 release tags in 45 public packages (seaweedfs is private and was not read):

**Nothing attached: 22 tags.** The image's build date is from its own configuration.

| Image | Tag | Built | Digest |
|---|---|---|---|
| cert-manager-controller | `v1.21.3-4` | 2026-12-11 | `sha256:f30ce45f66928f8654fbeb52ed18d253ab79b0164ff25e0fde75947a4740db9b` |
| crossplane | `v2.5.0-1` | 2026-11-28 | `sha256:bb3cf78f63047d9ba5df54f07fed1fa4be5b05311ec999e9a24eba8f27940444` |
| etcd-backup-restore | `v0.45.3-1` | 2026-11-28 | `sha256:2462ced352eb159b8913556f58f9770f9691b974da6c764b608136391a763d4b` |
| etcd-backup-restore | `v0.45.3-11` | 2026-12-11 | `sha256:b04d3b4185e2cb0fa3c7c05c57c47ef01d2250246072f999daeb8b1e413f4162` |
| etcd-druid | `v0.39.2-1` | 2026-11-28 | `sha256:cc7e75fb0b06e1dc87d7f60dc20cf7d3e698d20b3ce1a4806e17a437eafa9ab5` |
| etcd-wrapper | `v0.8.4-1` | 2026-11-28 | `sha256:a79b90d7e486d9e3606871e68edf22568e17b1f7ddfca2532d3652d15f37ea04` |
| external-secrets | `v2.15.0-1` | 2026-12-08 | `sha256:4278cf2f9b1c4f7cba9cc1970003efea8e82f6078ebd0dcc7203895f32714e37` |
| external-secrets | `v2.15.0-3` | 2026-12-11 | `sha256:5d60d3477dfc0d589821fe9f06c14f3e19ce769786185ba801d8c798c568cc94` |
| function-environment-configs | `v0.9.3-9` | 2026-12-11 | `sha256:19f8a511464db7b978ec53f34ac2db73185dc4b1232e3a98913e4d191df55a2e` |
| group-sync-operator | `v0.1.3-5` | 2026-12-11 | `sha256:a9ef2e7503bd4d0abe8b8464a3357e2cd06fc242da7b2491464b1183825f83f9` |
| kcp-operator | `v0.10.3-1` | 2026-12-02 | `sha256:e5eaaa50772d6d1666465f78a24f08fec71726b5b4586f0199d84334b9ba0046` |
| kcp-operator | `v0.10.3-5` | 2026-12-11 | `sha256:4f314d53af033d43abf234f90c9c69ea88f85be1ca21abd4fe9901ca6626bca6` |
| kube-rbac-proxy | `v0.23.1-5` | 2026-12-11 | `sha256:50e7d94266e27d857180baac280ef4adf159e554dbf26e8413afc78410501317` |
| kube-state-metrics | `v2.20.0-1` | 2026-11-28 | `sha256:b3129ad5098add8f6c1c3c7c66261a33c1a7e553aec726171bba313968c40244` |
| netbird-management | `v0.84.0-11` | 2026-12-11 | `sha256:7967087c437c5e99fc0cc8370c2f97b812a68ce2dde9a96feb2aecb98cf477b8` |
| netbird-signal | `v0.84.0-9` | 2026-12-11 | `sha256:d224eb70a0d1766f5108564e6a380beedf92dc9a0a14c8b7dc93fd6607d6eeb6` |
| openbao | `v2.7.3-10` | 2026-12-11 | `sha256:c99d1d506168aa929f1d27175b441e0670b88701f5ac0941700b68986ba43de7` |
| opencost | `v1.121.5-13` | 2026-12-11 | `sha256:5a25caa6b191672cbfea5ae5ca29cd5a8ba2b28763fce75288c8881f3793ff1c` |
| plugin-barman-cloud | `v0.16.0-4` | 2026-12-11 | `sha256:cdda53cc6f58c8d4996dc7c0c1494b165b3786c7f6ece77100b085b41b5f2d4e` |
| pushgateway | `v1.11.4-6` | 2026-12-11 | `sha256:e0b14d758e5a988efbdc5838f5653205c51e87d9a9095f2357708af4c899add9` |
| stunner-gateway-operator | `v2.0.2-5` | 2026-12-11 | `sha256:80b837e6b89b5e0fd7e74bebacf165cd61080cec2aefd54de8a0f9697f58d8c4` |
| traefik | `v3.8.0-4` | 2026-12-11 | `sha256:9d2a3715029fce741f6676648e970862667684044ce9813c7ca0562070e642a2` |

**Signed, but not every attestation: 13 tags, all signed on 2026-12-11** (run 48767719087).

| Image | Tag | What is attached | Digest |
|---|---|---|---|
| api-syncagent | `v0.9.0-2` | signature | `sha256:1815def4226f698ab5d131dc69f187454c49bef2f679f766fb713f53053fcc2e` |
| cert-manager-webhook | `v1.21.3-4` | signature | `sha256:f2f548c83d6fc5709f72ad8f272e5355119910cbb7971a8df6ee0df3561066cf` |
| cloudnative-pg | `v1.30.2-6` | SBOM signature SBOM | `sha256:1a47f53ca0cd6f0d062c354137beab6cfd28ca208b61e3c9b00ec7e8a65656ec` |
| crossplane | `v2.5.0-9` | signature | `sha256:53f4bab45d83ffd935f56f1bb3c2718e64827fd9e581cab60a48175441ae8e72` |
| etcd-druid | `v0.39.2-11` | signature | `sha256:debf89d6337fb9d02c3669f89f4ccb7b67ec7c1ed6cc342179229c6489e6dc38` |
| function-auto-ready | `v0.7.5-9` | signature | `sha256:65804d513384bed444632c0a2b1fe2566ad86787ee9ad56138f9297cba10a984` |
| function-kcl | `v0.13.3-5` | signature | `sha256:966ca1679a26b7959916e6cc3662d2a61734764d2eba5b9964a525d7580a458c` |
| kube-state-metrics | `v2.20.0-9` | SBOM signature | `sha256:34718dfd1a2015534b46eb5e83fe1399d355a1b58cf55e57cc9d6ba1081ffbc9` |
| kubectl | `v1.37.3-6` | SBOM signature SBOM | `sha256:5b44f4e520c4505d43064a0447c2ba1bd6c102ed8bd93f69aada12b31eca507d` |
| netbird-relay | `v0.84.0-10` | signature | `sha256:c3718cd59aff5fa7e9224e7685b5a9a2440b89ea3afd6e81457aad7388adbcb2` |
| prometheus | `v3.16.0-11` | SBOM signature SBOM | `sha256:5233096c00c0ad25c068c4bd2d70d055adfb253ed643230cbbfca5d49d2c4a60` |
| stunnerd | `v2.0.2-5` | signature | `sha256:c11440dd3fc473179dd06ab8bf1dac1695193a3450c1d2ba7563989339b736b3` |
| vector | `v0.63.0-5` | SBOM signature | `sha256:b426689091479b4cf981acf64d35bf32aeea5ea108f01bd79c8077879e0c0802` |

The other 295 tags carry four to six Sigstore bundles each. Their kinds were
not read one by one: a release made before 2026-11-29 has no test-result
attestation by design (`docs/roadmap.md`, T.1), so four can be complete.
⚠️ Re-read every tag's bundle kinds, and the private packages with a
`read:packages` login, to make this list exhaustive. Eight of the 22 were
built before 2026-12-11 (2026-11-28 to 2026-12-08): their cause is not this
outage and was not looked into.

## Out of scope

- Removing or re-pointing any existing tag: forbidden by rule 3.
- Showing those releases as unsigned on the catalogue site: release pages are
  another story's work (SA-10290); `site/` and `scripts/site-data.sh` are not
  touched here.
- Reproducible builds, which would make a re-run from scratch give the same
  digest. Not needed for this rule: the number stays free either way.
- Cleaning up untagged digests left by failed runs. They are not releases.

## Done means

The roadmap Done line; `ENGINE=docker make verify` green; the PR's CI green,
including the rehearsal; README "What a merge to main runs", `docs/setup.md`
troubleshooting and `CLAUDE.md` layout updated. Still ⚠️ after merge: the
re-run keeping the build's outputs, and Red Hat's registry accepting a push by
digest, both settled by the first real publish.
