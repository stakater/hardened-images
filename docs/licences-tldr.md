# Licences in one page

Every image here is someone else's software. Its licence says what we are
allowed to do with it. This page is the short version;
[licences.md](licences.md) has the detail.

Not legal advice. When in doubt, ask before you build.

## The three groups

| | Licences | In plain words |
|---|---|---|
| ✅ **Fine** | Apache-2.0, MIT, BSD, ISC, Zlib, Unicode-3.0 (ICU), CC0-1.0, OFL-1.1 (fonts), BSL-1.0 (Boost; not BUSL), MIT-0, PSF-2.0 and Python-2.0 (Python) | Use it, change it, ship it, sell it. Just keep the licence file and the credits |
| ⚠️ **Ask first** | MPL-2.0, PostgreSQL, LGPL, GPL, AGPL | Allowed, but you owe something back. A person at Stakater must say yes |
| ⛔ **Never** | BUSL, SSPL, Elastic License, "source-available", no licence file | Not allowed for what we do. Do not build it |

## What you owe, licence by licence

| Licence | You can | You must | You must not |
|---|---|---|---|
| **Apache-2.0, MIT, BSD, ISC, Zlib, Unicode-3.0, CC0-1.0, BSL-1.0, MIT-0, PSF-2.0, Python-2.0** | Do almost anything, including sell it | Keep the licence file and the credits | Pretend the original project backs you |
| **PostgreSQL** | Same as above | Same as above | Same as above |
| **MPL-2.0** | Change it, ship it, sell it | Share the files **you changed** | Hide your changes to their files |
| **GPL** | Change it, ship it, sell it | Share the **whole** source of what you ship | Build it into closed software and ship that |
| **AGPL** | Everything GPL allows | Everything GPL requires. Plus: if you **change it and run it as a service**, let the users of that service get your version's source | Run a changed version as a service and keep the changes secret |
| **BUSL, SSPL, Elastic** | Read the code | — | Use it the way we would: ship it, or run it as a service |

## Three rules that cover most cases

1. **Keep the paperwork.** Every image carries the licence file and the credits.
   The pipeline does this for you.
2. **Our changes are public.** We only change dependency versions, and those
   changes live in this repository. That is what MPL, GPL and AGPL ask for.
3. **Run it next to your product, not inside it.** A component in its own
   container, talking over an API, keeps its licence to itself. Copying its code
   into your own product does not.

## Things that catch people out

- **The name is not included.** No licence lets us use a project's name or logo
  as our own. We say "Stakater build of X".
- **One repository can have two licences.** NetBird's client is BSD; its servers
  are AGPL. Check the part you are building.
- **Licences change, both ways.** Vault went from MPL to BUSL; Redis went to
  source-available and then added AGPLv3 again in Redis 8. Check the project's
  own licence page, at the version, before saying "allowed" or "not allowed",
  and write the date you checked ([licences.md](licences.md), "Check before
  you claim").
- **A Helm chart has its own licence.** Usually the project's, not always:
  Vault's chart is MPL while Vault is BUSL; NetBird's chart is BSD while its
  servers are AGPL. Record each wrapped chart's licence; one that is not in
  "Fine" needs a yes, like an image ([licences.md](licences.md), "Helm charts").
- **AGPL and customers.** Some companies do not allow AGPL software on their own
  systems. If a product installs an AGPL component at the customer's, make it
  optional.

## Who said yes to what

Each image's sign-off, and what it compiles in, is in that image's own file,
[licences/images/](licences/images/)`<name>.yaml`; check-image rule 37 reads
the sign-off from there (story DX.6). An image with no file there is under a
licence in "Fine". PostgreSQL from Red Hat (`hi/postgresql`) is used from Red
Hat as it is.
