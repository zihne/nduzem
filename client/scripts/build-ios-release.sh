#!/usr/bin/env bash
#
# build-ios-release.sh — build a TestFlight/App-Store-ready Nduzem
# IPA with every pre- and post-flight check inline. iOS counterpart to
# build-release.sh (Android AAB) and build-web-release.sh.
#
# What it does, in order:
#   1. Verify we're on macOS with Flutter, Xcode, and CocoaPods.
#   2. Verify the iOS PLATFORM is installed — not just the SDK stub.
#      A fresh Xcode reports the SDK via `xcodebuild -showsdks` while
#      having no runtime, and every build then fails with the useless
#      "No Xcode build settings have been found."
#   3. Verify DEVELOPMENT_TEAM is set. Without it the archive step
#      fails deep inside xcodebuild with a signing error that doesn't
#      name the cause.
#   4. Verify Info.plist still declares ITSAppUsesNonExemptEncryption
#      and the entitlements still claim Associated Domains — the two
#      settings whose absence fails silently rather than loudly.
#   5. `flutter clean` / `pub get` / `analyze` / `test` — all must pass.
#   6. `flutter build ipa --release` with the API base threaded through
#      as --dart-define.
#   7. Crack the produced IPA open and verify what actually shipped:
#      bundle id, version + build number, export-compliance key, and
#      the associated-domains entitlement on the signed binary.
#   8. Print the IPA path, size, version, and the upload command.
#
# Exit 0 means the IPA under build/ios/ipa/ is ready to upload. Any
# non-zero exit is a hard failure with a message explaining what to fix.
#
# Usage:
#   scripts/build-ios-release.sh [API_BASE] [SHARE_URL_BASE] [APP_URL_BASE]
#
# Or via env var:
#   NDUZEM_API_BASE=https://api.nduzem.com scripts/build-ios-release.sh
#
# Optional env:
#   IOS_EXPORT_METHOD        app-store (default) | ad-hoc | development
#   IOS_EXPORT_OPTIONS_PLIST path to an ExportOptions.plist, overrides
#                            IOS_EXPORT_METHOD when set

set -euo pipefail

# --- terminal colours (auto-disabled when piped) --------------------
if [[ -t 1 ]]; then
    C_RED=$'\033[0;31m'
    C_GREEN=$'\033[0;32m'
    C_YELLOW=$'\033[0;33m'
    C_BLUE=$'\033[0;34m'
    C_BOLD=$'\033[1m'
    C_RESET=$'\033[0m'
else
    C_RED=''
    C_GREEN=''
    C_YELLOW=''
    C_BLUE=''
    C_BOLD=''
    C_RESET=''
fi

say()  { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s⚠%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
fail() {
    printf '%s✗ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2
    exit 1
}

# --- parse flags -----------------------------------------------------
# Delivery to Apple is opt-in. Building is safe and repeatable; sending
# a build to App Store Connect is neither, so it never happens as a side
# effect of asking for an IPA. Written for bash 3.2 (what macOS ships),
# hence no associative arrays and the `${arr[@]+...}` guard for the
# empty-array-under-set-u case.
DO_UPLOAD=0
DO_VALIDATE=0
POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --upload)   DO_UPLOAD=1; shift ;;
        --validate) DO_VALIDATE=1; shift ;;
        -h|--help)
            sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        --*) fail "unknown flag: $1  (try --help)" ;;
        *)   POSITIONAL+=("$1"); shift ;;
    esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

# --upload implies validation: it's a few seconds and it converts most
# rejections from "an email twenty minutes later" into "an error now".
[[ "$DO_UPLOAD" -eq 1 ]] && DO_VALIDATE=1

# --- resolve arguments -----------------------------------------------
API_BASE="${1:-${NDUZEM_API_BASE:-}}"
if [[ -z "$API_BASE" ]]; then
    fail "NDUZEM_API_BASE is required.

Usage:
  scripts/build-ios-release.sh <API_BASE> [SHARE_URL_BASE] [--validate] [--upload]

