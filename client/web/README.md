# `client/web/` vendored assets

## `sodium.js`

A prebuilt, minified libsodium.js. It is vendored rather than fetched
from a CDN deliberately: the web client loads no third-party origins, so
no external party can execute code in a context that holds user key
material. See §8.5 of the security whitepaper.

The cost of vendoring is that a 740 KB minified blob sitting in a
repository proves nothing by itself. These are the facts that make it
checkable.

| | |
|---|---|
| Upstream | `https://github.com/jedisct1/libsodium.js` |
| Tag | `0.7.14` |
| Path in upstream | `dist/browsers/sodium.js` |
| Size | 740,732 bytes |
| SHA-256 | `7b6a0f5246677c2cef560cf3f700f2b7026e6d7d1007724803789a5c91a91c0e` |

Verified identical to upstream on 2026-11-27.

**The version is not chosen by us.** `sodium_libs` pins it. Its
`libsodium_version.dart` declares `js: '0.7.14'` at the version this
project locks (`sodium_libs 3.4.6+4` in `client/pubspec.lock`), and its
`bin/update_web.dart` clones the upstream repository at that tag and
copies `dist/browsers/sodium.js` into this directory. So the correct way
to change this file is:

```sh
cd client && dart run sodium_libs:update_web
```

and then to update the table above, because nothing enforces it.

**That command has a shelf life.** ADR-0016 records that `sodium_libs`
is discontinued, retired as redundant rather than abandoned, because
Dart build hooks now let the `sodium` package ship libsodium itself. The
plan there is to stay on 3.x and migrate to `sodium` v4 once native
assets are stable. When that migration happens, `update_web` goes away
and whatever replaces it becomes the source of the pinned version, so
this section and the constants in `verify-web-vendor.sh` both need
revisiting at that point.

**To check the file in the tree is what this claims:**

```sh
./provability/reproducible-build/verify-web-vendor.sh
```

That script fetches the upstream file and compares hashes. It is the
only part of the web surface that can currently be verified this way;
`flutter_bootstrap.js` and the `main.dart.js` and CanvasKit assets it
loads are build output with no reproducible build behind them yet.

## Why there is no Subresource Integrity attribute

`index.html` loads `sodium.js` with a plain `src` and no `integrity`
hash. This is not an oversight.

SRI protects a page from a *third-party* host serving something other
than what the page author expected. Here the script is same-origin: it
is served by us, from the same origin as the `index.html` that
references it. An adversary able to modify `sodium.js` on our origin can
modify `index.html` in the same action, including the `integrity`
attribute. SRI would therefore defend against nothing in this
deployment while implying a guarantee it does not provide.

What actually narrows the gap is the pinned version and published hash
above, which let a third party compare what we ship against upstream,
and reproducible builds for the remainder of the bundle, which are
specified in §13.1 of the build specification and not yet in place.
