# L.4 — Erlang and Elixir as an image's main language, starting with RabbitMQ

Status: 👍 approved by the owner 2026-12-20 ("add story so, we can start on
it"). Jira SA-10501, which blocks RabbitMQ's admission (SA-10462). Step 0 is a
spike: its result decides steps 1 and 2, and is written back here.

## Why (one paragraph)

RabbitMQ is on the catalogue's list (SA-10462), and an agent stopped on it
because the factory cannot build Erlang. Neither half of the usual path exists:
Hermeto 0.66.0 (2026-12-15) has no fetcher for Erlang or Elixir dependencies
(its README lists gomod, maven, npm, pnpm, yarn, pip, uv, bundler, cargo, rpm
and generic; read 2026-12-20), and UBI 9's repositories carry no Erlang
(`dnf list --available 'erlang*'` in `registry.access.redhat.com/ubi9/ubi`:
"No matching Packages", 2026-12-20). RabbitMQ needs Erlang/OTP at run time and
Elixir to build its command-line tools.

## Governing constraints

- Build from source at a pinned commit; no network in the build; every input
  pinned by digest (`CLAUDE.md` invariants 1–3; ADR-003).
- Typed fetchers only; `generic` only for a build tool's signed release tarball
  (ADR-003 rule 4, decision 16). A main source from a tarball is new: an
  ADR-003 revision, if step 0 chooses it.
- A new language is an ADR-003 decision, as Rust (13), C/C++ (14) and Java
  (18) were.
- RabbitMQ is MPL-2.0 (its core and tier-1 plugins; some OCF files Apache-2.0,
  per its LICENSE): ask-first, so the owner's sign-off for this image, in
  `docs/licences.yaml` (check-image rule 37), before its pull request merges.
- Bash 3.2 and 5; one step, one script; red before green.

## Prior art

- RabbitMQ publishes, per release, a source tarball and its signature:
  `rabbitmq-server-4.4.2.tar.xz` and `.asc` (GitHub release v4.4.2, seen
  2026-12-20). Distributions build from it. ⚠️ Whether it carries every
  third-party dependency (erlang.mk fetches them otherwise): step 0.
- Erlang/OTP builds from source with autotools (`./configure && make`); Elixir
  builds with `make` on an installed Erlang. Both release signed tags: OTP-29.2
  (2026-12-09), Elixir v1.20.5 (2026-10-29).
- ⚠️ Fedora and Red Hat package Erlang for RHEL (EPEL / RabbitMQ's own
  `erlang` RPMs): how they build offline is worth reading in step 0.
- Our own: `images/postgresql-17` (C from source, build tools from signed
  tarballs, UBI packages from a lockfile), `images/nfs-server-provisioner`
  (extra sources).

## Design

### Step 0 — spike (decides steps 1 and 2; nothing merges)

1. Download `rabbitmq-server-<version>.tar.xz` and `.asc` for the latest
   release; verify the signature with RabbitMQ's published key; list what the
   tarball holds under `deps/`, and compare with what `make` would fetch
   (`make list-deps` or erlang.mk's `deps.log` from a networked build).
2. In a UBI build stage: Erlang/OTP from its pinned tag (its C dependencies,
   OpenSSL and ncurses, from UBI packages and their headers), then Elixir, then
   `make` RabbitMQ from the tarball with `--network=none`.
3. Record: does the offline build pass; what it fetched, if anything; how long
   each stage takes; the runtime's size.

### Step 1 — the language (ADR-003 revision)

If the tarball is complete: a signed upstream source tarball may stand in for
the pinned commit (its tag's commit recorded too, and the tarball's contents
compared with the tag's tree for what is not dependencies). If not: a Hex
fetcher in our patched Hermeto (`tools/hermeto/`, ADR-003 decision 12), with
its patch offered upstream. Erlang/OTP and Elixir as extra sources built in
build stages, never shipped beyond the Erlang runtime RabbitMQ needs.

### Step 2 — RabbitMQ

`/add-image` with the step 1 pattern. Functional test: publish a message to a
queue and consume it back over AMQP from a client pod; control: a queue nobody
published to returns nothing. Smoke: the management port's health endpoint,
under restricted pod security.

## Checks (red first)

- Step 1: a `tests/run.sh` case for each new rule (a tarball whose signature
  does not verify fails; a dependency fetched at build time fails the offline
  build).
- Step 2: the image's pipeline, including the stand-in run that must fail.

## Human steps and outward-facing actions

The owner's MPL-2.0 sign-off for RabbitMQ (SA-10462). A Hermeto patch, if
needed, offered upstream by a person (`CLAUDE.md`, upstream contributions).

## Out of scope

Other Erlang software (later images reuse the pattern); RabbitMQ's cluster
operator (a separate image, its own ticket).

## Done means

ADR-003 revision merged; RabbitMQ's image passes its pull request's pipeline
offline with its functional test; `/add-image` names RabbitMQ as the Erlang
precedent; SA-10501 and SA-10462 closed.
