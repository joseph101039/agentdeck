#!/bin/bash
# Packages a stand-in app into a temporary folder and breaks each step once:
# whatever fails, the app that was installed must still start.
#   scripts/test-make-app-bundle.sh      (needs whatsmyagentdoing next to this repo)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
APP="$T/Applications/AgentDeck.app"
RES="$APP/Contents/Resources"
bad=0

build() { # <name>: an app that prints its name
    mkdir -p "$T/$1"
    printf '#include <stdio.h>\nint main(void){puts("%s");}\n' "$1" > "$T/$1/main.c"
    cc -o "$T/$1/AgentDeck" "$T/$1/main.c" && cp "$T/$1/AgentDeck" "$T/$1/agentdeck-hook"
    cp "$ROOT/Resources/AppIcon.icns" "$T/$1/"
}
fake() { # <command> <body>: stands in front of the real one
    rm -rf "$T/bin"; mkdir "$T/bin"
    printf '#!/bin/bash\n%s\nexec "%s" "$@"\n' "$2" "$(command -v "$1")" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}
pack() { PATH="$T/bin:$PATH" "$ROOT/scripts/make-app-bundle.sh" "$T/$1" "$APP" > "$T/log" 2>&1; }
ok() { # <what> <test...>
    local what="$1"; shift
    if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; sed 's/^/      /' "$T/log"; bad=1; fi
}
runs() { [ "$("$APP/Contents/MacOS/AgentDeck" 2>/dev/null)" = "$1" ] && codesign --verify --strict "$APP" 2>/dev/null; }
clean() { [ "$(ls -A "$T/Applications")" = AgentDeck.app ]; }
refused() { # <what>: packing "new" fails and "old" is as it was
    if pack new; then ok "$1: refused" false; else ok "$1: refused, the old app starts, nothing left behind" eval 'runs old && clean'; fi
}

build old; build new
mkdir "$T/bin"
pack old
ok "first install" eval 'runs old && clean'
ok "office and native rooms are inside" test -f "$RES/office/public/office-native.js" -a -f "$RES/native-office/manifest.json"

fake rsync 'exit 1'; refused "copying fails"
fake codesign 'case "$*" in *--force*) exit 1;; esac'; refused "signing fails"
fake codesign 'case "$*" in *--verify*) exit 1;; esac'; refused "verifying fails"
fake mv 'case "$1" in *.new) exit 1;; esac'; refused "moving into place fails"
rm -rf "$T/bin"; mkdir "$T/bin"

# Assets that do not belong to this office.
mkdir -p "$T/repo/scripts" "$T/repo/Resources"
cp "$ROOT/scripts/make-app-bundle.sh" "$T/repo/scripts/"; cp -R "$ROOT/Resources/native-office" "$T/repo/Resources/"
real="$ROOT"; web="$(cd "$ROOT/../whatsmyagentdoing" && pwd)"; ROOT="$T/repo"
export OFFICE_SRC="$web"
rm "$T/repo/Resources/native-office/room-6-dark.scn.lzfse"; refused "a room is missing"
cp "$real/Resources/native-office/room-6-dark.scn.lzfse" "$T/repo/Resources/native-office/"
sed -i '' "s/$(shasum -a 256 "$web/public/office.js" | cut -d' ' -f1)/0/" "$T/repo/Resources/native-office/manifest.json"; refused "rooms from another office.js"
cp "$real/Resources/native-office/manifest.json" "$T/repo/Resources/native-office/"
rm "$T/repo/Resources/native-office/character-male-a.clips.lzfse"; refused "a character cannot move"
rm -r "$T/repo/Resources/native-office"
pack old
ok "no baked rooms: the browser's office only" eval 'runs old && clean && [ -f "$RES/office/public/office.js" ] && [ ! -e "$RES/native-office" ]'
unset OFFICE_SRC; ROOT="$real"

fake mv 'case "$1" in *.new) kill -9 $PPID; exit 1;; esac'
pack new
rm -rf "$T/bin"; mkdir "$T/bin"
ok "killed during the swap: the old app is kept aside" test -d "$APP.old" -a ! -e "$APP"
OFFICE_SRC="$T/nowhere" refused "the next run stops at its first check"
fake mv 'case "$1" in *.new) kill -TERM $PPID; sleep 0.2; exit 1;; esac'; refused "asked to stop during the swap"
rm -rf "$T/bin"; mkdir "$T/bin"

pack new
ok "upgrade" eval 'runs new && clean'
export OFFICE_SRC=none
pack old
ok "without an office" eval 'runs old && clean && [ ! -e "$RES/office" ] && [ ! -e "$RES/native-office" ]'
exit $bad