Examples:
  # build only — the default, does not contact Apple
  scripts/build-ios-release.sh https://api.nduzem.com

  # build, then ask App Store Connect whether it would accept it
  scripts/build-ios-release.sh https://api.nduzem.com --validate

  # build, validate, then actually deliver to TestFlight/App Store
  ASC_KEY_ID=ABCD123456 ASC_ISSUER_ID=69a6de70-… \\
    scripts/build-ios-release.sh https://api.nduzem.com --upload"
fi

case "$API_BASE" in
    https://*) ;;
    http://*)  warn "API base is http:// — release builds should use https:// in production." ;;
    *)         fail "API base must be a full URL (starts with http:// or https://). Got: $API_BASE" ;;
esac

# Share URL base — where link-mode share URLs point. Falls back to
# stripping `api.` from the API host, matching AppConfig's own
# derivation and build-release.sh.
SHARE_URL_BASE="${2:-${NDUZEM_SHARE_URL_BASE:-}}"
if [[ -z "$SHARE_URL_BASE" ]]; then
    # NOT `${API_BASE/\/\/api./\/\/}` — bash keeps the backslashes in the
    # replacement half of a pattern substitution, so that yields
    # `https:\/\/nduzem.com`, which then fails the validation below
    # with a baffling message. build-release.sh carried that bug too.
    SHARE_URL_BASE="$(printf '%s' "$API_BASE" | sed 's|//api\.|//|')"
    if [[ "$SHARE_URL_BASE" == "$API_BASE" ]]; then
        warn "Could not derive a share URL base from API base — no 'api.' prefix.
Falling back to the API base as the share host. Set
NDUZEM_SHARE_URL_BASE explicitly if this is wrong for your setup."
    fi
fi

case "$SHARE_URL_BASE" in
    https://*|http://*) ;;
    *) fail "Share URL base must be a full URL. Got: $SHARE_URL_BASE" ;;
esac

# App URL base — where the Flutter web app is served, and the origin a
# file-drop upload link must point at so it OPENS the app.
#
# This script was missing it entirely while build-release.sh and
# build-web-release.sh had it, so an iOS release would have rebuilt the
# bug those two were changed to fix: the upload link resolved to the
# bare marketing host and did nothing. Three origins, and only two of
# the three builds knew it.
# Third positional, after the API base and the share URL. The env var
# is `NDUZEM_APP_URL_BASE`, matching the other two and matching the
# dart-define name — bare `APP_URL_BASE` is still honoured because the
# first version of this only accepted that, but it is not the spelling
# to use. Taking the three in the same order everywhere means the
# command can be copied between the Android, web and iOS scripts.
#
# Unlike the share URL there is no derivation to fall back on: the share
# host comes from stripping `api.` off the API host, but `app.` is a
# real subdomain choice rather than a convention, so this is an explicit
# default.
APP_URL_BASE="${3:-${NDUZEM_APP_URL_BASE:-${APP_URL_BASE:-https://app.nduzem.com}}}"

# A malformed override must not be baked into a release.
case "$APP_URL_BASE" in
    https://*|http://*) ;;
    *) fail "App URL base must be a full URL. Got: $APP_URL_BASE" ;;
esac

EXPORT_METHOD="${IOS_EXPORT_METHOD:-app-store}"
EXPORT_PLIST="${IOS_EXPORT_OPTIONS_PLIST:-}"

# --- work from the client-repo root ----------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$CLIENT_ROOT"

# --- 1. Host + toolchain ---------------------------------------------
say "Checking host and toolchain…"
[[ "$(uname -s)" == "Darwin" ]] || fail "iOS builds require macOS. This is $(uname -s)."
command -v xcodebuild >/dev/null || fail "xcodebuild not on PATH. Install Xcode from the App Store."
command -v pod >/dev/null || fail "CocoaPods not on PATH.
flutter_secure_storage does not support Swift Package Manager, so
CocoaPods is still required. Install with: sudo gem install cocoapods"
# Resolves the pinned SDK into "${FLUTTER[@]}" and refuses any other
# version. See scripts/lib/flutter-sdk.sh for why a bare `flutter` is
# not good enough for a release build.
# shellcheck source=scripts/lib/flutter-sdk.sh
source "$SCRIPT_DIR/lib/flutter-sdk.sh"
# `|| true` is load-bearing under `set -o pipefail`. xcodebuild keeps
# writing after `head -1` exits, takes SIGPIPE, and pipefail turns that
# into a 141 that `set -e` acts on — the script would exit here, having
# printed the version and nothing else, with no error message at all.
xcodebuild -version 2>/dev/null | head -1 || true
ok "toolchain ready"

