#!/bin/sh
# Verify that the vendored libsodium.js in client/web/ is byte-identical to
# the upstream release it claims to come from.
#
# Unlike verify.sh in this directory, this check is implemented and does
# something real: it has a public upstream artefact to compare against.
# It covers one file. The rest of the web bundle (flutter_bootstrap.js,
# main.dart.js, CanvasKit) is build output and is not verifiable until
# the reproducible build in spec 13.1 exists.
#
# Exit codes
#   0  vendored file matches upstream
#   1  mismatch, or the pin in pubspec.lock disagrees with this script
#   2  could not perform the check (no network, no hashing tool)
#
# Usage: ./provability/reproducible-build/verify-web-vendor.sh

set -eu

# Expected provenance. Keep in step with client/web/README.md.
UPSTREAM_REPO="https://github.com/jedisct1/libsodium.js"
UPSTREAM_TAG="0.7.14"
UPSTREAM_PATH="dist/browsers/sodium.js"
EXPECTED_SHA256="7b6a0f5246677c2cef560cf3f700f2b7026e6d7d1007724803789a5c91a91c0e"
EXPECTED_BYTES="740732"

# sodium_libs chooses the libsodium.js version; we only record it.
EXPECTED_SODIUM_LIBS="3.4.6+4"

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
VENDORED="$REPO_ROOT/client/web/sodium.js"
LOCKFILE="$REPO_ROOT/client/pubspec.lock"

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
skip() { printf 'SKIP: %s\n' "$1" >&2; exit 2; }

# --- hashing tool -----------------------------------------------------------
if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else
  skip "no sha256sum or shasum on PATH"
fi

[ -f "$VENDORED" ] || fail "no vendored file at $VENDORED"

# --- 1. the file in the tree is what README.md claims -----------------------
actual_bytes=$(wc -c < "$VENDORED" | tr -d ' ')
actual_sha=$(sha256 "$VENDORED")

[ "$actual_bytes" = "$EXPECTED_BYTES" ] || \
  fail "size is $actual_bytes bytes, expected $EXPECTED_BYTES"
[ "$actual_sha" = "$EXPECTED_SHA256" ] || \
  fail "sha256 is $actual_sha, expected $EXPECTED_SHA256"

printf 'ok   vendored file matches the recorded hash\n'

# --- 2. the pin this script assumes is the pin the project resolves ---------
# A silent sodium_libs upgrade would change which libsodium.js is correct
# while leaving this script passing against a stale upstream tag.
if [ -f "$LOCKFILE" ]; then
  locked=$(awk '/^  sodium_libs:/{f=1} f&&/^      version:/{gsub(/[" ]/,"",$2);print $2;exit}' "$LOCKFILE")
  if [ -n "${locked:-}" ] && [ "$locked" != "$EXPECTED_SODIUM_LIBS" ]; then
    fail "pubspec.lock has sodium_libs $locked, this script assumes $EXPECTED_SODIUM_LIBS.
     Re-run 'dart run sodium_libs:update_web', then update client/web/README.md
     and the constants in this script."
  fi
  printf 'ok   sodium_libs pin is %s, as assumed\n' "$EXPECTED_SODIUM_LIBS"
else
  printf 'warn no pubspec.lock at %s, skipping pin check\n' "$LOCKFILE"
fi

# --- 3. the recorded hash is upstream's hash --------------------------------
command -v curl >/dev/null 2>&1 || skip "curl not on PATH, cannot reach upstream"

RAW_URL="https://raw.githubusercontent.com/jedisct1/libsodium.js/${UPSTREAM_TAG}/${UPSTREAM_PATH}"
TMP=$(mktemp)
# shellcheck disable=SC2064
trap "rm -f '$TMP'" EXIT INT TERM

if ! curl -sfL --max-time 60 -o "$TMP" "$RAW_URL"; then
  skip "could not fetch $RAW_URL"
fi

upstream_sha=$(sha256 "$TMP")
if [ "$upstream_sha" != "$actual_sha" ]; then
  fail "upstream $UPSTREAM_REPO tag $UPSTREAM_TAG $UPSTREAM_PATH
     hashes to $upstream_sha
     but the vendored file hashes to $actual_sha"
fi

printf 'ok   identical to %s tag %s %s\n' "$UPSTREAM_REPO" "$UPSTREAM_TAG" "$UPSTREAM_PATH"
printf '\nPASS  client/web/sodium.js is upstream libsodium.js %s, unmodified.\n' "$UPSTREAM_TAG"
