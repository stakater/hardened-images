# J.1 — a JavaScript-only image: NetBird's dashboard

Story: `docs/roadmap.md` J.1 (👍 Approved 2026-12-04 by the owner, who asked
for this build directly). Driver: SCO deploys NetBird and pulls its web UI
from `docker.io/netbirdio/dashboard` (`approved/in-use/sco.yaml`, group
`rebuild`, issue #123, Jira SA-9827). The AGPL-3.0 sign-off it waited for was
given by the owner on 2026-12-04.

## Why (one paragraph)

SCO runs NetBird's management, signal and relay servers from this factory, but
its dashboard still comes from upstream's Alpine image (nginx, supervisord,
certbot). That image is not built from source, not gated by our scanners, and
not on a UBI base. SCO will eventually run NetBird headless, but it needs the
dashboard now. The dashboard is the factory's first image with no Go: a
Next.js app compiled to static files, served by nginx. Two things are new:
an npm-only build, and a runtime base that is not `ubi-minimal`, because the
factory cannot build nginx (C) and the image needs a web server.

## Governing constraints

- ADR-002 rule 1: admission. (a) no Red Hat image of the dashboard (catalog
  searched 2026-12-04: NetBird lists only its client and reverse proxy);
  (b) AGPL-3.0, approved by the owner 2026-12-04 (`docs/licences-tldr.md`);
  (c) release v2.100.0 on 2026-11-27; (d) consumer SCO.
- ADR-002 rule 2 / ADR-003 decision 1: source at the pinned commit of tag
  v2.100.0 (`d189556664bb0445495b49f0e656d330d81013da`); no upstream binary.
  Upstream's release also downloads a prebuilt IronRDP bundle (JS + WASM from
  `netbirdio/IronRDP`): **not** included (it would be a binary we did not
  build, and a `generic` download, ADR-003 decision 4).
- ADR-003 decisions 2, 3, 8: npm dependencies from `package-lock.json` with
  Hermeto's typed `npm` fetcher; the Node stage runs with the network off; the
  Node image is pinned by digest.
- ADR-004: the runtime base is a digest-pinned UBI image. Revision 3 adds the
  case of a UBI application image (`ubi9/nginx-126`).
- ADR-009: labels; the base's s2i labels that would mislead (`usage`,
  `io.openshift.expose-services`, the s2i script URLs) are overridden.
- ADR-010: a bats functional test with a control; the smoke test's mutation
  check must fail it with the UBI-minimal stand-in.
- CLAUDE.md: `staging.visibility: public` only by the owner's decision (given 2026-12-05); no component ID.

## Prior art

- Upstream's own `docker/Dockerfile.ubi` and `docker/Dockerfile.rootless`:
  nginx on UBI, port 8080, UID 10001 in group 0, temp paths in `/tmp/nginx`,
  start-up script as entrypoint and nginx as command. We copy this layout.
- Red Hat's `ubi9/nginx-1xx` images (sclorg `nginx-container`), documented by
  Red Hat as a base for serving static content. `docs/references.md` §18.
- `images/prometheus` (story P.1b): a JavaScript stage in the same
  Containerfile, prefetched by Hermeto, Node pinned by digest.

## Design

`images/netbird-dashboard/`:

- `image.yaml`: `build.prefetch: '{"type": "npm", "path": "."}'`;
  `upstream.license: AGPL-3.0-only` (as `netbird-management`; ⚠️ the
  repository ships the AGPL text without saying "only" or "or later");
  `smoke.port: 8080`, `smoke.path: /`, `smoke.env` with the variables
  upstream's start-up script requires, `smoke.writable: [/tmp]`;
  `test.command`: `nginx -t` on the image's configuration;
  `test.version.none` (a static site has no binary to ask; the version is
  compiled into the JavaScript as `NEXT_PUBLIC_DASHBOARD_VERSION`);
  `test.badConfig`: the start-up script with no configuration must refuse
  and name the missing variable. Consumers: SCO.
