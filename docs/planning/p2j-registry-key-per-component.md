# P.2j — one Red Hat registry key per component, in its own GitHub environment

Story: `docs/roadmap.md` P.2j (🔨 approved by the owner 2026-12-08, Jira
SA-10202). Decision: ADR-002 revision 15.

## Why (one paragraph)

A component Red Hat hosts (setup A) has its own registry login: the username
is derived from the component ID, and Red Hat issues a key. Until now every
key lived in one repository secret, `RH_REGISTRY_KEYS`, a JSON object keyed
by component ID. GitHub limits one secret to 48 KB, and the owner expects
that limit to be reached at about 40 components (2026-12-08). Each key
therefore needs its own secret. A repository secret per image
(`RH_REGISTRY_PASSWORD_<IMAGE>`) would have to be read by a computed name,
`secrets[format(...)]`, which zizmor flags because it hands the job every
secret of the repository. A GitHub environment per component does not: the
job names the environment, reads a secret of a fixed name, and gets only that
component's key.

## Governing constraints

- ADR-002 rule 5 as revised (rev 15): one API key for every component
  (`RH_PYXIS_TOKEN`); one registry key per component, in environment
  `rh-<image>`, secret `RH_REGISTRY_KEY`.
- `docs/hardened-actions.md`: zizmor must pass; no secret read by a computed
  name (`tests/run.sh`, `no_per_image_secrets`, kept).
- `CLAUDE.md`: secrets by reference only, never printed; human steps stay
  human (a person makes each environment and pastes its key).

## Prior art

`docs/references.md` §22: GitHub environment secrets with deployment branch
policies; zizmor's `overprovisioned-secrets` audit.

## Design

- **Where a key lives:** environment `rh-<image>` (the directory name under
  `images/`), secret `RH_REGISTRY_KEY`, deployment branches limited to `main`.
- **`scripts/rh-registry-login.sh`:** reads `RH_REGISTRY_KEY` first. While
  `RH_REGISTRY_KEYS` still exists it is read when `RH_REGISTRY_KEY` is empty,
  so a component whose environment is not made yet keeps publishing. Exit 3
  (no key, skip loudly) names the environment and the secret to make.
- **`build-certify.yaml`, job `to Red Hat`:** `environment: rh-<image>`, from
  a new `build` output `name`; the login step passes `RH_REGISTRY_KEY` (the
  environment's) and `RH_REGISTRY_KEYS` (the fallback). `RH_REGISTRY_KEY` is
  declared as an optional `workflow_call` secret only so the linter knows it;
  no caller passes it, and GitHub uses the environment's.
  ⚠️ A job that names an environment that does not exist makes it, empty.
  Only a component with a Partner Connect ID reaches this job, so at worst a
  new component gets an empty `rh-<image>`, and the login skips as before.
- **`.github/workflows/rh-login-check.yaml`:** `workflow_dispatch` with input
  `image`; checks the name, opens `rh-<image>`, reads the component ID from
  `image.yaml`, runs `rh-registry-login.sh`, logs out. Pushes nothing. A
  missing key is a failure here, not a skip.

## Checks (red first)

In `tests/run.sh`, before the change:
1. `rh-registry-login.sh` logs in with `RH_REGISTRY_KEY`, the key on stdin.
2. `RH_REGISTRY_KEY` wins over an entry in `RH_REGISTRY_KEYS`.
3. With neither, exit 3, and the message names `rh-<image>` and
   `RH_REGISTRY_KEY`.
4. `build-certify.yaml`'s `to Red Hat` job names environment `rh-<image>`
   and gives the login step `secrets.RH_REGISTRY_KEY`.
5. `rh-login-check.yaml` is dispatch-only, names environment `rh-<image>`,
   and pushes nothing (no `push`, `copy-image` or `preflight-submit`).

## Human steps and outward-facing actions

- The owner makes each environment and its key (done 2026-12-08 for
  `rh-opencost`, `rh-dex`, `rh-prometheus`; `rh-kube-state-metrics` made,
  key not yet).
- After merge: dispatch `rh-login-check` for opencost, dex and prometheus,
  and record each result here, before the owner makes the rest.
- Deleting `RH_REGISTRY_KEYS` is the owner's, once every hosted component has
  its environment; then the fallback is removed (follow-up).

## Out of scope

- Publishing to Red Hat (blocked today by the libzstd CVE in the UBI base,
  SA-10193). The login check proves the keys without a publish.
- Component IDs for images that have none.

## Done means

The five checks pass and `make verify` is green; after merge the login check
passes for the three environments that have a key, recorded below with the
run links.

## Results

Recorded 2026-12-09.

**Keys, by `rh-login-check`** (2026-12-08, after #337 merged), each logged in
to `quay.io` as its own component's robot account:

| Image | Environment | Run |
|---|---|---|
| opencost | `rh-opencost` | https://github.com/stakater/hardened-images/actions/runs/48176777974 |
| prometheus | `rh-prometheus` | https://github.com/stakater/hardened-images/actions/runs/48176784249 |
| dex (with `component-id`, before its ID was merged) | `rh-dex` | https://github.com/stakater/hardened-images/actions/runs/48176789991 |

**Publishes to Red Hat, end to end** (build, CVE gate, GHCR, OpenShift level
2, copy by digest, sign, preflight submit). This also settles the ⚠️ in the
PR: the reusable workflow's job read the environment's secret.

| Image | Release | Red Hat digest | Key from | Run |
|---|---|---|---|---|
| opencost | `v1.121.5-12` | `sha256:83b3d6b5bc53aa458a9d07b97d41de53623087c5e1fe7ac237299490f2343e2e` | `rh-opencost` | https://github.com/stakater/hardened-images/actions/runs/48199860412 |
| prometheus | `v3.16.0-10` | `sha256:113252fd2b9f2b07a0fff18ff91eb729352a39dbd082326e4f24e97924d856fc` | `rh-prometheus` | same run |
| kube-state-metrics | `v2.20.0-8` | `sha256:dd1c3119f79f28fdba9de1364fe73bd2cf9ca5491d215fbc7b884ef54a477b6b` | `RH_REGISTRY_KEYS` (fallback: `rh-kube-state-metrics` had no key) | same run |
| dex (first push to Red Hat) | `v2.46.1-9` | `sha256:692e5962d048be748b08b565f80256daba97fd6b1639fca8ba6b0adcf071a8d2` | `rh-dex` | https://github.com/stakater/hardened-images/actions/runs/48205718802 |

Each: `preflight-submit: ... passed and was submitted to component <id>`.
Submitted is not certified: Red Hat's listing is checked separately.
