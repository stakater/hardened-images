---
name: fix-cve
description: Resolve a vulnerability reported for a hardened-images image by the CVE gate (trivy and grype) or the scheduled re-scan. Use when a build fails the CVE gate, when asked to fix or triage a CVE in an image, or when a VEX exception is about to expire.
---

# Fix a vulnerability in an image

Read `CLAUDE.md` first if you have not. The patch SLA is in ADR-002 rule 4:
fixable CRITICAL within 7 days, fixable HIGH within 30 days, counted from the
day a fix is available.

**Check first whether the re-scan already prepared the fix.** It opens a pull
request from branch `auto/fix-<image>` for UBI-package and Go-module findings,
and an issue titled "Vulnerabilities in <image>" either way. If that pull
request exists, review it instead of redoing the work. To produce the same fix
by hand: `scripts/auto-fix.sh images/<name> <findings.jsonl>`.

Start from the scan reports: `.ctx/<name>/evidence/trivy.txt` and `grype.txt` locally, or the
`evidence-<name>` artifact of the CI run. For each finding, note the package,
the installed version, the fixed version, and whether it is an OS package
(from UBI) or a language module (from upstream).

Try the options in this order. Use the first one that applies.

## 1. An OS package from the UBI base

Bump the base digest. Renovate normally does this by itself; if it has not,
update `BASE_TAG` in the Containerfile to the current digest:

```
docker buildx imagetools inspect registry.access.redhat.com/ubi9/ubi-minimal:latest
```

Never add `microdnf update` to the Containerfile. The build has no network.

## 2. A newer upstream release already has the fix

Bump `upstream.version` and `upstream.commit` in `image.yaml`, and the matching
`ARG`s in the Containerfile. Re-check admission (ADR-002 rule 1), and re-validate
every `not_affected` VEX statement for the new version. Remove any deviation
the new release makes unnecessary.

## 3. The Go standard library

Bump `GO_TAG` to a patch release of the same minor version that has the fix,
with its digest. This is a deviation only if upstream's own build uses an older
patch; say so in the PR.

## 4. A dependency upstream has not bumped — a deviation (ADR-002 rule 2)

Check upstream's default branch first. If the fix is there but unreleased, say
so; the deviation is then short-lived.

Generate a patch that touches dependency files only:

```
scripts/fetch-source.sh images/<name> .ctx/patchwork/src
docker run --rm -v "$PWD/.ctx/patchwork/src:/src" -w /src \
  -e GOFLAGS=-mod=mod -e GOTOOLCHAIN=local \
  docker.io/library/golang:<the image's GO_TAG> \
  sh -c 'git config --global --add safe.directory /src && go get <module>@<fixed-version> ...'
git -C .ctx/patchwork/src diff -- go.mod go.sum \
  > images/<name>/patches/NNNN-<short-name>.patch
rm -rf .ctx/patchwork
```

- Use `go get` for exactly the modules named in the findings. Do not run
  `go mod tidy`: it rewrites more than the fix needs.
- If patches already exist, `fetch-source.sh` has applied them, so the new
  patch is relative to them. Keep the numbering in order.
- The patch may touch `go.mod`, `go.sum` and other lockfiles only.
  `fetch-source.sh` rejects anything else, and so does ADR-003.

Record it in `image.yaml` under `deviations`: `patch`, `reason`, `fixes` (the
vulnerability IDs), `bumps`, and `upstreamPR`. Opening the upstream PR is a
human step; write `none yet` and say so in the PR description.

## 5. No fix can be applied in time — an exception (ADR-008 §6)

Only when options 1 to 4 do not apply. Add a statement to
`images/<name>/vex.openvex.json` (shape in `docs/vex-example.openvex.json`).
Every statement needs `x-stakater-owner`. Never write or commit a scanner
ignore file or scanner configuration: the VEX file is the only place an
exception lives.

**The finding does not apply to this image: `not_affected`.** Needs a
`justification` and an `impact_statement` with evidence (call graph, build
flag, configuration). It must name the current upstream version in
`products`. A person must agree with the reasoning. The scanners apply it
(`--vex`).

**The finding applies and cannot be fixed yet: a temporary exception**
(`affected`, or `under_investigation` while you find out). The image then
ships a known vulnerability until a date, so:

1. **Ask the owner first.** Only the person who will be named in
   `x-stakater-owner` can accept it. Say what the vulnerability is, why
   options 1 to 4 do not apply, and what will end the exception. Do not write
   the statement before they have agreed; an agent never accepts one itself.
2. Write the statement: `status`, `x-stakater-owner`, and
   `x-stakater-expires`, at most 30 days after the document's `timestamp`
   (set the timestamp to today). In `action_statement` say what is affected,
   what fixes it, what to do when the fix exists, and who accepted it, when
   and under which ticket:

   ```json
   {
     "vulnerability": { "name": "CVE-2026-136270" },
     "products": [{ "@id": "pkg:oci/valkey?tag=9.2.1-1" }],
     "status": "affected",
     "action_statement": "glibc 2.43-9.5.hum1 in Red Hat's hi/valkey base (fixed in 2.43-9.6.hum1). No fixed base on 2026-12-10. Bump BASE_TAG when Red Hat rebuilds hi/valkey, then remove this statement. Accepted by the owner 2026-12-10 (Jira SA-10222).",
     "x-stakater-expires": "2027-01-08T00:00:00Z",
     "x-stakater-owner": "name@stakater.com"
   }
   ```

3. Check it: `scripts/check-vex.sh images/<name>` must print `vex ok`, and
   `scripts/check-vex.sh images/<name> temporary` must list your
   vulnerability with its date. `make verify` does not check an image's VEX
   file; the gate does.

What the gate does with it (`scripts/scan-image.sh`): no scanner honours
`affected` or `under_investigation`, so the gate sets exactly the listed
vulnerabilities aside for trivy and grype, for that run, with files it
generates from the VEX file into the evidence directory. Its log must show
`scan-image: <CVE> is set aside until <date> by a temporary exception in
<file>`; confirm that line in the CI run. The statement covers that
vulnerability identifier in the whole image, whatever `products` says.

When the date passes, the gate fails and the image cannot be built or
published. Then fix it (options 1 to 4, and remove the statement), or ask the
owner again: a renewal is a new decision, with a new timestamp and date, in
its own pull request. Remove the statement as soon as the fix is in.

In the pull request, name every temporary exception: the vulnerability, the
owner, the expiry and the ticket. Do not describe the image as having no
fixable critical or high vulnerability. Not everything shows an exception yet
(the daily re-scan and the catalogue site do not): the ⚠️ limits are in
ADR-008 §6.

## Then

Run `make verify`, open a PR, and confirm the CVE gate passes in the CI run.
In the PR description, state which option you used for each finding, and why
the earlier options did not apply.

Do not lower the gate's severity, skip the scan, or otherwise weaken the gate
to get a green run.
