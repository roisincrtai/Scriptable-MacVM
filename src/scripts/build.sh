#!/bin/bash
# Builds Scriptable MacVM.app — the SwiftUI app and the CLI are one binary.
#
#   src/scripts/build.sh          release build
#   src/scripts/build.sh debug    debug build
#
# Nothing is built next to the sources.  Every build product goes into one
# output directory:
#
#   MACVM_BUILD_DIR, if set;
#   otherwise <superproject>/build/macvm when this checkout is a git submodule;
#   otherwise <checkout>/build (ignored by git).
#
#   <out>/swiftpm/      SwiftPM scratch (objects, intermediate binaries)
#   <out>/Scriptable MacVM.app  the app; the CLI is its Contents/MacOS/MacVM
#   <out>/bin/macvm     symlink to that binary, for scripts
#
# MACVM_ICON=path/to/icon.svg selects the app icon (default: share/icons icon 2).
#
# Use this script rather than plain `swift build`, which would create
# .build in the checkout and produce a binary without the virtualization entitlement.
# Signing is ad-hoc ("-"): com.apple.security.virtualization is unrestricted,
# so no developer account is involved.
set -euo pipefail
# The checkout root is two levels above this script (src/scripts/).
SRC="$(cd "$(dirname "$0")/../.." && pwd)"
if [ -n "${MACVM_BUILD_DIR:-}" ]; then
    OUT="$MACVM_BUILD_DIR"
else
    SUPER="$(git -C "$SRC" rev-parse --show-superproject-working-tree 2>/dev/null || true)"
    if [ -n "$SUPER" ]; then OUT="$SUPER/build/macvm"; else OUT="$SRC/build"; fi
fi
CONFIG="${1:-release}"

mkdir -p "$OUT"
SCRATCH="$OUT/swiftpm"
swift build --package-path "$SRC" --scratch-path "$SCRATCH" -c "$CONFIG"
BIN="$(swift build --package-path "$SRC" --scratch-path "$SCRATCH" -c "$CONFIG" --show-bin-path)"

APP="$OUT/Scriptable MacVM.app"
/bin/rm -rf "$APP" "$OUT/MacVM.app"     # (the bundle's former name)
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC/src/app/Info.plist" "$APP/Contents/Info.plist"
# App icon: icon 2 by default (see share/icons/README.md); MACVM_ICON picks another SVG.
ICON_SVG="${MACVM_ICON:-$SRC/share/icons/macvm-icon-02-window-in-window.svg}"
"$SRC/share/icons/make-icns.sh" "$ICON_SVG" "$APP/Contents/Resources/AppIcon.icns"
# Guest OS glyphs (vector, drawn by the app as template images).
cp -f "$SRC"/share/icons/os-*.svg "$APP/Contents/Resources/"
cp "$BIN/macvm" "$APP/Contents/MacOS/MacVM"
# The guest agent is copied into each guest through the read-only
# macvm-tools share; it ships next to the main binary.
cp "$BIN/macvm-guest-agent" "$APP/Contents/MacOS/macvm-guest-agent"
# The Linux guest agent (Python 3) and its systemd unit; the cloud-init seed
# of an imported Linux image installs them.
mkdir -p "$APP/Contents/Resources/linux-guest-agent"
cp "$SRC/src/guest-agent/linux/macvm-guest-agent" "$SRC/src/guest-agent/linux/macvm-guest-agent.service" \
   "$APP/Contents/Resources/linux-guest-agent/"
# The FreeBSD agent: the same script (cp follows the symlink) and an rc.d service.
mkdir -p "$APP/Contents/Resources/freebsd-guest-agent"
cp -L "$SRC/src/guest-agent/freebsd/macvm-guest-agent" "$SRC/src/guest-agent/freebsd/macvm_guest_agent" \
   "$APP/Contents/Resources/freebsd-guest-agent/"

# Ad-hoc by default: vmnet's shared network refuses an app signed with a
# development identity that lacks the vmnet entitlement.  MACVM_SIGN_IDENTITY
# picks another identity.  (An ad-hoc signature changes with every build, so
# macOS asks again for privacy grants such as Documents access.)
SIGN=${MACVM_SIGN_IDENTITY:--}
codesign --force --sign "$SIGN" "$APP/Contents/MacOS/macvm-guest-agent"
codesign --force --sign "$SIGN" --entitlements "$SRC/src/app/macvm.entitlements" "$APP"
codesign --verify --strict "$APP"

mkdir -p "$OUT/bin"
ln -sfn "../Scriptable MacVM.app/Contents/MacOS/MacVM" "$OUT/bin/macvm"

echo "app: $APP"
echo "cli: $OUT/bin/macvm help"