# --- 2. iOS platform actually installed ------------------------------
# `xcodebuild -showsdks` lists the SDK even when the platform runtime
# was never downloaded. The only reliable probe is asking for a device
# destination and seeing whether one resolves.
say "Checking the iOS platform is installed (not just the SDK stub)…"
if ! xcodebuild -showsdks 2>/dev/null | grep -qi 'iOS'; then
    fail "No iOS SDK found. Open Xcode once to finish installation, then:
  xcodebuild -downloadPlatform iOS"
fi
# This probe takes ~30s: xcodebuild resolves the Swift Package graph
# before it will answer. Worth it — the failure it catches otherwise
# costs far longer to diagnose.
#
# Deliberately inspects the error text rather than just the exit code.
# On a fresh clone ios/Pods/ doesn't exist yet, so the workspace probe
# fails for a reason that has nothing to do with the platform, and
# treating any non-zero exit as "platform missing" would send you off
# to re-download several GB for no reason.
DEST_OUT=$(xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner \
             -destination 'generic/platform=iOS' -showBuildSettings 2>&1 || true)
if grep -qi 'is not installed' <<<"$DEST_OUT"; then
    fail "The iOS SDK is present but the PLATFORM is not installed, so no
build destination resolves. Flutter reports this as the misleading
'No Xcode build settings have been found.'

Fix (multi-GB, one time):
  xcodebuild -downloadPlatform iOS"
elif grep -q 'PRODUCT_BUNDLE_IDENTIFIER' <<<"$DEST_OUT"; then
    ok "iOS platform installed"
else
    warn "Couldn't confirm the iOS platform from xcodebuild — continuing.
Most likely ios/Pods/ isn't installed yet (fresh clone); the build
below runs 'pod install' and will surface any real problem. First
lines of xcodebuild output:
$(head -3 <<<"$DEST_OUT")"
fi

# --- 3. Signing team -------------------------------------------------
say "Checking release signing config…"
PBXPROJ="$CLIENT_ROOT/ios/Runner.xcodeproj/project.pbxproj"
[[ -f "$PBXPROJ" ]] || fail "missing $PBXPROJ"
if ! grep -q 'DEVELOPMENT_TEAM = [A-Z0-9]' "$PBXPROJ"; then
    fail "DEVELOPMENT_TEAM is not set in project.pbxproj.

Open ios/Runner.xcworkspace in Xcode, select the Runner target →
Signing & Capabilities → tick 'Automatically manage signing' → choose
your Team. Xcode writes the value into project.pbxproj.

Note: open the .xcworkspace, NOT the .xcodeproj — the Pods project is
only wired into the workspace."
fi
ok "DEVELOPMENT_TEAM set"

# A development certificate is enough to ARCHIVE. It is not enough to
# EXPORT an App Store IPA, and the two steps are far apart: the archive
# takes about a minute, then exportArchive fails with "No Accounts" and
# "No signing certificate \"iOS Distribution\" found" repeated once per
# retry. That message names neither the missing certificate type nor
# the fact that Xcode has no Apple ID signed in, so check both here
# while failing costs a second instead of a minute.
#
# Only the store and ad-hoc methods need a distribution identity;
# `development` deliberately runs on the certificate we already have.
if [[ "$EXPORT_METHOD" != "development" && -z "$EXPORT_PLIST" ]]; then
    IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null || true)
    # Apple renamed the identity: "iPhone Distribution" on older
    # certificates, "Apple Distribution" since 2018. Accept either.
    if ! grep -qE '"(Apple|iPhone) Distribution' <<<"$IDENTITIES"; then
        fail "No distribution certificate in the keychain, so an
