# iOS — build, run, and what's still open

Companion to [ADR-0015](../adr/0015-ios-platform-parity.md), which
records *why* the platform configuration looks the way it does. This doc
is the operational side: how to build it, what an operator still has to
do before the first TestFlight or App Store submission, and which iOS
gaps are known and deliberate.

## Toolchain

Verified working on this configuration:

| | |
|---|---|
| Flutter | 3.47.0-0.2.pre (beta) |
| Xcode | 26.6 (17F113) |
| iOS SDK | 26.5 |
| CocoaPods | 1.17.0 |
| Deployment target | iOS 15.0 |

**The iOS platform must be installed separately.** A fresh Xcode ships
the SDK stub only, so `xcodebuild -showsdks` lists iOS 26.5 while
`xcrun simctl list runtimes` is empty and every build fails with a
misleading `No Xcode build settings have been found`. The underlying
error only surfaces from a direct `xcodebuild` invocation:

```
iOS 26.5 is not installed. Please download and install the platform
from Xcode > Settings > Components.
```

Fix, once, multi-GB:

```bash
xcodebuild -downloadPlatform iOS
```

## Build + run

```bash
cd client

# Simulator
flutter build ios --simulator --debug
xcrun simctl boot "iPhone 17"
xcrun simctl install booted build/ios/iphonesimulator/Runner.app
xcrun simctl launch booted com.nduzem.app

# …or just
flutter run -d "iPhone 17"

# Device, unsigned — compile check only
flutter build ios --no-codesign
```

Point at a backend the same way as the web app:

```bash
flutter run -d "iPhone 17" \
  --dart-define=NDUZEM_API_BASE=http://localhost:8000 \
  --dart-define=NDUZEM_SHARE_URL_BASE=http://localhost:8000
```

**The `--dart-define`s are effectively mandatory on iOS.** The default in
`lib/core/config.dart` is `http://10.0.2.2:8000`, which is the *Android
emulator's* alias for the host machine and means nothing on iOS. The
simulator reaches a host-machine backend at `localhost` directly.

### App Transport Security does not apply — don't add exceptions

There is deliberately no `NSAppTransportSecurity` block in Info.plist,
and adding one would be dead config. ATS governs Apple's networking
stack (`NSURLSession`, `WKWebView`); `package:http` sits on `dart:io`'s
`HttpClient`, which is sockets + BoringSSL inside the Dart VM and never
touches NSURLSession. Cleartext HTTP from Dart is therefore unaffected
by ATS.

Measured on the iOS 26.5 simulator with no exceptions configured — all
three returned 200:

| Target | Result |
|---|---|
| `http://localhost:8765/` | 200 |
| `http://127.0.0.1:8765/` | 200 |
| `http://192.168.1.105:8765/` (LAN IP, non-loopback) | 200 |

So iOS needs no counterpart to Android's debug-only
`network_security_config.xml`. That file is required on Android because
the platform enforces cleartext policy at the OS level for *all* sockets,
including Dart's — a genuine platform difference, not an oversight on
the iOS side.

The caveat: if a future plugin routes API traffic through NSURLSession,
or a WebView is added, ATS *will* apply to that traffic and this note
stops holding.

## Build system: SPM and CocoaPods coexist

Flutter 3.47 wires Swift Package Manager into `project.pbxproj` on the
first build; most plugins resolve through it. `flutter_secure_storage`
does not support SPM, so CocoaPods stays in the loop for that one
plugin, and every build prints:

```
The following plugins do not support Swift Package Manager for ios:
  - flutter_secure_storage
```

This is a warning, not a failure. It becomes an error in some future
Flutter release; the fix is upstream (or swapping the plugin), not
local. Both `Podfile.lock` and the two `Package.resolved` files are
committed so the dependency graph is pinned for reproducible builds.

## Operator TODO before first submission

These are the items nothing in the repo can satisfy on its own.

### 1. Export compliance — Apple side APPROVED 2026-12-05

`ITSAppUsesNonExemptEncryption` is `true` — Nduzem's primary
function is encryption, so it does not qualify for the Category 5 Part 2
exemptions, and answering otherwise would be a false declaration.

**App Store Connect's export-compliance review is approved** as of
2026-12-05, so this no longer blocks submission. App Store Connect asks
once per app, not per build.

