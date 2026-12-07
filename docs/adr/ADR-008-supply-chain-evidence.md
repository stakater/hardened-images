# ADR-008: Supply-chain evidence: SBOM, signatures, provenance, CVE exceptions

- **Status:** Proposed revision 4, 2026-12-07 (decision 8: the gate sees C/C++ compiled into a shared object through a sources list the image carries; story L.2, owner's decision of 2026-12-07 on question 6, Jira SA-10104). Revision 3 (accepted 2026-11-28, decision 4: two scanners) and earlier revisions are in `archive/`. The owner accepts this revision by merging the pull request that implements it.
- **References:** Chainguard (SBOM + SLSA attestations on every image, signed with Sigstore); Iron Bank VAT (justified findings); Konflux/Hermeto dependency SBOMs; an SBOM file inside the image for what no scanner can read from a binary (see `docs/references.md` §1, §4, §5, §20)

## Decision
Every published artifact carries:
1. **SBOM** (SPDX JSON):
   - the Hermeto dependency SBOM (build inputs);
   - plus a syft scan of the final image (OS packages from UBI);
   - both attached as cosign attestations.
2. **Signature:** cosign keyless (GitHub OIDC), on the digest only, never the tag. The signing identity is the reusable workflow (ADR-006).
3. **Provenance:** `actions/attest-build-provenance`, generated inside the reusable workflow. The level we claim follows ADR-007.
4. **CVE gate at build time:** two scanners, trivy and grype, both pinned in `tools.env`. The build fails if **either** reports a fixable **CRITICAL or HIGH**, the same severities the patch SLA covers (ADR-002 rule 4). Both always run, and both reports are kept as evidence. Two, because one is not enough: on 2026-11-28 grype reported fixable high findings that trivy did not in four published images (the etcd modules in `kcp`, `etcd-wrapper` and `etcd-backup-restore`; a compression library in `opencost`), and trivy reported one in Red Hat's Prometheus image that grype did not. The scanners read different vulnerability databases; neither is a superset of the other. The image's VEX file is given to both. ⚠️ The daily re-scan and the catalogue site still scan our images with trivy only (roadmap).
5. **Scheduled re-scan after publication:** every published digest that a consumer still references is re-scanned at least daily. A new fixable CRITICAL or HIGH opens an issue that starts the SLA clock. The re-scan does not fail anyone's build; it creates the work.
6. **Exceptions are OpenVEX**, in `images/<name>/vex.openvex.json`, not a trivy ignore file. Each statement needs a justification and an author. How long it lasts depends on what it says:
   - `not_affected` is a fact about one version of the code. It names the upstream version it applies to and is **re-validated on every upstream bump**. It does not expire by date; a monthly renewal of an unchanged fact becomes a rubber stamp.
   - `under_investigation`, and `affected` with an accepted risk, are temporary. They carry an **expiry ≤ 30 days** and CI fails when it passes.

   This is the Iron Bank VAT idea with a standard format.
7. **Verification docs:** the README shows customers the exact `cosign verify`, `cosign verify-attestation` and `gh attestation verify` commands with our workflow identity.
8. **Compiled-in sources are scanned from a list the image carries** (revision 4, story L.2). Neither scanner finds C or C++ compiled into a shared object: there is no package database in a `.so`. So every `build.extraSources` entry marked `compiledIn: true` is listed in an SPDX 2.3 document, `scripts/sources-sbom.sh` writes it from `image.yaml`, and the image carries it at `/usr/share/<name>/sources.spdx.json`. Both scanners gate it, with the same rule as decision 4 and the image's VEX file:
   - **trivy** reads it in the image, by each package's `pkg:conan/<name>@<version>` purl (its Conan advisories come from GitLab's advisory database);
   - **grype** does not read an SBOM file inside an image (syft's image catalogers skip it), so `scan-image.sh` copies the file out of the built image and runs `grype sbom:` on it, which matches each package's CPEs against NVD.
   
   An entry names its `purl` and `cpe` (one or a list) in `image.yaml`, only when it is compiled in and tagged, and `check-image.sh` rule 20 fails a purl or CPE whose version is not the entry's, so a bump cannot leave the scanners looking at the old version. An entry with neither is listed by its GitHub purl at the pinned commit, which identifies it but which no database matches. An image whose `image.yaml` lists compiled-in sources and that does not carry the file fails the gate. `make test-gate` (and the images workflow) proves it with the real scanners: zlib v1.3 in the list fails the gate, v1.4 passes.

   **Known limits, recorded, not hidden:**
   - A component is seen only if a database knows it by the purl or CPE we give: Conan advisories cover few C/C++ projects, NVD CPEs miss some, and the two disagree (zlib v1.3: trivy two HIGH, grype one Medium; valkey-search's Abseil and c-ares: grype a CRITICAL and a HIGH, trivy nothing; 2026-12-07). Components with neither are listed in the planning doc and in each `image.yaml`; nothing scans them. Today: rapidjson (untagged commit) in valkey-json; re2 and GoogleTest have a purl but no CPE, HighwayHash has neither, in valkey-search.
   - Code vendored inside upstream's own tree (valkey-search's ICU, hnswlib, SimSIMD, Snowball, HdrHistogram_c) is not in the list yet: it has no `extraSources` entry to list. ⚠️ A follow-up adds it (`sbom.vendored` in the L.2 plan; SA-10170).
   - The daily re-scan runs trivy on the published image, so it sees the list by its Conan purls only; grype's pass on the list runs at build time (as decision 4's ⚠️ says for the re-scan; SA-10172).
   - ⚠️ Whether grype applies a VEX statement to a finding from an `sbom:` source as it does for an image (its product matching) is not yet shown; trivy's is unchanged (SA-10171).

## Consequences
- \+ (rev 4) "No fixable critical or high" now covers the compiled-in sources a database knows, not just the UBI packages, and says which it does not.
- − (rev 4) Each compiled-in source needs its purl and CPE looked up by hand, and kept at its version (rule 20 checks the version).
- \+ Evidence for CISO and tender questionnaires (ISO 27001 A.8.28/A.5.21, DORA ICT third-party, NIS2 supply chain) comes straight from the pipeline.
- \+ The gate, the re-scan and the SLA all use the same severities, so the SLA can be measured.
- − Gating on HIGH means more blocked PRs and more exceptions than gating on CRITICAL alone.
- − Exceptions need an owner, which is the factory team.

## Open questions
These decide whether the evidence is usable by the customers it is for. None is verified.
1. ⚠️ **Can a customer verify from the public pull spec?** We push and sign at `quay.io/redhat-isv-containers/<componentId>`; customers pull from Red Hat's catalog registry. Whether the signatures and attestations are reachable there is unknown. Story P.2 is not done until the README commands succeed against the public pull spec.
2. ⚠️ **Can an air-gapped customer verify?** Keyless verification needs Sigstore's transparency log and trust root, or an offline bundle and a distributed trust root. It also needs `oc-mirror` to carry signatures and attestations into the mirror. Air-gapped customers are our main audience, so story P.3 either demonstrates verification on a disconnected cluster or documents the limitation. **We do not promise air-gapped verification until then.**
3. ⚠️ Whether Red Hat's catalog shows attached cosign attestations for partner images. Don't promise customers that view until confirmed.
4. ⚠️ Whether trivy and other OpenVEX consumers accept the custom `x-stakater-*` fields we use for owner and expiry. If not, they move to a sidecar file next to the VEX document.