app-store export will fail AFTER the archive succeeds.

What is present:
$(grep -oE '"[^"]+"' <<<"$IDENTITIES" | sed 's/^/  /' || echo '  (none)')

A development certificate signs a build for your own device. The App
Store export needs an Apple Distribution certificate, and Xcode will
create one for you once it has an account to create it under:

  Xcode → Settings → Accounts → + → Apple ID → sign in
  then select the team → Manage Certificates… → + → Apple Distribution

The 'No Accounts' half of the export error is that sign-in step. Doing
it in Xcode is better than downloading a certificate from the developer
portal, because Xcode keeps the private key in the login keychain where
exportArchive looks for it.

To build something installable right now without any of this:
  IOS_EXPORT_METHOD=development $0"
    fi
    ok "distribution certificate present"
fi

# --- 4. Settings that fail silently ----------------------------------
# Both of these produce a working build whose behaviour is quietly
# wrong, so they're worth asserting on every release rather than
# discovering from a rejected submission or a dead universal link.
say "Checking Info.plist + entitlements…"
INFO_PLIST="$CLIENT_ROOT/ios/Runner/Info.plist"
ENTITLEMENTS="$CLIENT_ROOT/ios/Runner/Runner.entitlements"

if ! /usr/libexec/PlistBuddy -c "Print :ITSAppUsesNonExemptEncryption" \
       "$INFO_PLIST" >/dev/null 2>&1; then
    fail "Info.plist has no ITSAppUsesNonExemptEncryption key.

Without it App Store Connect asks the export-compliance question on
EVERY submission and blocks processing until answered by hand. This
app's primary function is encryption, so the honest value is true —
see docs/adr/0015-ios-platform-parity.md."
fi
if ! /usr/libexec/PlistBuddy -c "Print :UIFileSharingEnabled" \
       "$INFO_PLIST" >/dev/null 2>&1; then
    warn "UIFileSharingEnabled is missing — received files will land in a
Documents directory the user cannot reach from the Files app."
fi
if [[ -f "$ENTITLEMENTS" ]]; then
    if ! grep -q 'com.apple.developer.associated-domains' "$ENTITLEMENTS"; then
        warn "Entitlements no longer claim associated-domains — universal links
(/r/, /password-reset, /verify-email) will open Safari instead of the app."
    fi
else
    warn "ios/Runner/Runner.entitlements is missing entirely."
fi
ok "Info.plist + entitlements look right"

# --- 4a. Launch image is real, not Flutter's placeholder -------------
# `flutter create` ships LaunchImage*.png as 1x1 transparent pixels, so
# the app launches to a blank white screen. Flutter's own build output
# mentions it, but only as a [!] line in a wall of text that scrolls
# past — easy to ship without noticing.
say "Checking the launch image isn't the stock placeholder…"
LAUNCH_DIR="$CLIENT_ROOT/ios/Runner/Assets.xcassets/LaunchImage.imageset"
LAUNCH_1X="$LAUNCH_DIR/LaunchImage.png"
if [[ ! -f "$LAUNCH_1X" ]]; then
    warn "No LaunchImage.png in the asset catalog."
else
    LW=$(sips -g pixelWidth "$LAUNCH_1X" 2>/dev/null | awk '/pixelWidth/{print $2}')
    LH=$(sips -g pixelHeight "$LAUNCH_1X" 2>/dev/null | awk '/pixelHeight/{print $2}')
    if [[ -z "${LW:-}" || -z "${LH:-}" ]]; then
        warn "Couldn't read LaunchImage.png dimensions — skipping the check."
    elif [[ "$LW" -le 2 && "$LH" -le 2 ]]; then
        fail "LaunchImage.png is ${LW}x${LH} — Flutter's placeholder.