If the approval came with an **export-compliance code**, add it to
`ios/Runner/Info.plist` as `ITSEncryptionExportComplianceCode`
alongside the existing key. It is optional, since the approval lives on
the app record either way; declaring it in the binary is what stops the
questionnaire reappearing after a metadata change. Do not invent or
guess a value: a wrong code is a rejection, and an absent one is
merely a question.

```xml
<key>ITSEncryptionExportComplianceCode</key>
<string>YOUR-CODE-FROM-APP-STORE-CONNECT</string>
```

**The US obligation is separate, and its status is unresolved.**
Apple's approval is Apple's. It is not a BIS filing and does not
discharge one. This document previously stated flatly that a year-end
self-classification report covering ECCN 5D992.c must be filed before
first submission. That may no longer be correct: EAR amendments
effective **March 2021** removed most mass-market encryption products
under 5A992 and 5D992 from the annual self-classification reporting
requirement, while moving some items (cryptographic libraries and
development kits, which Nduzem is not) to a different paragraph of
the licence exception. BIS's own mass-market guidance pages still read
as the pre-2021 framing, so the two sources disagree.

Resolve it against the **current text of 15 CFR 740.17** before
either filing or deciding not to, and record the answer here with the
date it was checked. Both failure modes are real: filing a report that
is not required wastes an afternoon, and skipping one that is required
is a reporting violation. This is the one item on this page where the
repo cannot be the source of truth and an hour of an export lawyer's
time probably settles it permanently.

### 2. Universal links (two steps, both required)

Configured in `ios/Runner/Runner.entitlements` as
`applinks:nduzem.com`, but inert until:

1. **Associated Domains capability** enabled for `com.nduzem.app`
   in the Apple Developer portal, and the provisioning profile
   regenerated afterwards.
2. **Team ID** substituted for the `TEAMID` placeholder in
   `infra/www/.well-known/apple-app-site-association` (server repo), and
   the file deployed.

Verify after deploying — iOS fetches the AASA at install time and gives
no error when it fails:

```bash
curl -sI https://nduzem.com/.well-known/apple-app-site-association \
  | grep -i content-type          # must be application/json, no redirect
```

