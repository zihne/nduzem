#!/usr/bin/env bash
#
# Capture App Store screenshots from the iOS simulator.
#
# Apple needs two sizes to submit a universal app
# (TARGETED_DEVICE_FAMILY is "1,2", so iPad is not optional):
#
#   iPhone 6.3"  1206 x 2622   iPhone 17 Pro          <- required
#   iPad 13"     2064 x 2752   iPad Pro 13-inch (M5)  <- required
#
# and one more that is optional but free, because we had already shot it:
#
#   iPhone 6.9"  1320 x 2868   iPhone 17 Pro Max      <- optional
#
# Every number was measured from this machine's simulator profiles
# (/Library/Developer/CoreSimulator/Profiles/DeviceTypes/*.simdevicetype/
# Contents/Resources/profile.plist, keys mainScreenWidth/Height) rather
# than copied from a size table, because the tables disagree with each
# other and with Apple's own help pages. If a future Xcode changes a
# device's pixel size, `verify` fails loudly instead of letting App
# Store Connect reject the upload.
#
# NOT THE BIGGEST IPHONE. The first version of this script shot only the
# 17 Pro Max, on the reasoning that the largest size covers the rest.
# That is wrong. App Store Connect's one REQUIRED iPhone class is
# "Dynamic Island (medium)" — 1179 x 2556 (6.1") or 1206 x 2622 (6.3").
# 1320 x 2868 belongs to "Dynamic Island (large)", which is optional.
# Supply only Pro Max shots and the required slot stays empty, so the
# submission cannot proceed however good the pictures are.
#
# Apple does still scale down from what it is given: "If your app's user
# interface is consistent across multiple device sizes and
# localizations, you only need to provide screenshots for the highest
# required resolution. App Store Connect automatically scales them down
# for smaller device sizes." The load-bearing word is *required*. The
# highest required iPhone resolution is 1206 x 2622.
#
# Of the two accepted medium sizes we shoot 6.3" rather than 6.1",
# because 1206 x 2622 is the larger and ASC takes either. iPhone 17 Pro
# and iPhone 17 both report it; the 17e is 1170 x 2532 (Face ID medium,
# a different and optional class) so it is NOT a substitute.
#
# THE ALPHA CHANNEL IS THE TRAP. `simctl io screenshot` writes RGBA, and
# Apple refuses images with an alpha channel ("Images can't include alpha
# channels or transparencies"). A capture that looks perfect is rejected
# on upload for a reason the error message states badly. Every shot taken
# here is flattened onto white and re-checked.
#
# Usage:
#   scripts/capture-store-screenshots.sh prepare <device> [API_BASE]
#   scripts/capture-store-screenshots.sh shot    <device> <label>
#   scripts/capture-store-screenshots.sh verify
#
# <device> is iphone, iphone-large or ipad.
#
# Typical session:
#   scripts/capture-store-screenshots.sh prepare iphone https://api.nduzem.com
#   # drive the app by hand in the simulator, then for each screen:
#   scripts/capture-store-screenshots.sh shot iphone 01-send
#   scripts/capture-store-screenshots.sh shot iphone 02-encrypting
#   scripts/capture-store-screenshots.sh verify
#
# Output lands in build/store-screenshots/<device>/.
#
# WHAT GOES IN THE PICTURES. This app's whole claim is that the operator
# sees nothing. A screenshot showing a real recipient address, a real
# filename or a real drop link contradicts that in the one place every
# prospective user looks, and it is permanent once reviewed. Use
# invented names and files. Nothing in this script can check that for
# you, which is why it is said here.

set -euo pipefail

CLIENT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_ROOT="$CLIENT_ROOT/build/store-screenshots"

# device key -> simulator device-type name, expected pixel W x H.
# A key may contain a dash; the variable suffix cannot, so resolve_device
# maps dash to underscore before the indirect expansion.
DEVICE_KEYS=(iphone iphone-large ipad)
DEVICE_NAME_iphone="iPhone 17 Pro"
DEVICE_DIMS_iphone="1206x2622"
DEVICE_NAME_iphone_large="iPhone 17 Pro Max"
DEVICE_DIMS_iphone_large="1320x2868"
DEVICE_NAME_ipad="iPad Pro 13-inch (M5)"
DEVICE_DIMS_ipad="2064x2752"