The app will launch to a blank screen. Regenerate from the brand mark:

  SRC=assets/branding/app_icon_foreground.png
  DST=ios/Runner/Assets.xcassets/LaunchImage.imageset
  sips -Z 200 \"\$SRC\" --out \"\$DST/LaunchImage.png\"
  sips -Z 400 \"\$SRC\" --out \"\$DST/LaunchImage@2x.png\"
  sips -Z 600 \"\$SRC\" --out \"\$DST/LaunchImage@3x.png\""
    else
        ok "launch image is ${LW}x${LH}"
    fi
fi

# --- 4b. App Store Connect credentials (only when delivering) --------
# Checked HERE, before clean/analyze/test/build, so a missing key costs
# you a second rather than being discovered after a ten-minute build.
if [[ "$DO_VALIDATE" -eq 1 || "$DO_UPLOAD" -eq 1 ]]; then
    say "Checking App Store Connect credentials…"
    command -v xcrun >/dev/null || fail "xcrun not on PATH."

    [[ -n "${ASC_KEY_ID:-}" ]] || fail "ASC_KEY_ID is not set.

That's the 10-character Key ID from App Store Connect →
Users and Access → Integrations → App Store Connect API."

    [[ -n "${ASC_ISSUER_ID:-}" ]] || fail "ASC_ISSUER_ID is not set.

The Issuer ID is the UUID shown above the key list on the same page."

    # altool takes the KEY ID, not a path: it searches a fixed set of
    # directories for a file named exactly AuthKey_<KEY_ID>.p8. Renaming
    # the download breaks the lookup, and altool's own error for that is
    # opaque — so locate it here and say something useful.
    KEY_FILE="AuthKey_${ASC_KEY_ID}.p8"
    KEY_FOUND=""
    for d in "./private_keys" "$HOME/private_keys" "$HOME/.private_keys" \
             "$HOME/.appstoreconnect/private_keys" "${API_PRIVATE_KEYS_DIR:-}"; do
        [[ -n "$d" && -f "$d/$KEY_FILE" ]] && { KEY_FOUND="$d/$KEY_FILE"; break; }
    done
    if [[ -z "$KEY_FOUND" ]]; then
        fail "Couldn't find $KEY_FILE.

