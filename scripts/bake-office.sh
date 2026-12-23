#!/bin/bash
# Rebuilds Resources/native-office from the web office next to this repo, and
# replaces it only when everything read back right. Run it after changing any
# file listed under "sources" in the manifest.
#   scripts/bake-office.sh [work dir]   (keeps the export and the pictures)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WEB="${OFFICE_SRC:-$ROOT/../whatsmyagentdoing}"
WORK="${1:-$(mktemp -d)}"
OUT="$ROOT/Resources/native-office"
swift build --package-path "$ROOT/tools/office-baker"
BAKER="$ROOT/tools/office-baker/.build/debug/office-baker"
node "$WEB/scripts/export-rooms.cjs" "$WORK/export"
"$BAKER" bake "$WORK/export" "$WORK/native-office"
"$BAKER" check "$WORK/native-office" "$WORK/export" "$WORK/pictures"
mkdir -p "$OUT"
rm -f "$OUT"/*.lzfse "$OUT/manifest.json"
cp "$WORK/native-office"/* "$OUT/"
echo "baked into $OUT; pictures next to the browser's in $WORK/pictures"