c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'; c_rst=$'\033[0m'
say()  { printf '%s\n' "==> $*"; }
ok()   { printf '%s\n' "  ${c_grn}✓${c_rst} $*"; }
warn() { printf '%s\n' "  ${c_ylw}!${c_rst} $*" >&2; }
fail() { printf '%s\n' "  ${c_red}✗${c_rst} $*" >&2; exit 1; }

resolve_device() {
    # $1 = a DEVICE_KEYS entry -> echoes "<udid>\t<name>\t<WxH>"
    local key="$1" name dims var safe
    safe="${key//-/_}"
    var="DEVICE_NAME_${safe}";  name="${!var:-}"
    var="DEVICE_DIMS_${safe}";  dims="${!var:-}"
    [[ -n "$name" ]] || fail "unknown device key '$key' (use: ${DEVICE_KEYS[*]})"

    local udid
    # `-j` would be cleaner but keeps us dependent on jq; the plain
    # listing is stable enough and the grep is anchored on the name.
    udid=$(xcrun simctl list devices available \
             | grep -F "$name (" \
             | head -1 \
             | sed -n 's/.*(\([0-9A-F-]\{36\}\)).*/\1/p')

    if [[ -z "$udid" ]]; then
        say "No '$name' simulator exists yet; creating one."
        local devtype runtime
        devtype=$(xcrun simctl list devicetypes \
                    | grep -F "$name (" | head -1 \
                    | sed -n 's/.*(\(com\.apple[^)]*\)).*/\1/p')
        [[ -n "$devtype" ]] || fail "Xcode has no device type named '$name'.
Install the matching simulator, or edit DEVICE_NAME_${safe} in this script."
        runtime=$(xcrun simctl list runtimes \
                    | grep -o 'com\.apple\.CoreSimulator\.SimRuntime\.iOS[^ ]*' \
                    | tail -1)
        [[ -n "$runtime" ]] || fail "no iOS simulator runtime installed"
        udid=$(xcrun simctl create "$name" "$devtype" "$runtime")
    fi
    # Tab-separated, NOT space: every device name has spaces in it
    # ("iPhone 17 Pro Max"), so a space-separated read assigns "iPhone"
    # to name and "17" to dims and every later check compares garbage.
    printf '%s\t%s\t%s\n' "$udid" "$name" "$dims"
}

cmd_prepare() {
    local key="${1:-}" api="${2:-${NDUZEM_API_BASE:-}}"
    [[ -n "$key" ]] || fail "usage: $0 prepare ${DEVICE_KEYS[0]}|${DEVICE_KEYS[1]}|${DEVICE_KEYS[2]} [API_BASE]"
    [[ -n "$api" ]] || fail "API_BASE is required (argument or NDUZEM_API_BASE).

Screenshots built against the default localhost base show an app that
cannot reach anything, and a reviewer cannot tell that from a picture."

    IFS=$'\t' read -r udid name dims < <(resolve_device "$key")
    say "Booting $name ($udid)…"
    xcrun simctl boot "$udid" 2>/dev/null || true
    xcrun simctl bootstatus "$udid" -b >/dev/null
    ok "booted"

    # Apple's marketing screenshots have always shown 9:41, a full
    # battery and full bars. Real status bars carry a half-empty
    # battery and a carrier name, which dates the image and distracts.
    say "Overriding the status bar…"
    xcrun simctl status_bar "$udid" override \
        --time "9:41" \
        --batteryState charged --batteryLevel 100 \
        --cellularMode active --cellularBars 4 \
        --wifiMode active --wifiBars 3 \
        --dataNetwork wifi 2>/dev/null \
        && ok "status bar pinned to 9:41, full battery, full bars" \
        || warn "status bar override failed — not fatal, shots will show
the simulator's own status bar."

    say "Building for the simulator (this is a debug build: fine for
pictures, never for upload)…"
    ( cd "$CLIENT_ROOT" && fvm flutter build ios --simulator --debug \
        --dart-define="NDUZEM_API_BASE=$api" )

    local app
    app=$(find "$CLIENT_ROOT/build/ios/iphonesimulator" -maxdepth 1 \
            -name '*.app' -print -quit)
    [[ -n "$app" ]] || fail "no .app under build/ios/iphonesimulator"

    say "Installing and launching…"
    xcrun simctl install "$udid" "$app"
    local bundle_id
    bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" \
                  "$app/Info.plist")
    xcrun simctl launch "$udid" "$bundle_id" >/dev/null
    ok "launched $bundle_id"

    xcrun open -a Simulator 2>/dev/null || open -a Simulator 2>/dev/null || true
    printf '\n%s\n' "Drive the app to each screen you want, then:
  $0 shot $key <label>

Expected output size for $name: $dims"
}