altool locates the key by NAME, not by path. Put it in one of:
  ./private_keys/            (inside the repo — avoid; it's gitignored
                              as a backstop, but keys don't belong here)
  ~/private_keys/
  ~/.private_keys/
  ~/.appstoreconnect/private_keys/     ← recommended
…or point API_PRIVATE_KEYS_DIR at the directory holding it.

The filename must be exactly $KEY_FILE — Apple's download is already
named that; renaming it breaks the lookup."
    fi
    case "$KEY_FOUND" in
        ./private_keys/*)
            warn "Using $KEY_FOUND — a private key inside the repo.
It's gitignored, but move it to ~/.appstoreconnect/private_keys/." ;;
    esac
    ok "credentials present (key $ASC_KEY_ID)"
fi

# --- 5. Version + build number ---------------------------------------
# App Store Connect rejects a build whose (version, build) pair has
# already been uploaded, and the rejection arrives minutes later by
# email rather than at upload time. Surface it up front.
APP_VERSION=$(grep '^version:' pubspec.yaml | head -1 | sed 's/^version:[[:space:]]*//')
say "pubspec version: ${C_BOLD}${APP_VERSION}${C_RESET}"
warn "If ${APP_VERSION##*+} was already uploaded for version ${APP_VERSION%%+*},
App Store Connect will reject this build. Bump the +N in pubspec.yaml first."

# --- 6. Clean --------------------------------------------------------
say "flutter clean…"
"${FLUTTER[@]}" clean >/dev/null
ok "clean done"

# --- 7. Deps ---------------------------------------------------------
say "flutter pub get…"
"${FLUTTER[@]}" pub get >/dev/null
ok "deps resolved"

# --- 8. Analyze ------------------------------------------------------
say "flutter analyze…"
if ! "${FLUTTER[@]}" analyze; then
    fail "analyze failed. Fix the reported issues before releasing."
fi
ok "analyze clean"

# --- 9. Tests --------------------------------------------------------
say "flutter test (full suite)…"
if ! "${FLUTTER[@]}" test; then
    fail "tests failed. Fix before releasing."
fi
ok "tests pass"

# --- 10. Build IPA ---------------------------------------------------
say "Building release IPA with:"
say "  API base:   $API_BASE"
say "  Share URL:  $SHARE_URL_BASE"
say "  App URL:    $APP_URL_BASE"
say "  Export:     ${EXPORT_PLIST:-$EXPORT_METHOD}"

BUILD_ARGS=(
    --release
    --dart-define=NDUZEM_API_BASE="$API_BASE"
    --dart-define=NDUZEM_SHARE_URL_BASE="$SHARE_URL_BASE"
    --dart-define=NDUZEM_APP_URL_BASE="$APP_URL_BASE"
)
if [[ -n "$EXPORT_PLIST" ]]; then
    [[ -f "$EXPORT_PLIST" ]] || fail "IOS_EXPORT_OPTIONS_PLIST does not exist: $EXPORT_PLIST"
    BUILD_ARGS+=(--export-options-plist "$EXPORT_PLIST")
else
    BUILD_ARGS+=(--export-method "$EXPORT_METHOD")
fi

"${FLUTTER[@]}" build ipa "${BUILD_ARGS[@]}"

IPA=$(find "$CLIENT_ROOT/build/ios/ipa" -maxdepth 1 -name '*.ipa' -print -quit 2>/dev/null || true)
[[ -n "$IPA" && -f "$IPA" ]] || fail "build produced no IPA under build/ios/ipa/"
ok "IPA produced"

# --- 11. Verify what actually shipped --------------------------------
# Everything above checks the SOURCE. This checks the artefact, which
# is what Apple will see. A stale build/ dir or a signing config that
# silently didn't apply shows up here and nowhere else.
say "Inspecting the built IPA…"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name '*.app' -print -quit)
[[ -n "$APP" ]] || fail "no .app inside the IPA payload"

plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Info.plist" 2>/dev/null || echo ""; }

SHIPPED_ID=$(plist_get CFBundleIdentifier)
SHIPPED_VER=$(plist_get CFBundleShortVersionString)
SHIPPED_BUILD=$(plist_get CFBundleVersion)
SHIPPED_ENC=$(plist_get ITSAppUsesNonExemptEncryption)
# Optional, and deliberately not fatal when absent. Apple's
# export-compliance approval lives on the app record, so a build
# without this key is submittable; the key only stops App Store
# Connect asking the question again after a metadata change. A WRONG
# value here is a rejection, so nothing in this script invents one.
SHIPPED_CODE=$(plist_get ITSEncryptionExportComplianceCode)
SHIPPED_MIN=$(plist_get MinimumOSVersion)

[[ -n "$SHIPPED_ID" ]] || fail "built app has no CFBundleIdentifier"

# Purpose strings for protected APIs the binary merely LINKS.
#
# Build 42 was rejected by ITMS-90683 for a camera string, on an app
# with no camera feature: file_picker depends on DKImagePickerController,
# which bundles DKCamera, so the linker pulls in AVCapture* whether or
# not any code path reaches it. Apple's scan is static, so a linker edge
# is indistinguishable from a feature.
#
# Checking the SOURCE Info.plist would miss the point — what matters is
# which APIs are in the shipped Mach-O. So read the symbols.
#
# This warns rather than fails, on purpose. Apple enforces a SUBSET of
# these and we deliberately do not declare permissions the app cannot
# use (see the comment block in ios/Runner/Info.plist). Failing here
# would pressure the next person into declaring all of them to get a
# green run, which is the wrong trade for this product.
if command -v nm >/dev/null; then
    APP_BIN="$APP/$(plist_get CFBundleExecutable)"
    if [[ -f "$APP_BIN" ]]; then
        SYMS=$(nm -u "$APP_BIN" 2>/dev/null || true)
        MISSING=()
        # key<TAB>symbol-regex
        while IFS=$'\t' read -r PKEY PPAT; do
            [[ -n "$PKEY" ]] || continue
            grep -qE "$PPAT" <<<"$SYMS" || continue
            /usr/libexec/PlistBuddy -c "Print :$PKEY" "$APP/Info.plist" \
                >/dev/null 2>&1 && continue
            MISSING+=("$PKEY")
        done <<'PURPOSE_KEYS'
