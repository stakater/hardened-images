# Keeping a factory image current: settings for your updater

For a product team or a customer who pins an image of **Stakater Hardened
Artifacts**. Why the tags look the way they do is ADR-014
([docs/adr/ADR-014-release-tags.md](adr/ADR-014-release-tags.md)); this page is
what to put in your tool. Every setting below was run on 2026-12-31 and the
tag it selected is given beside it; the commands and their output are in the
[appendix](#appendix-the-runs). Anything not run is marked ⚠️.

## The tag, in one paragraph

A release is tagged `<upstream-version>-<release>`: `v0.84.0-16`, `9.2.2-4`,
`4.57-5`. `<release>` counts the factory's builds of that upstream version,
from 1, and starts again at 1 on a new upstream version. A tag never moves.
**Pin the digest as well** (`v0.84.0-16@sha256:…`): it is what you run; the
tag is what your updater chooses by. The repository also holds cosign's
`sha256-<digest>` tags (signatures and attestations); every setting below
ignores them.

Images live at `ghcr.io/stakater/hardened/images/<name>` (ADR-013); releases
made before that move stay at `ghcr.io/stakater/ubi/<name>`, and the release
number continues across the two. The settings cover both. Images are private:
your tool needs a read credential for the registry, set the way it sets any
other (not covered here).

## What goes wrong without a setting

| Tool, default setting | What it does with our tags | Seen on 2026-12-31 |
|---|---|---|
| Renovate, docker versioning | Reads `-16` as a variant, like `-alpine`, and only offers a tag with the same suffix | `valkey` `9.2.1-2` offered `9.2.2-2`, not `9.2.2-4`; `prometheus` `v3.16.0-8` and `netbird-signal` `v0.84.0-15` offered nothing |
| Flux, `semver: '>=0.0.0'` | Every tag is a semver pre-release, which a plain range leaves out | "unable to determine latest version from provided list" |
| Argo CD Image Updater, `semver`, no constraint | The same | "no tags … matched constraint" |
| Any `alphabetical` policy or strategy | Text order: `-2` above `-10` | Flux and Argo CD Image Updater, held on `v1.2.3-*`: `v1.2.3-2` |
| Dependabot | Nothing goes wrong | `v0.84.0-15 → -16`, `9.2.1-2 → 9.2.2-4`, `v3.16.0-8 → -16` |

## Renovate

Extend the preset in this repository:

```json
{
  "extends": ["config:recommended", "github>stakater/hardened-images//renovate-presets/hardened-artifacts"]
}
```

It is [`renovate-presets/hardened-artifacts.json`](../renovate-presets/hardened-artifacts.json):
for `ghcr.io/stakater/hardened/images/**`, `ghcr.io/stakater/ubi/**` and
`registry.stakater.io/**`, regex versioning with the release number as the
`build` part, and digests pinned:

```
regex:^v?(?<major>\d+)\.(?<minor>\d+)(?:\.(?<patch>\d+))?-(?<build>\d+)$
```

and a second rule for a four-part upstream version (`25.0.5.1-3`), the
release number as the `revision` part. If you cannot extend a preset from
GitHub, copy its `packageRules` into your own config.

Selected (runs A1 to A6; A6 extends the preset from GitHub): `netbird-signal` `v0.84.0-15 → v0.84.0-16`, `valkey`
`9.2.1-2 → 9.2.2-4`, `prometheus` `v3.16.0-8 → v3.16.0-16`, `seaweedfs`
`4.57-3 → 4.57-5`, digest with each; locally `v1.2.3-2 → v1.2.4-1`, and
`v1.2.3-10` when held on `1.2.3` (numeric, not text); `25.0.5.1-2 → 25.0.6.1-1`.

Notes, each seen in a run:

- Renovate calls a new release of the same upstream version a **patch**
  update. A rule that automerges patches automerges rebuilds; that is usually
  what you want (a rebuild is a base or CVE fix).
- To stay on one upstream version and take only its rebuilds, add
  `"allowedVersions": "/^v1\\.2\\.3-/"` for that image (run A3).
- **Kustomize:** write `newTag: v3.16.0-8@sha256:…`. With `newTag` and
  `digest` as two fields Renovate skips the image
  (`invalid-dependency-specification`; its source says "Kustomize ignores
  newTag when digest is provided"). `kubectl kustomize` (5.7.1) renders
  `newTag: <tag>@<digest>` as `image: …:v3.16.0-8@sha256:…` (run A4).
- **Helm values:** write `tag: v0.84.0-15@sha256:…`. A separate `digest:` key
  is not read: Renovate offered a second digest pin for the tag instead
  (run A5).
- A snapshot name (`v1.4.0_git20261215.1a27121-1`, an upstream with no
  release) matches neither rule and is never moved: move it by hand. An
  `-rN` tag is not ours and matches nothing.

## Dependabot

Nothing to set: its docker tag parser reads a numeric `-N` as part of the
version and orders it as a number.

```yaml
version: 2
updates:
  - package-ecosystem: docker
    directory: /
    schedule: {interval: daily}
```

Selected (runs B1, B2): `v0.84.0-15 → v0.84.0-16`, `9.2.1-2 → 9.2.2-4`,
`v3.16.0-8@sha256:… → v3.16.0-16@sha256:c5b648…` (digest rewritten).

Limits, as seen and as documented:

- No versioning option for docker (`versioning-strategy` is not offered for
  it), so it cannot be held to rebuilds of one upstream version except with
  `ignore` (`update-types` or `versions`). ⚠️ An `ignore` rule was not run.
- In our run it updated the `Dockerfile` and did **not** read a Kubernetes
  manifest in the same directory. ⚠️ Not investigated; for manifests,
  Kustomize or Helm values, use Renovate.

## Flux (image-reflector-controller)

```yaml
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImageRepository
metadata: {name: netbird-signal, namespace: flux-system}
spec:
  image: ghcr.io/stakater/hardened/images/netbird-signal
  interval: 1h
  # secretRef: {name: <your registry read secret>}
---
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImagePolicy
metadata: {name: netbird-signal, namespace: flux-system}
spec:
  imageRepositoryRef: {name: netbird-signal}
  digestReflectionPolicy: IfNotPresent   # our tags never move
  filterTags:
    pattern: '^v?[0-9]+\.[0-9]+(\.[0-9]+)?-[0-9]+$'
  policy:
    semver:
      range: '>=0.0.0-0'   # the -0 admits our tags, which are semver pre-releases
```

Selected (run C1, image-reflector-controller v1.3.1): `netbird-signal`
`v0.84.0-16` with digest `sha256:b1ea4bf3…`, `valkey` `9.2.2-4`, `hermeto`
`0.64.0-1`; locally `v1.2.4-1`.

- To take only the rebuilds of one upstream version, either a range
  `'>=1.2.3-0 <1.2.4-0'` or a `numerical` policy on the extracted number;
  both selected `v1.2.3-10`:

  ```yaml
    filterTags:
      pattern: '^v1\.2\.3-(?P<build>[0-9]+)$'
      extract: '$build'
    policy:
      numerical: {order: asc}
  ```

- Do not use `numerical` without pinning the version in the pattern: it
  would compare `-16` of one version with `-2` of the next.
- Never `alphabetical` (selected `v1.2.3-2`).
- `digestReflectionPolicy: Always` needs `spec.interval` (the API refused it
  without one). `IfNotPresent` is right for tags that never move.
- ⚠️ Not run: `ImageUpdateAutomation` writing the selected tag back to Git.
  The policy's `latestRef` is what it writes; see Flux's documentation for
  the setter markers.
- A four-part upstream version is not semver and is never selected; pin it by
  hand, or use a pattern that holds the version and `numerical` on the
  release number.

## Argo CD Image Updater

From v1 the configuration is an `ImageUpdater` resource (annotations still
work with `useAnnotations: true`):

```yaml
apiVersion: argocd-image-updater.argoproj.io/v1alpha1
kind: ImageUpdater
metadata: {name: hardened-artifacts, namespace: argocd}
spec:
  applicationRefs:
    - namePattern: "my-app"
      images:
        - alias: signal
          imageName: "ghcr.io/stakater/hardened/images/netbird-signal:>0.0.0-0"
          commonUpdateSettings:
            updateStrategy: semver
            allowTags: 'regexp:^v?[0-9]+\.[0-9]+(\.[0-9]+)?-[0-9]+$'
```

The same as Application annotations, for `useAnnotations: true`:

```yaml
metadata:
  annotations:
    argocd-image-updater.argoproj.io/image-list: signal=ghcr.io/stakater/hardened/images/netbird-signal:>0.0.0-0
    argocd-image-updater.argoproj.io/signal.update-strategy: semver
    argocd-image-updater.argoproj.io/signal.allow-tags: regexp:^v?[0-9]+\.[0-9]+(\.[0-9]+)?-[0-9]+$
```

Selected (runs D1 to D3, `argocd-image-updater test`, v1.5.1, the
controller's own selection code): `netbird-signal` `v0.84.0-16`, `valkey`
`9.2.2-4`, `seaweedfs` `4.57-5`, `hermeto` `0.64.0-1`; locally `v1.2.4-1`.
The `ImageUpdater` resource above was accepted by the v1.5.1 CRD
(`kubectl apply --dry-run=server`, run D4).

- The `-0` in the constraint is required: without it nothing is selected.
- Write the constraint as `>0.0.0-0`, not `>=0.0.0-0`: both select the
  same, but Image Updater reads `=` in an image string as the alias
  separator (`alias=image`). Given to the `test` command as
  `ghcr.io/…/netbird-signal:>=0.0.0-0`, it took `ghcr.io/…/netbird-signal:>`
  as the alias and `0.0.0-0` as the image (run D3).
- To take only the rebuilds of one upstream version, narrow `allowTags`:
  `regexp:^v1\.2\.3-[0-9]+$` with `>0.0.0-0` selected `v1.2.3-10`.
- Never `alphabetical` (selected `v1.2.3-2`). `newest-build` orders by the
  image's creation time; ⚠️ not proven here (the test images had none).
- Image Updater writes the tag it selects. ⚠️ Whether it also writes the
  digest for the `semver` strategy was not run; Renovate does.
- ⚠️ Not run: the controller in a cluster with Argo CD, reading the
  constraint from `imageName` and writing back. The `test` command takes the
  constraint as a flag, so the form inside `imageName` (as Image Updater's
  docs write it, `some/image:2.x-0`) was checked only against the CRD.

## Anything else

- **A tool that reads semver** (most do): allow pre-releases (`-0` in the
  range, or its flag), and filter to the release form. Our tags then order
  correctly, because semver compares numeric identifiers as numbers.
- **A tool that sorts tags as text**: do not use it to choose; `-2` sorts
  above `-10`.
- **The registry's own tag list** is in text order too.

## Appendix: the runs

All on 2026-12-31, on an Apple Silicon Mac with Docker 28.4.0. Public GHCR
repositories read anonymously: `ghcr.io/stakater/tools/hermeto` (tags
`0.64.0-1`), `ghcr.io/stakater/ubi/netbird-signal` (`v0.84.0-1` to `-16`),
`…/valkey` (`9.2.1-1`, `-2`, `9.2.2-1` to `-4`), `…/prometheus`
(`v3.16.0-1` to `-16`), `…/seaweedfs` (`4.57-1` to `-5`).

**The local registry.** `REGISTRY_IMAGE` and `CRANE_IMAGE` from `tools.env`,
on a docker network, seeded with one empty image under four tags and one
cosign-style tag:

```sh
docker network create tagsexp
docker run -d --name tagsreg --network tagsexp "$REGISTRY_IMAGE"
tar -cf seed/empty.tar -T /dev/null
docker run --rm --network tagsexp -v "$PWD/seed":/seed "$CRANE_IMAGE" append --insecure -f /seed/empty.tar -t tagsreg:5000/example/app:seed
for t in v1.2.3-1 v1.2.3-2 v1.2.3-10 v1.2.4-1; do
  docker run --rm --network tagsexp "$CRANE_IMAGE" mutate --insecure --label "org.example.tag=$t" -t "tagsreg:5000/example/app:$t" tagsreg:5000/example/app:seed
done
docker run --rm --network tagsexp "$CRANE_IMAGE" tag --insecure tagsreg:5000/example/app:v1.2.3-1 sha256-c5b850f3c02200f1b2b5f7f63116ec8bb52eef402c5ad6c208fc184573694626.sig
docker run --rm --network tagsexp "$CRANE_IMAGE" ls --insecure tagsreg:5000/example/app
```
```
seed
sha256-c5b850f3c02200f1b2b5f7f63116ec8bb52eef402c5ad6c208fc184573694626.sig
v1.2.3-1
v1.2.3-10
v1.2.3-2
v1.2.4-1
```

Digests: `v1.2.3-1` `sha256:c5b850f3…`, `v1.2.3-2` `sha256:fd144621…`,
`v1.2.3-10` `sha256:69bd6728…`, `v1.2.4-1` `sha256:6ab4a415…`. The same way:
`example/app4` (`25.0.5.1-1`, `-2`, `-10`, `25.0.6.1-1`), `example/app-r`
(`v1.2.3-r1`, `-r2`, `-r10`), `example/snap`
(`v1.4.0_git20261215.1a27121-1`, `v1.4.0_git20261216.2b38232-1`,
`v1.4.1-1`). A tag with `+` was refused:

```
$ crane tag --insecure tagsreg:5000/example/app:v1.2.3-1 'v1.2.3+1'
Error: PUT http://tagsreg:5000/v2/example/app/manifests/v1.2.3+1: unexpected status code 404 Not Found: 404 page not found
```

### A. Renovate 44.263.3 (`RENOVATE_IMAGE` in `tools.env`)

Each run: a git repository with the files below and a `renovate.json`, then

```sh
docker run --rm --network tagsexp -v "$PWD":/usr/src/app -w /usr/src/app \
  -e LOG_LEVEL=debug -e RENOVATE_REPORT_TYPE=file -e RENOVATE_REPORT_PATH=/usr/src/app/report.json \
  "$RENOVATE_IMAGE" --platform=local
```

and the report's updates printed per dependency (`depName currentValue [(newValue, updateType, newDigest)]`).
For the local registry the config adds
`{"matchPackageNames": ["tagsreg:5000/**"], "registryUrls": ["http://tagsreg:5000"]}`
and the preset's rules with `matchPackageNames: ["tagsreg:5000/example/**"]`.

**A0, the default (no preset)**, `tools.env`-style pins and a Kubernetes manifest:

```
regex ghcr.io/stakater/tools/hermeto 0.64.0-1 []
regex ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 []
regex ghcr.io/stakater/ubi/prometheus v3.16.0-8 []
regex ghcr.io/stakater/ubi/valkey 9.2.1-2 [('9.2.2-2', 'patch')]
kubernetes tagsreg:5000/example/app v1.2.3-2 []
kubernetes tagsreg:5000/example/app v1.2.3-1 [('v1.2.4-1', 'patch', 'sha256:6ab4a4154234')]
```

Renovate's source (`dist/modules/versioning/docker/index.js`) says why:
`isCompatible` requires `parsed1.suffix === parsed2.suffix && parsed1.release.length === parsed2.release.length`.

**A1, the regex versioning**, the same pins:

```
regex ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 [('v0.84.0-16', 'patch', 'sha256:b1ea4bf39f5d')]
regex ghcr.io/stakater/ubi/prometheus v3.16.0-8 [('v3.16.0-16', 'patch', 'sha256:c5b64826464e')]
regex ghcr.io/stakater/ubi/valkey 9.2.1-2 [('9.2.2-4', 'patch', 'sha256:2e5023e10af7')]
regex ghcr.io/stakater/tools/hermeto 0.64.0-1 []
```

**A2, the preset's two rules, local registry**:

```
kubernetes tagsreg:5000/example/app v1.2.3-2 [('v1.2.4-1', 'patch', 'sha256:6ab4a4154234')]
kubernetes tagsreg:5000/example/app v1.2.3-1 [('v1.2.4-1', 'patch', 'sha256:6ab4a4154234'), ('v1.2.3-1', 'pinDigest', 'sha256:c5b850f3c022')]
kubernetes tagsreg:5000/example/app4 25.0.5.1-2 [('25.0.6.1-1', 'patch', 'sha256:d0b4ef40bc3c')]
kubernetes tagsreg:5000/example/snap v1.4.0_git20261215.1a27121-1 []
kubernetes tagsreg:5000/example/app-r v1.2.3-r2 []
```

**A3, held on 1.2.3** (`"allowedVersions": "/^v1\\.2\\.3-/"`): numeric, not text:

```
kubernetes tagsreg:5000/example/app v1.2.3-2 [('v1.2.3-10', 'patch', 'sha256:69bd67283865')]
kubernetes tagsreg:5000/example/app v1.2.3-1 [('v1.2.3-10', 'patch', 'sha256:69bd67283865')]
```

**A4, the preset over a Dockerfile, a manifest and Kustomize, GHCR**:

```
dockerfile Dockerfile ghcr.io/stakater/ubi/seaweedfs 4.57-3 [('4.57-5', 'patch', 'sha256:5834dcb10a8d')]
kubernetes deploy/app.yaml ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 [('v0.84.0-16', 'patch', 'sha256:b1ea4bf39f5d')]
kubernetes deploy/app.yaml ghcr.io/stakater/ubi/valkey 9.2.1-2 [('9.2.2-4', 'patch', 'sha256:2e5023e10af7'), ('9.2.1-2', 'pinDigest', 'sha256:4946eeacb49a')]
kustomize overlay/kustomization.yaml ghcr.io/stakater/ubi/prometheus v3.16.0-8 [('v3.16.0-16', 'patch', 'sha256:c5b64826464e')]
```

with `newTag: v3.16.0-8@sha256:80d80689…` in the Kustomization. With
`newTag: v3.16.0-8` and `digest: sha256:80d80689…` as two fields, the same
run gave `kustomize … v3.16.0-8 [] invalid-dependency-specification`.

**A5, Helm values**:

```
helm-values chart/values.yaml ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 sha256:50fbe252 [('v0.84.0-16', 'patch', 'sha256:b1ea4bf39f5d')]
helm-values chart/values.yaml ghcr.io/stakater/ubi/valkey 9.2.1-2 None [('9.2.2-4', 'patch', 'sha256:2e5023e10af7'), ('9.2.1-2', 'pinDigest', 'sha256:4946eeacb49a')]
```

The first with `tag: v0.84.0-15@sha256:50fbe252…`; the second with
`tag: 9.2.1-2` and a separate `digest:` key, which Renovate did not read
(current digest `None`).

**A6, the preset extended from GitHub**, after it merged (#1002), with
`"extends": ["github>stakater/hardened-images//renovate-presets/hardened-artifacts"]`
and the manifest of A4. Anonymous, GitHub's API refused the preset fetch
("403 (rate limit exceeded)"); with a GitHub token in `GITHUB_COM_TOKEN`:

```
kubernetes ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 regex:^v?(?<major>\d+)\.(?<minor>\d+)(?:\.(?<patch>\d+))?-(?<build>\d+)$ [('v0.84.0-16', 'patch', 'sha256:b1ea4bf39f5d')]
kubernetes ghcr.io/stakater/ubi/valkey 9.2.1-2 regex:… [('9.2.2-4', 'patch', 'sha256:2e5023e10af7'), ('9.2.1-2', 'pinDigest', 'sha256:4946eeacb49a')]
```

A self-hosted Renovate needs a GitHub token to read a `github>` preset
reliably; the hosted Renovate app has one.

### B. Dependabot CLI v1.99.0

`dependabot-v1.99.0-darwin-arm64.tar.gz` from github.com/dependabot/cli
releases, its published md5 `7fc406cbd8c530a87fc2a75aa55c69e4` checked. It
pulled `ghcr.io/dependabot/dependabot-updater-docker@sha256:af3ffa80…` and
`ghcr.io/dependabot/proxy@sha256:34a3aa26…` itself and verified them.

```sh
DOCKER_HOST=unix://$HOME/.docker/run/docker.sock dependabot update docker local/repo --local repo
```

**B1**, a `Dockerfile` `FROM ghcr.io/stakater/ubi/netbird-signal:v0.84.0-15` and a `Dockerfile.valkey` `FROM ghcr.io/stakater/ubi/valkey:9.2.1-2`:

```
updater | INFO Latest version is 9.2.2-4
updater | | created | stakater/ubi/netbird-signal ( from v0.84.0-15 to v0.84.0-16 ) |
updater | | created | stakater/ubi/valkey ( from 9.2.1-2 to 9.2.2-4 )               |
```

**B2**, `FROM ghcr.io/stakater/ubi/prometheus:v3.16.0-8@sha256:80d80689…` and `k8s/deploy.yaml` with `image: ghcr.io/stakater/ubi/netbird-signal:v0.84.0-15@sha256:50fbe252…`:

```
updater | | created | stakater/ubi/prometheus ( from v3.16.0-8 to v3.16.0-16 ) |
Dockerfile => FROM ghcr.io/stakater/ubi/prometheus:v3.16.0-16@sha256:c5b64826464e750e362cd2e2558e0b00fd287b0eeabf1e3c32b70482b8950747
```

The manifest was not updated.

### C. Flux image-reflector-controller v1.3.1, on kind

kind v0.33.0 with `KIND_NODE_IMAGE` from `tools.env` (Kubernetes v1.36.4);
the release's `image-reflector-controller.crds.yaml` and
`image-reflector-controller.deployment.yaml`, their sha256 checked against
the release's checksums file (`a57524be…`, `89d5a125…`), the image pinned
`ghcr.io/fluxcd/image-reflector-controller:v1.3.1@sha256:2b9bc474a0f806353e2367fad5cb1e05962c8c8f697979201446aa612b4cc532`.
The local registry joined the `kind` network; `ImageRepository` with
`insecure: true` for it.

```sh
kubectl apply -f image-reflector-controller.crds.yaml
sed "s#image: fluxcd/image-reflector-controller:v1.3.1#image: $IRC#" image-reflector-controller.deployment.yaml | kubectl -n flux-system apply -f -
kubectl apply -f policies.yaml
kubectl -n tags get imagepolicies -o custom-columns='NAME:.metadata.name,READY:…,LATEST:.status.latestRef.tag,DIGEST:.status.latestRef.digest,MSG:…'
```

**C1**:

```
NAME                           READY   LATEST       DIGEST                                                                    MSG
hermeto                        True    0.64.0-1     sha256:726ccb6023ac06bf02942e63db748cf4332ff4b66b2bdddecc4a6fbe77174b28   Latest image tag for ghcr.io/stakater/tools/hermeto resolved to 0.64.0-1 with digest sha256:726ccb…
local-app-1-2-3-alphabetical   True    v1.2.3-2     <none>                                                                    Latest image tag for tagsreg:5000/example/app resolved to v1.2.3-2
local-app-1-2-3-numerical      True    v1.2.3-10    <none>                                                                    Latest image tag for tagsreg:5000/example/app resolved to v1.2.3-10
local-app-1-2-3-semver         True    v1.2.3-10    <none>                                                                    Latest image tag for tagsreg:5000/example/app resolved to v1.2.3-10
local-app-semver-plain         False   <none>       <none>                                                                    unable to determine latest version from provided list
netbird-signal                 True    v0.84.0-16   sha256:b1ea4bf39f5d732b24cd1edc886614b229d3bb4247804453c9a70520f381d3ef   Latest image tag for ghcr.io/stakater/ubi/netbird-signal resolved to v0.84.0-16 with digest sha256:b1ea4bf3…
valkey                         True    9.2.2-4      sha256:2e5023e10af7bdb38afdcc77f97ae1423af78ac6b73c044dc628d668d22cd981   Latest image tag for ghcr.io/stakater/ubi/valkey resolved to 9.2.2-4 with digest sha256:2e5023e1…
local-app-newest-tag           True    v1.2.4-1     <none>                                                                    Latest image tag for tagsreg:5000/example/app resolved to v1.2.4-1
```

`local-app-semver-plain` is `semver: {range: '>=0.0.0'}`; `-semver` is
`'>=1.2.3-0 <1.2.4-0'`; `-numerical` and `-alphabetical` filter
`^v1\.2\.3-…$`; `-newest-tag` is the recommended policy without digest
reflection. With `digestReflectionPolicy: IfNotPresent` on the plain-HTTP
local registry the policy failed fetching the digest over HTTPS
(`http: server gave HTTP response to HTTPS client`), although its
`ImageRepository` is `insecure: true`; on GHCR it works (above). ⚠️ An
artefact of the test registry; not investigated further. With
`digestReflectionPolicy: Always` and no `interval` the API refused the
object: `spec.interval must be set when spec.digestReflectionPolicy is set to 'Always'`.

### D. Argo CD Image Updater v1.5.1, its `test` command

`quay.io/argoprojlabs/argocd-image-updater:v1.5.1@sha256:7f85ddf6089fe61be3b7e05f3d9d3aa9376076a884e83477d6249784e00305f9`
(`argocd-image-updater: v1.5.1+26b243c`), on the `kind` network with the kind
cluster's kubeconfig (the command needs one), and for the local registry a
`registries.conf` with `insecure: yes`:

```sh
docker run --rm --network kind -v "$PWD/aiu":/aiu "$AIU" test --kubeconfig /aiu/kubeconfig \
  --registries-conf-path /aiu/registries.conf --loglevel info <image> [flags]
```

**D1, local registry** (last line of each):

```
test tagsreg:5000/example/app                                   no tags for image tagsreg:5000/example/app matched constraint ""
test … --semver-constraint '>=1.2.3-0'                          latest image according to constraint is tagsreg:5000/example/app:v1.2.4-1
test … --semver-constraint '>=1.2.3-0 <1.2.4-0'                 latest image according to constraint is tagsreg:5000/example/app:v1.2.3-10
test … --semver-constraint '>=1.2.3-0 <1.2.4'                   latest image according to constraint is tagsreg:5000/example/app:v1.2.4-1
test … --allow-tags 'regexp:^v1\.2\.3-[0-9]+$' --semver-constraint '>=0.0.0-0'   … tagsreg:5000/example/app:v1.2.3-10
test … --update-strategy alphabetical --allow-tags 'regexp:^v1\.2\.3-[0-9]+$'    … tagsreg:5000/example/app:v1.2.3-2
test tagsreg:5000/example/app-r --semver-constraint '>=0.0.0-0' … tagsreg:5000/example/app-r:v1.2.3-r2
test tagsreg:5000/example/app4 --semver-constraint '>=0.0.0-0'  no newer version of image found
```

(`<1.2.4` admits `1.2.4-1`, a pre-release of 1.2.4: write `<1.2.4-0`.)

**D2, GHCR**, `--allow-tags 'regexp:^v?[0-9]+\.[0-9]+(\.[0-9]+)?-[0-9]+$' --semver-constraint '>=0.0.0-0'`:

```
ghcr.io/stakater/ubi/netbird-signal   latest image according to constraint is ghcr.io/stakater/ubi/netbird-signal:v0.84.0-16
ghcr.io/stakater/ubi/valkey           latest image according to constraint is ghcr.io/stakater/ubi/valkey:9.2.2-4
ghcr.io/stakater/tools/hermeto        latest image according to constraint is ghcr.io/stakater/tools/hermeto:0.64.0-1
ghcr.io/stakater/ubi/seaweedfs        latest image according to constraint is ghcr.io/stakater/ubi/seaweedfs:4.57-5
ghcr.io/stakater/ubi/netbird-signal (no flags)   no tags for image ghcr.io/stakater/ubi/netbird-signal matched constraint ""
```

**D3, the constraint without `=`**, `--allow-tags` as in D2:

```
test ghcr.io/stakater/ubi/netbird-signal --semver-constraint '>0.0.0-0'   latest image according to constraint is ghcr.io/stakater/ubi/netbird-signal:v0.84.0-16
test ghcr.io/stakater/ubi/valkey --semver-constraint '>0.0.0-0'           latest image according to constraint is ghcr.io/stakater/ubi/valkey:9.2.2-4
test tagsreg:5000/example/app --semver-constraint '>0.0.0-0'              latest image according to constraint is tagsreg:5000/example/app:v1.2.4-1
test tagsreg:5000/example/app --allow-tags 'regexp:^v1\.2\.3-[0-9]+$' --semver-constraint '>0.0.0-0'   … tagsreg:5000/example/app:v1.2.3-10
test 'ghcr.io/stakater/ubi/netbird-signal:>=0.0.0-0' …                   image_alias="ghcr.io/stakater/ubi/netbird-signal:>" image_name=0.0.0-0 … could not get tags
```

**D4, the resource against the CRD**: `config/crd/bases/argocd-image-updater.argoproj.io_imageupdaters.yaml`
at v1.5.1 (sha256 `8ed9fabe…`) applied to the kind cluster, then the
`ImageUpdater` of this page:

```
$ kubectl apply --dry-run=server -f iu.yaml
imageupdater.argocd-image-updater.argoproj.io/hardened-artifacts created (server dry run)
```

### E. This repository's own `renovate.json`

The factory pins some of its own images in `tools.env` (and `test-pins.env`)
and versions them with the preset's regex (story R.3; `tests/run.sh`, "the
factory's own images and tools are versioned as <upstream-version>-<release>",
fails on docker versioning). Run A's command over a copy of `renovate.json`
and `tools.env`, 2026-12-31, the factory's images only:

```
regex ghcr.io/stakater/tools/hermeto 0.64.0-1 []
regex ghcr.io/stakater/ubi/crossplane v2.5.0-2 [('v2.5.0-15', 'patch', 'sha256:a7fa919068d3')]
regex ghcr.io/stakater/ubi/openbao v2.7.3-1 [('v2.7.3-18', 'patch', 'sha256:e2bf841d0908')]
regex ghcr.io/stakater/ubi/netbird-management v0.84.0-13 [('v0.84.0-16', 'patch', 'sha256:c702cc3192c1')]
regex ghcr.io/stakater/ubi/netbird-signal v0.84.0-15 [('v0.84.0-16', 'patch', 'sha256:b1ea4bf39f5d')]
regex ghcr.io/stakater/ubi/netbird v0.84.0-2 []
regex ghcr.io/stakater/ubi/prometheus v3.16.0-8 [('v3.16.0-16', 'patch', 'sha256:c5b64826464e')]
regex ghcr.io/stakater/ubi/function-kcl v0.13.3-1 [('v0.13.3-11', 'patch', 'sha256:d6bfcb4986b4')]
regex ghcr.io/stakater/ubi/provider-family-aws v2.10.0-1 []
regex ghcr.io/stakater/ubi/kcp v0.33.6-6 [('v0.33.6-15', 'patch', 'sha256:3c43c89cfef9')]
regex ghcr.io/stakater/ubi/seaweedfs 4.57-3 [('4.57-5', 'patch', 'sha256:5834dcb10a8d')]
regex ghcr.io/stakater/ubi/valkey 9.2.1-2 [('9.2.2-4', 'patch', 'sha256:2e5023e10af7')]
```

Before the change (run A0) the same pins were offered nothing, except
`valkey`, offered `9.2.2-2`. `hermeto`, `netbird` and `provider-family-aws`
have no newer release (or none Renovate can read anonymously).