- `Containerfile`:
  1. build stage on `node:24.21.0-bookworm` (same digest as Prometheus):
     `npm ci --offline --ignore-scripts`, `echo '{}' > .local-config.json`
     (as upstream's CI), `npm run build` (next build + postbuild) with
     `NEXT_PUBLIC_DASHBOARD_VERSION=<tag>` and telemetry off, then upstream's
     `docker/third-party-licenses.mjs` for the licence texts of the bundled
     packages. Upstream's nginx files and start-up script are copied with
     their paths moved from `/usr/share/nginx/html` and `/etc/nginx/http.d`
     to `/tmp/netbird-dashboard/...`, port 80 → 8080, `user nginx;`
     removed; the build fails if any old path is left.
  2. runtime stage on `registry.access.redhat.com/ubi9/nginx-126` by digest:
     the static site and nginx's per-site files in `/opt/netbird-dashboard`,
     read-only; `/etc/nginx/netbird.conf` (upstream's nginx.conf, a new file,
     so no RPM-owned file is changed, preflight HasModifiedFiles);
     upstream's start-up script at `/usr/local/init_react_envs.sh`.
     Entrypoint `/usr/local/bin/netbird-dashboard-prepare` (written in the
     build stage): copies `/opt/netbird-dashboard` to `/tmp/netbird-dashboard`
     fresh on every start, makes `/tmp/nginx`, then runs its arguments.
     Command: upstream's start-up script, then nginx in the foreground.
     User 1001, group 0.
- **Dropped from upstream's image:** supervisord and certbot (TLS ends at
  SCO's Gateway), Let's Encrypt cron, the IronRDP bundle (the in-browser RDP
  client does not load; SSH and everything else work).
- **Kept:** the same environment variables, the same start-up script
  (envsubst into the bundled config and `OidcTrustedDomains.js`, the CSP
  header), port 8080 as upstream's rootless and UBI images.
- **Difference a deployer must know:** the start-up script is part of the
  command, not the entrypoint, because the image's start test must exit 0 with
  no configuration (rule 11). A deployment that sets `args` replaces it; set
  only `env`. `/tmp` must be writable (an `emptyDir`).
- `renovate.json`: not changed here. `ubi9/nginx-126` digest refreshes should
  be automerged like `ubi-minimal`'s (its only route for OS fixes, ADR-003
  §5), but a change to `renovate.json` rebuilds every image on its pull
  request (DX.3), so it is a follow-up pull request; until then a person
  merges them.

Not changing: any script or workflow, ADR-003, the Go template.

## Checks (red first)

- Static: `make verify` rejects the directory until `image.yaml` and the
  Containerfile agree (rules 3–23); it is the red for the scaffold.
- Image: `test.command` (`nginx -t` with the shipped config) exits 0;
  `test.badConfig` must exit non-zero and say
  `AUTH_AUTHORITY or AUTH0_DOMAIN environment variable must be set`.
- Cluster: the generic smoke pod (read-only root, arbitrary UID, no
  capabilities, no internet, `/tmp` an emptyDir) answers `GET /`.
- Functional (`functional/test.bats`): a pod of its own with values unique to
  the run serves the dashboard's HTML; its `OidcTrustedDomains.js` and the
  JavaScript the page loads carry the run's management URL and authority, and
  no `$PLACEHOLDER`; control: the smoke pod, same image, other values, does
  not serve this run's values. Re-runnable (names carry the run), and the
  smoke test's mutation check shows it fails with UBI minimal.
- End to end: the PR's CI run (prefetch, offline build, scanners, preflight).
  No local build (owner's instruction, 2026-12-04).

## Human steps and outward-facing actions

- Review and merge (merging publishes to GHCR, public: the owner decided on
  2026-12-05 that this package is public, as for the NetBird servers).
- Partner Connect component, export questionnaire, registry key in
  `RH_REGISTRY_KEYS`, only if this image is to be certified.
- Offer nothing upstream: there is no deviation.

## Out of scope

- SCO's chart switching to the image (SCO's repository, SA-9827).
- Running NetBird headless (SCO's plan).
- Building IronRDP from source (a Rust/WASM build: a story of its own if SCO
  needs in-browser RDP).
- A test against a real NetBird management server and identity provider
  (needs the NetBird stack test, roadmap backlog).

## Done means

The roadmap Done line; `make verify` green; the PR's CI green at every stage;
README Status row, `docs/licences-tldr.md`, `docs/licences.md`, ADR-004 rev 3
and `docs/references.md` §18 updated. Open ⚠️: AGPL "only" vs "or later";
the CVE surface of the larger base (311 RPMs).