NSCameraUsageDescription	_OBJC_CLASS_\$_AVCaptureDevice|_OBJC_CLASS_\$_UIImagePickerController
NSMicrophoneUsageDescription	_OBJC_CLASS_\$_AVAudioRecorder|_OBJC_CLASS_\$_AVCaptureAudioDataOutput
NSPhotoLibraryUsageDescription	_OBJC_CLASS_\$_PHPhotoLibrary|_OBJC_CLASS_\$_PHAsset
NSPhotoLibraryAddUsageDescription	_OBJC_CLASS_\$_PHAssetCreationRequest|_UIImageWriteToSavedPhotosAlbum
NSLocationWhenInUseUsageDescription	_OBJC_CLASS_\$_CLLocationManager
NSContactsUsageDescription	_OBJC_CLASS_\$_CNContactStore
NSCalendarsUsageDescription	_OBJC_CLASS_\$_EKEventStore
NSBluetoothAlwaysUsageDescription	_OBJC_CLASS_\$_CBCentralManager
NSFaceIDUsageDescription	_OBJC_CLASS_\$_LAContext
NSMotionUsageDescription	_OBJC_CLASS_\$_CMMotionManager
NSSpeechRecognitionUsageDescription	_OBJC_CLASS_\$_SFSpeechRecognizer
NSUserTrackingUsageDescription	_OBJC_CLASS_\$_ATTrackingManager
PURPOSE_KEYS
        if (( ${#MISSING[@]} )); then
            warn "The shipped binary references protected APIs with no
purpose string declared:

$(printf '  %s\n' "${MISSING[@]}")

Apple enforces only some of these, and ITMS-90683 names one at a time,
so a submission may pass today and fail on the same key later. If one
of the above IS rejected, add it and update the comment block in
ios/Runner/Info.plist rather than re-deriving where it came from.

These are almost certainly linker edges from DKImagePickerController
via file_picker, not features. Migrating to file_selector removes them."
        else
            ok "every protected API referenced has a purpose string"
        fi
    fi
fi
[[ "$SHIPPED_ENC" == "true" || "$SHIPPED_ENC" == "false" ]] \
    || fail "ITSAppUsesNonExemptEncryption did not make it into the built app."

if command -v codesign >/dev/null; then
    # PARSE the entitlements, don't grep them. `codesign -d --entitlements :-`
    # emits the whole plist on a SINGLE line, so `grep -A1 get-task-allow`
    # returns that same line and any `<true/>` anywhere in it matches —
    # `beta-reports-active` sits right there and is true on every
    # TestFlight-eligible build. The earlier grep version therefore
    # failed every correct distribution build it was meant to bless.
    ENTS_PLIST="$WORK/entitlements.plist"
    codesign -d --entitlements :- "$APP" 2>/dev/null > "$ENTS_PLIST" || true

    ent_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$ENTS_PLIST" 2>/dev/null; }

    if [[ ! -s "$ENTS_PLIST" ]] || ! /usr/libexec/PlistBuddy -c "Print" "$ENTS_PLIST" >/dev/null 2>&1; then
        warn "Couldn't read entitlements from the signed binary — skipping
the associated-domains and get-task-allow checks."
    else
        if ent_get 'com.apple.developer.associated-domains' >/dev/null; then
            ok "signed binary carries the associated-domains entitlement"
        else
            warn "The signed binary does NOT carry associated-domains.

Universal links will silently fall back to Safari. Usual cause: the
App ID in the developer portal doesn't have the Associated Domains
capability enabled, so the profile Xcode generated omits it."
        fi

        GTA=$(ent_get 'get-task-allow' || true)
        if [[ "$GTA" == "true" ]]; then
            fail "get-task-allow is TRUE — this is a debug-signed build.
App Store Connect will reject it. Something exported with a
development profile instead of distribution."
        fi
        ok "get-task-allow=${GTA:-absent} (distribution-signed)"
    fi
fi

IPA_SIZE=$(du -h "$IPA" | cut -f1 | tr -d ' ')

printf '\n%s─────────────────────────────────────────────%s\n' "$C_BOLD" "$C_RESET"
ok "iOS release build complete"
printf '  IPA:        %s\n' "$IPA"
printf '  Size:       %s\n' "$IPA_SIZE"
printf '  Bundle id:  %s\n' "$SHIPPED_ID"
printf '  Version:    %s (build %s)\n' "$SHIPPED_VER" "$SHIPPED_BUILD"
printf '  Min iOS:    %s\n' "$SHIPPED_MIN"
printf '  Encryption: ITSAppUsesNonExemptEncryption=%s\n' "$SHIPPED_ENC"
if [[ -n "$SHIPPED_CODE" ]]; then
    printf '  Export code: %s\n' "$SHIPPED_CODE"
else
    printf '  Export code: (none in Info.plist — optional; see note 3)\n'
fi
printf '%s─────────────────────────────────────────────%s\n\n' "$C_BOLD" "$C_RESET"

# --- 12. Validate / upload (opt-in) ----------------------------------
if [[ "$DO_VALIDATE" -eq 1 ]]; then
    say "Validating with App Store Connect (no delivery)…"
    if xcrun altool --validate-app -f "$IPA" -t ios \
         --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID"; then
        ok "App Store Connect would accept this build"
    else
        fail "Validation failed — see the error above. Nothing was delivered.

Common first-time causes:
  • No app record in App Store Connect for $SHIPPED_ID
  • Build $SHIPPED_BUILD already used for version $SHIPPED_VER
  • Missing export-compliance answer on the app record"
    fi
fi

if [[ "$DO_UPLOAD" -eq 1 ]]; then
    say "Uploading to App Store Connect…"
    if xcrun altool --upload-app -f "$IPA" -t ios \
         --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID"; then
        ok "uploaded — processing takes a few minutes before it appears in TestFlight"
    else
        fail "Upload failed — see the error above."
    fi
else
    printf '\n'
    say "Not uploaded (pass --upload to deliver, --validate to dry-run)."
fi

cat <<EOF

Notes:

  1. The app record must already exist in App Store Connect
     (My Apps → + → New App, bundle id $SHIPPED_ID). Uploading
     without it succeeds and then the build never appears.

  2. Manual upload, if you'd rather not use --upload:
       xcrun altool --upload-app -f "$IPA" -t ios \\
         --api-key <KEY_ID> --api-issuer <ISSUER_ID>

     --api-key takes the 10-character Key ID, NOT a file path. The
     key itself is found by name — AuthKey_<KEY_ID>.p8 — in
     ~/.appstoreconnect/private_keys/ (or one of altool's other
     search dirs). Or drag the IPA into Transporter.app.

  3. Export compliance: this build declares it uses non-exempt
     encryption. Apple's export-compliance review was APPROVED on
     2026-12-05, so this no longer blocks submission. If that approval
     came with a code, put it in Info.plist as
     ITSEncryptionExportComplianceCode and it will appear above.

     The US side is SEPARATE and unresolved: EAR amendments of March
     2021 removed most mass-market 5D992 products from annual
     self-classification reporting, while BIS's own guidance pages
     still read the old way. Settle it against the current 15 CFR
     740.17 before filing or not filing — see
     docs/dev/ios-platform-setup.md.

  4. In-app purchase: the CODE is in place on both sides — the client
     admits Platform.isIOS and routes platform:'apple', and the server
     verifies a StoreKit 2 signed JWS offline. What is missing is the
     App Store Connect product catalog, without which the paywall
     queries StoreKit and renders empty. No purchase has ever completed
     on iOS, so treat the first TestFlight one as a test.
     See docs/dev/ios-platform-setup.md.
EOF
