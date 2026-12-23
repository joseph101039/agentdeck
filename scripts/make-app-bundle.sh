#!/bin/sh
# Creates AgentDeck.app from a directory containing the built binaries + icon.
#   usage: make-app-bundle.sh <src-dir> [dest-app-path]
# <src-dir> must contain: AgentDeck, agentdeck-hook, AppIcon.icns
#
# The new app is put together and signed next to the old one, which stays
# untouched until its replacement has been verified.
set -e
SRC="$1"
APP="${2:-$HOME/Applications/AgentDeck.app}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
for v in "$SCRIPT_DIR/VERSION" "$SCRIPT_DIR/../VERSION"; do
    [ -f "$v" ] && VERSION="$(cat "$v")" && break
done
VERSION="${VERSION:-0.0.0}"

fail() { echo "error: $*" >&2; exit 1; }

DEST="$APP"
APP="$DEST.new"
OLD="$DEST.old"
# However this run ends, and however the last one did: with no app in place,
# the one that was put aside goes back.
restore() {
    [ -d "$OLD" ] || return 0
    if [ -e "$DEST" ]; then rm -rf "$OLD"; else mv "$OLD" "$DEST"; fi
}
restore
trap 'rm -rf "$APP"; restore' EXIT
trap 'exit 1' HUP INT TERM

for f in AgentDeck agentdeck-hook AppIcon.icns; do
    [ -f "$SRC/$f" ] || fail "$SRC/$f not found"
done

# The office (whatsmyagentdoing) runs from a copy inside the bundle, so the
# app never depends on a checkout staying where it was built from.
OFFICE_SRC="${OFFICE_SRC:-$SCRIPT_DIR/../../whatsmyagentdoing}"
NATIVE="$SCRIPT_DIR/../Resources/native-office"
# OFFICE_SRC=none builds without it on purpose.
if [ "$OFFICE_SRC" != none ]; then
    [ -f "$OFFICE_SRC/bin/cli.js" ] || fail "$OFFICE_SRC/bin/cli.js not found (set OFFICE_SRC, or OFFICE_SRC=none)"
    # An older office, or a tree without baked rooms, is packaged with the
    # browser's 3D only.
    if [ ! -f "$OFFICE_SRC/public/office-native-sim.js" ] || [ ! -d "$NATIVE" ]; then
        echo "note: packaging without the natively drawn office" >&2
        NATIVE=none
    fi
fi
if [ "$OFFICE_SRC" != none ] && [ "$NATIVE" != none ]; then
    # The baked rooms are only right for the office they were baked from.
    [ -f "$NATIVE/manifest.json" ] || fail "$NATIVE/manifest.json not found (run scripts/bake-office.sh)"
    for f in public/office.js public/office-native-sim.js public/office3d.js; do
        sum="$(shasum -a 256 "$OFFICE_SRC/$f" | cut -d' ' -f1)"
        [ -n "$sum" ] && grep -q "$sum" "$NATIVE/manifest.json" \
            || fail "Resources/native-office was baked from another $f (run scripts/bake-office.sh)"
    done
    for f in $(sed -n 's/.*"file" : "\([^"]*\)".*/\1/p' "$NATIVE/manifest.json"); do
        [ -s "$NATIVE/$f.scn.lzfse" ] || fail "$NATIVE/$f.scn.lzfse not found (run scripts/bake-office.sh)"
        case "$f" in character-*) [ -s "$NATIVE/$f.clips.lzfse" ] || fail "$NATIVE/$f.clips.lzfse not found (run scripts/bake-office.sh)";; esac
    done
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC/AppIcon.icns" "$APP/Contents/Resources/"
cp "$SRC/AgentDeck" "$SRC/agentdeck-hook" "$APP/Contents/MacOS/"
if [ "$OFFICE_SRC" != none ]; then
    mkdir "$APP/Contents/Resources/office"
    rsync -a \
        --include='/bin/***' --include='/src/***' --include='/public/***' \
        --include='/assets/***' --include='/package.json' --include='/scenes.json' \
        --exclude='*' "$OFFICE_SRC/" "$APP/Contents/Resources/office/"
    [ "$NATIVE" = none ] || cp -R "$NATIVE" "$APP/Contents/Resources/native-office"
fi
TRUST_TOOL="$SCRIPT_DIR/../tools/trust-codex-hooks.mjs"
[ -f "$TRUST_TOOL" ] && cp "$TRUST_TOOL" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.tonyhoang.agentdeck</string>
    <key>CFBundleName</key><string>AgentDeck</string>
    <key>CFBundleExecutable</key><string>AgentDeck</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsLocalNetworking</key><true/></dict>
    <key>NSAppleEventsUsageDescription</key>
    <string>AgentDeck focuses the iTerm2 tab for the session you click, and reads tab titles to label rows.</string>
</dict>
</plist>
EOF

# A stable signing identity matters beyond tidiness: macOS keys Automation
# and Notification grants to it, and SwiftPM's linker-signed default changes
# identity on every rebuild — which silently revokes those grants.
codesign --force --sign - --identifier com.tonyhoang.agentdeck "$APP" 2>/dev/null || fail "ad-hoc codesign failed"
codesign --verify --strict "$APP" || fail "the new app's signature does not verify"

if [ -e "$DEST" ]; then mv "$DEST" "$OLD"; fi
mv "$APP" "$DEST" || fail "could not put the new app in place; the old one is back"
rm -rf "$OLD"

echo "Created $DEST (v${VERSION})"
echo "Next: open it, click 'Install hooks' in the popover footer, and add it"
echo "to System Settings > General > Login Items for reboot persistence."
