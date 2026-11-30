# Reproducible builds (spec 13.1)

Pin toolchain (Flutter/Dart SDK, deps, flags); hermetic CI. Publish a per-release
build manifest: source commit, lockfile hashes, binary hash. verify.sh lets any
third party confirm the store binary matches public source.

**Not implemented yet.** `verify.sh` exits non-zero rather than reporting a
success it has not earned; see `../README.md` for what each piece needs.

## Release tag convention

`verify.sh <release-tag>` takes a tag as its only argument, so the tag is
the identifier the whole scheme hangs on. It has to name one build
unambiguously and for ever.

```
v<versionName>+<versionCode>        e.g. v0.1.0+38
```

Both halves come straight from `client/pubspec.yaml`'s `version:` line,
so the tag, the app's own version string and the Play `versionCode` all
agree by construction rather than by discipline.

**Why both halves.** `versionName` is what a user sees and can repeat
across builds; `versionCode` is what Play treats as the release identity
and must increase every upload. A tag naming only one of them cannot
distinguish two builds a user might have installed.

**Why `+` and not `-`.** It is semver build metadata, which is what a
build number is. A hyphen would make it a *pre-release* identifier, and
`0.1.0-38` sorts before `0.1.0` — the opposite of what is meant. The cost
is that `+` needs encoding as `%2B` in a URL, including GitHub release
links.

### Rules

- **One tag per Play release**, created at the commit the AAB was built
  from. `client/scripts/build-release.sh` prints the exact command.
- **Tags never move and are never deleted.** A repository ruleset
  enforces this with an empty bypass list, so changing one means
  deliberately editing the rule first. Verification against a movable tag
  proves nothing.
- **Tag after a successful upload, not before.** A tag that names a build
  Play rejected describes something no user can install.
- **The manifest is a release asset**, not only a committed file, and
  release immutability is enabled — so neither the tag nor the artefact
  it describes can be swapped after publication.

## What each tag actually attests

The guarantees are not uniform across the history, and the boundary is
worth stating plainly rather than leaving a reader to infer it from
signature badges.

### `v0.1.0+38` — the first production release, weaker than the rest

This tag records the build promoted to Google Play production in
September 2026. Three caveats apply to it and to no later tag:

- **The tag is unsigned**, and so is the commit it points at
  (`3aba888`). Both predate commit signing being configured on this
  repository.
- **The link between commit and binary is inferred, not embedded.** The
  AAB carries no commit identifier: `NDUZEM_GIT_COMMIT` was added to
  `build-release.sh` afterwards. The commit was established by comparing
  the AAB's build time against the commit log — the merge landed at
  10:20:44, the AAB was written at 10:24:56, and no commit exists between
  them. That is good evidence. It is not proof, and it is not something a
  third party can check independently.
- **The working tree was not verified clean at build time.** The
  clean-tree check was also added afterwards, so uncommitted changes
  cannot be ruled out by anything other than recollection.

It was left in place rather than deleted and recreated once signing
worked. Signing it would have placed a cryptographic attestation on the
strongest-looking part of a chain whose weakest link is the inference
above — and deleting a published tag to improve appearances is precisely
what the immutability rule exists to prevent. A documented boundary is
more honest than a tidied one.

### `v0.1.0+39` onward

From the next release, all three gaps are closed by
`client/scripts/build-release.sh`:

- The tag and its commit are both **signed**, and GitHub reports them
  verified.
- The commit SHA is compiled into the binary as `NDUZEM_GIT_COMMIT`, so
  the link is carried by the artefact rather than inferred from a
  timestamp.
- The build **refuses to run on a dirty working tree**, so the commit
  describes everything that went into it — untracked files included.

None of this yet amounts to a reproducible build. It establishes *which
source* a release claims to come from; proving that the source produces
that binary is what the rest of this directory is for, and it is not
implemented.

## The one thing here that is implemented: `verify-web-vendor.sh`

Everything above concerns the native binaries, where verification needs
a reproducible build that does not exist yet. One part of the web
surface can be verified today, because it has a public upstream artefact
to compare against.

`client/web/sodium.js` is a 740 KB prebuilt, minified libsodium.js. It is
vendored on purpose: the web client loads no third-party origins, so no
external party can execute code in a context holding user key material
(whitepaper §8.5). But a large minified blob in a repository is exactly
the thing a reader of a public client cannot check, and until now
nothing recorded where it came from.

`verify-web-vendor.sh` fetches the upstream file and compares it. Three
checks, in order:

1. The file in the tree matches the size and SHA-256 recorded in
   `client/web/README.md`.
2. `client/pubspec.lock` still pins the `sodium_libs` version this
   script assumes. `sodium_libs` chooses the libsodium.js version, so an
   unnoticed upgrade would leave the script passing against a stale
   upstream tag. That is the failure this check exists to prevent.
3. The recorded hash is the hash of
   `jedisct1/libsodium.js` at tag `0.7.14`, path `dist/browsers/sodium.js`.

It exits 0 only on a real match, 1 on mismatch, and 2 when it cannot
perform the check at all (no network, no hashing tool), on the same
principle as `verify.sh`: never report a verification it has not
performed.

As of 2026-11-27 it passes, and the vendored file is upstream libsodium.js
0.7.14 unmodified.

**What this does not cover.** `flutter_bootstrap.js`, `main.dart.js` and
the CanvasKit assets are build output, not vendored third-party
releases, so there is nothing public to diff them against. They need the
reproducible build the rest of this directory describes. One of the two
scripts `index.html` loads is now verifiable; the bundle as a whole is
not, and §8.5's residual assumption is unchanged.