The Caddyfile sets that header explicitly, because the file has no
extension (Apple's spec forbids one) and `file_server` would otherwise
sniff it as `text/plain`, which iOS rejects silently.

Paths are claimed in two places that must stay in sync: the Android
`<intent-filter>` in `AndroidManifest.xml` enumerates prefixes inline;
iOS claims only the host and delegates path filtering to the AASA.
Changing a deep-link path means editing three files.

### 3. Signing

`CODE_SIGN_STYLE = Automatic` with no `DEVELOPMENT_TEAM` set. Open
`ios/Runner.xcworkspace` in Xcode once and pick the team, or pass
`--export-options-plist` in CI. Untouched here because the value is
account-specific and belongs in local config, not the repo.

## Two App Store Connect warnings that are expected, every upload

Neither blocks processing, TestFlight or review. Both were investigated
on 2026-12-05 and the conclusion is recorded here so the next upload
does not restart the investigation.

### "SDK version issue" — built with the iOS 26.5 SDK

Apple wants the iOS 27 SDK (Xcode 27) from **April 2027**. Until then
this is a notice with a date on it, not a defect. The action is to
upgrade Xcode before that deadline, and the reason to care early is
that an SDK bump is also a deployment-target and API-deprecation event,
so it is not a thing to do in the week of a release.

### "Upload Symbols Failed" — no dSYM for libsodium.framework

Verified, not assumed:

- The UUID Apple names (`000A7B4C-6EAC-3D55-A9E4-FBE2023EC4B3`) is
  exactly the UUID of the shipped `libsodium.framework` binary.
- The archive contains a dSYM for every other framework
  (`App`, `Flutter`, `Runner.app`, `flutter_secure_storage`,
  `objective_c`). Only libsodium is missing one.
- `sodium_libs` declares libsodium as a Swift PM `.binaryTarget`
  pointing at a prebuilt zip, and that xcframework contains no `.dSYM`
  for any slice. **Upstream never ships one**, so there is nothing
  local to fix and nothing to look for.

Consequence: a crash with frames inside libsodium symbolicates to
addresses rather than function names. That is tolerable. libsodium is
stable C, and the realistic failure is our misuse of it, which appears
in our own frames, which do symbolicate.

Do **not** silence it with `uploadSymbols: false` in an
ExportOptions.plist. That suppresses the warning by disabling symbol
upload for the whole app, trading a cosmetic message for the
symbolication of our own code.

This does not change when the client moves to `sodium` v4 per
ADR-0016: shipping prebuilt libsodium binaries was `sodium_libs`'
entire job, and its successor does the same thing through Dart build
hooks. The dSYM gap is a property of consuming a prebuilt binary, not
of the package consuming it.

### Supply chain, while we are here

The libsodium in the iOS app is a binary we did not build. It is
libsodium 1.0.20, downloaded at build time from a GitHub release in
`Skycoder42/libsodium_dart_bindings`, and pinned by SHA-256
`3ad2da2f58113f5e61ff45a397997ab9fe371fd7cf1a196ed342610d85153100`.

The pin is the mitigation and it is a real one: the build fails if the
artifact ever changes under us. What the pin does not establish is that
the binary corresponds to the libsodium source it claims, because the
release is not reproducible from source on our side and carries no
upstream signature we verify.

For a product whose security argument rests on libsodium this is worth
stating plainly rather than leaving for an auditor to find. It is the
same dependency on Android and the web, so it is not an iOS problem;
iOS is merely where Apple's tooling made it visible.

## Known iOS gaps (deliberate)

### In-app purchase: implemented on both sides, untested on a device

**This entry said the opposite until 2026-12-05 and was wrong.** It
described a state that the Apple verifier work superseded, and it told
an operator that iOS could not take payment on the day they were about
to build iOS. Re-verified against the source:

| | State |
|---|---|
| Client gate | `iap_purchase_service.dart` — `storeAvailable` admits `Platform.isIOS` as well as Android. The old `playAvailable` name went with it. |
| Client platform field | Returns `apple` on iOS for `/iap/verify`. The hardcoded `'google'` on the real-purchase path is fixed. |
| Server verifier | `AppleReceiptVerifier` verifies a **StoreKit 2 signed JWS offline** against Apple's bundled root certificate. No credentials and no network call, unlike Google. Not a seam, and not stub-only. |
| Consumable acknowledgement | Android-only by design: Play requires consumption, StoreKit does not. |

What is genuinely outstanding is operator work and testing, not code:

1. **StoreKit products in App Store Connect**, matching the catalog
   SKUs (`credit_starter`, `credit_standard`, `credit_pro`,
   `sub_personal`, `sub_pro`), each submitted and approved. Products
   that do not exist come back as an empty query, which the paywall
   renders as an empty paywall rather than an error.
2. **No purchase has ever completed on iOS.** Nothing above has been
   exercised against StoreKit sandbox or TestFlight, so treat the
   first one as a test and not a release gate passed.

Until (1) is done, iOS still cannot take payment — but the reason is
an empty catalog, not missing code, and the fix is in App Store
Connect rather than in this repo.

### Large-file receive lands in the app documents directory

SAF stream-save (ADR-0008) is Android-only. On iOS, `_saveLargeFile`
falls through to `_saveToExternalStorage`, which copies the plaintext
into the app's Documents directory under `Nduzem/`. Thanks to
`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`, that
directory is reachable in the Files app as **On My iPhone >
Nduzem** — but the user does not get to choose the destination the
way an Android user does. A native `UIDocumentPickerViewController`
export path would close the gap; not scoped yet.

Small files (under the warn threshold) use `file_picker.saveFile`, which
does present the iOS document picker, so the two size classes behave
differently. Worth knowing when testing.

### Not yet verified on iOS

The simulator run confirmed the app launches, Keychain reads succeed at
startup, and libsodium 1.0.20 initializes with `crypto_box_seal`,
secretstream, and Ed25519 all round-tripping natively. Everything below
needs a backend and, for some rows, real hardware:

- End-to-end send + receive against a live API
- Keychain persistence across app restarts and reinstalls
- Universal link routing (needs the operator steps above)
- `otpauth://` hand-off to a real authenticator app (simulator has none)
- Background upload behavior when the app is suspended mid-transfer
- Multi-GB transfers under real memory pressure

A cross-browser-QA-style checklist for iOS, mirroring
[web-cross-browser-qa.md](web-cross-browser-qa.md), is worth writing
before the first TestFlight build.
