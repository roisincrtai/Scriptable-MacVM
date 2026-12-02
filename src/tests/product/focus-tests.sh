#!/bin/bash
# focus-tests.sh — automation must never take the person's focus: `macvm app
# open`, `macvm start` and `macvm show` leave the frontmost app frontmost,
# and no Scriptable MacVM window comes above that app's windows.  Screenshots
# of a VM whose window is behind other windows still work.
#
# Needs a Linux VM $BASE with snapshot $SNAP (used through a disposable clone
# fc-a).  The app-launch case runs only when the app is not running or no VM
# runs (then the app is quit with `macvm app quit` first); otherwise SKIP.
# The probe (focus-probe.swift) is compiled into $BUILD (default: next to the
# macvm binary's build folder), never into src/.
#
# Usage: MACVM=/path/to/macvm BASE=linux-base SNAP=clean focus-tests.sh
set -u
MACVM=${MACVM:-macvm}
case $MACVM in */*) MACVM="$(cd "$(dirname "$MACVM")" && pwd)/$(basename "$MACVM")" ;; esac
BASE=${BASE:?set BASE}; SNAP=${SNAP:?set SNAP}
HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD=${BUILD:-"$(dirname "$(dirname "$(readlink -f "$MACVM")")")/../../tests"}
mkdir -p "$BUILD"; BUILD="$(cd "$BUILD" && pwd)"
PROBE="$BUILD/focus-probe"
APPID=com.cetuslab.macvm
LOGS=$(mktemp -d)
PASS=0; FAIL=0; SKIP=0; FAILED=()
M() { "$MACVM" "$@"; }
g() { timeout "${3:-60}" "$MACVM" sh "$1" --timeout "${3:-60}" "$2" 2>/dev/null; }
app_pid() { pgrep -f "Scriptable MacVM.app/Contents/MacOS/MacVM$" | head -1; }
state() { M list --json 2>/dev/null | jq -r ".[] | select(.name == \"$1\") | .state"; }
exists() { [ -n "$(state "$1")" ]; }
running_any() { M list --json 2>/dev/null | jq -e 'map(select(.state != "stopped")) | length > 0' >/dev/null; }
check() {
    local name=$1; shift
    local t0=$SECONDS out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then PASS=$((PASS+1)); printf 'PASS  %-36s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    elif [ $rc -eq 77 ]; then SKIP=$((SKIP+1)); printf 'SKIP  %-36s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    else FAIL=$((FAIL+1)); FAILED+=("$name: $(echo "$out" | tail -1)"); printf 'FAIL  %-36s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"; fi
}

F0=""
front() { "$PROBE" front | cut -d' ' -f1; }
# The person may switch apps meanwhile; what must never happen is macvm
# becoming frontmost, or one of its windows covering the frontmost app.
focus_kept() {   # $1: what was done
    local i f a
    for i in 1 2 3 4 5 6; do      # watch for a few seconds: windows can appear late
        f=$(front)
        if [ "$f" = "$APPID" ] && [ "$F0" != "$APPID" ]; then echo "$1: Scriptable MacVM became frontmost"; return 1; fi
        a=$("$PROBE" above "$(app_pid)" | head -1)
        [ "$a" = "ok" ] || [[ "$a" == ok* ]] || { echo "$1: $a window(s) of Scriptable MacVM above the frontmost app ($f)"; return 1; }
        sleep 0.5
    done
    echo "$1: frontmost $f, no macvm window above it"
}

t_probe() {
    swiftc -O -o "$PROBE" "$HERE/focus-probe.swift" >"$LOGS/swiftc.log" 2>&1 || { echo "probe build failed: $(tail -2 "$LOGS/swiftc.log")"; return 1; }
    F0=$(front); [ -n "$F0" ] || { echo "no frontmost app"; return 1; }
    echo "probe built; frontmost app at start: $F0"
}

t_app_open() {
    if [ -n "$(app_pid)" ]; then
        running_any && { echo "VMs are running: not quitting the app"; return 77; }
        M app quit >/dev/null 2>&1 || { echo "app quit failed"; return 1; }
    fi
    F0=$(front)
    M app open >/dev/null 2>&1 || { echo "app open failed"; return 1; }
    [ -n "$(app_pid)" ] || { echo "the app is not running"; return 1; }
    focus_kept "app open"
}

t_start() {
    [ "$F0" ] || F0=$(front)
    M clone "$BASE" fc-a --snapshot "$SNAP" --disposable >/dev/null || return 1
    M set fc-a --memory 2 >/dev/null
    F0=$(front)
    M start fc-a >/dev/null 2>&1 || { echo "start failed"; return 1; }
    focus_kept "start" || return 1
    local w; w=$("$PROBE" above "$(app_pid)" | sed -n 's/^windows //p')
    [ "${w:-0}" -ge 1 ] || { echo "the VM window is not on screen"; return 1; }
    echo "start: frontmost $(front), VM window on screen behind it"
}

t_show() {
    F0=$(front)
    M show fc-a >/dev/null 2>&1 || { echo "show failed"; return 1; }
    focus_kept "show"
}

t_screenshot() {
    local i; for i in $(seq 120); do g fc-a true 5 >/dev/null && break; sleep 1; done
    M screenshot fc-a -o "$LOGS/shot.png" >/dev/null 2>&1 || { echo "screenshot failed"; return 1; }
    [ "$(stat -f %z "$LOGS/shot.png")" -gt 1000 ] || { echo "empty screenshot"; return 1; }
    F0=$(front)
    focus_kept "screenshot of a window behind other windows"
}

cleanup() { exists fc-a && { M stop fc-a --force >/dev/null 2>&1; sleep 3; M delete fc-a >/dev/null 2>&1; }; rm -f "${LOGS:?}/shot.png"; true; }
trap 'cleanup; exit 130' INT TERM
exists fc-a && { echo "fc-a exists: remove it first"; exit 2; }

check "probe"                         t_probe
check "app open keeps focus"          t_app_open
check "start keeps focus"             t_start
check "show keeps focus"              t_show
check "screenshot behind windows"     t_screenshot
cleanup
echo
echo "$PASS passed, $FAIL failed, $SKIP skipped"
for f in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $f"; done
[ $FAIL -eq 0 ]