cmd_shot() {
    local key="${1:-}" label="${2:-}"
    [[ -n "$key" && -n "$label" ]] || fail "usage: $0 shot ${DEVICE_KEYS[0]}|${DEVICE_KEYS[1]}|${DEVICE_KEYS[2]} <label>"
    # Labels become filenames and App Store Connect orders by upload, so
    # keep them sortable and free of surprises.
    [[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] \
        || fail "label '$label' must be letters, digits, dot, dash, underscore"

    IFS=$'\t' read -r udid name dims < <(resolve_device "$key")
    xcrun simctl list devices | grep -F "$udid" | grep -q "(Booted)" \
        || fail "$name is not booted — run: $0 prepare $key"

    local dir="$OUT_ROOT/$key"
    mkdir -p "$dir"
    local raw="$dir/.$label.raw.png" final="$dir/$label.png"

    xcrun simctl io "$udid" screenshot "$raw" >/dev/null 2>&1 \
        || fail "screenshot failed"

    # Flatten onto white and drop the alpha channel. -alpha remove
    # composites against -background; -alpha off strips the channel so
    # the PNG is RGB, which is what Apple's validator insists on.
    if command -v magick >/dev/null; then
        magick "$raw" -background white -alpha remove -alpha off "$final"
    else
        python3 -I -c '
import sys
from PIL import Image
src, dst = sys.argv[1], sys.argv[2]
im = Image.open(src)
if im.mode in ("RGBA", "LA", "P"):
    im = im.convert("RGBA")
    bg = Image.new("RGB", im.size, (255, 255, 255))
    bg.paste(im, mask=im.split()[-1])
    im = bg
else:
    im = im.convert("RGB")
im.save(dst, "PNG")
' "$raw" "$final" \
            || fail "no ImageMagick and PIL failed — cannot strip the alpha
channel, and Apple rejects RGBA screenshots. Install one:
  brew install imagemagick"
    fi
    rm -f "$raw"

    check_one "$final" "$dims"
}

check_one() {
    local f="$1" want="$2"
    local got
    got=$(python3 -I -c '
import sys
from PIL import Image
im = Image.open(sys.argv[1])
print(f"{im.width}x{im.height}", im.mode, sep="|")
' "$f")
    local size="${got%%|*}" mode="${got##*|}"

    local bad=0
    [[ "$size" == "$want" ]] || { warn "$(basename "$f"): $size, expected $want"; bad=1; }
    [[ "$mode" == "RGB" ]]   || { warn "$(basename "$f"): mode $mode, expected RGB (alpha not stripped)"; bad=1; }
    (( bad )) && return 1
    ok "$(basename "$f") — $size RGB"
    return 0
}

cmd_verify() {
    [[ -d "$OUT_ROOT" ]] || fail "nothing captured yet ($OUT_ROOT does not exist)"
    local rc=0 total=0
    for key in "${DEVICE_KEYS[@]}"; do
        local dir="$OUT_ROOT/$key"
        [[ -d "$dir" ]] || continue
        IFS=$'\t' read -r _ name dims < <(resolve_device "$key")
        say "$name — $dir"
        local n=0
        while IFS= read -r f; do
            n=$((n + 1)); total=$((total + 1))
            check_one "$f" "$dims" || rc=1
        done < <(find "$dir" -maxdepth 1 -name '*.png' | sort)
        (( n == 0 )) && warn "no screenshots in $dir"
        # Apple takes at most 10 per size and needs at least 1; 4-6 is
        # the range that actually reads on a store page.
        (( n > 10 )) && { warn "$n shots — Apple accepts at most 10 per size"; rc=1; }
        (( n > 0 && n < 3 )) && warn "$n shot(s) — allowed, but 4-6 tells the story better"
    done
    (( total == 0 )) && fail "no screenshots found at all"
    # The required classes must each be non-empty or the submission is
    # blocked, however many optional shots exist.
    for key in iphone ipad; do
        local d="$OUT_ROOT/$key"
        if ! find "$d" -maxdepth 1 -name '*.png' 2>/dev/null | grep -q .; then
            warn "$key is a REQUIRED App Store size and has no screenshots"
            rc=1
        fi
    done
    if (( rc == 0 )); then
        ok "all $total screenshot(s) conform"
    else
        fail "some screenshots do not conform — see above"
    fi
}

case "${1:-}" in
    prepare) shift; cmd_prepare "$@" ;;
    shot)    shift; cmd_shot "$@" ;;
    verify)  shift; cmd_verify "$@" ;;
    *) fail "usage:
  $0 prepare <device> [API_BASE]
  $0 shot    <device> <label>
  $0 verify

<device> is one of: ${DEVICE_KEYS[*]}
  iphone        1206x2622  iPhone 17 Pro          REQUIRED
  ipad          2064x2752  iPad Pro 13-inch (M5)  REQUIRED
  iphone-large  1320x2868  iPhone 17 Pro Max      optional" ;;
esac
