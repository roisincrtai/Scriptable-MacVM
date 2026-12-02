#!/bin/bash
# disposable-tests.sh — product-level tests of disposable clones, through the
# app (`macvm clone --disposable`, `macvm start/stop`; never `macvm run`).
#
# A disposable clone exists only in the running app's memory and writes no
# file except, while it runs, its runtime folder and unlinked spill file in
# lazy_cache/.  It is gone when it stops or the app quits; the app removes
# lazy_cache when it quits and when it launches.
#
# Needs Scriptable MacVM running (this build) on the library $MACVM_HOME
# (default ~/Documents/macvm), and in it a stopped Linux VM $BASE with a disk
# snapshot $SNAP and the macvm guest agent.  Its files are checksummed before
# and after, so no other VM may use it (e.g. its linked clones) meanwhile.
# Clones are named dt-*.  Data written stays small (well under 0.5 GB).
#
# The tests that quit and reopen the app (quit with a clone running, crash
# leftovers, CLI without the app) run only when no other VM is running;
# otherwise they are reported as SKIP.
#
# Usage: MACVM=/path/to/macvm BASE=linux-base SNAP=clean disposable-tests.sh [--only REGEX]
set -u
MACVM=${MACVM:-macvm}
BASE=${BASE:?set BASE to an installed VM}
SNAP=${SNAP:?set SNAP to one of its snapshots}
LIB=${MACVM_HOME:-$HOME/Documents/macvm}
VMS="$LIB/vms"                      # VM folders (config/, run/, lazy_cache/ beside it)
RO_BASE=${RO_BASE:-$BASE}
ONLY=""
while [ $# -gt 0 ]; do case $1 in --only) ONLY=$2; shift ;; esac; shift; done
LOGS=$(mktemp -d)
CACHE="$LIB/lazy_cache"
APP="$(dirname "$(dirname "$(dirname "$(readlink -f "$(command -v "$MACVM")")")")")"        # …/Scriptable MacVM.app
PASS=0; FAIL=0; SKIP=0; FAILED=()
M() { "$MACVM" "$@"; }
g() { timeout "${3:-120}" "$MACVM" sh "$1" --timeout "${3:-120}" "$2" 2>/dev/null; }
app_pid() { pgrep -f "Scriptable MacVM.app/Contents/MacOS/MacVM$" | head -1; }
state() { M list --json 2>/dev/null | jq -r ".[] | select(.name == \"$1\") | .state"; }
exists() { [ -n "$(state "$1")" ]; }
wait_agent() { local i; for i in $(seq "${2:-180}"); do g "$1" true 10 >/dev/null && return 0; sleep 1; done; return 1; }
start_vm() { M start "$1" >>"$LOGS/$1.log" 2>&1 || { echo "start $1: $(tail -1 "$LOGS/$1.log")"; return 1; }; wait_agent "$1" || { echo "$1: no agent"; return 1; }; }
wait_gone() { local i; for i in $(seq "${2:-120}"); do exists "$1" || return 0; sleep 1; done; return 1; }
stop_vm() { exists "$1" || return 0; M stop "$1" >/dev/null 2>&1; wait_gone "$1" 90 || { M stop "$1" --force >/dev/null 2>&1; wait_gone "$1" 30; }; }
used() { M cache --json | jq .usedBytes; }
share_of() { M cache --json | jq "[.shares[] | select(.owner == \"$1\") | .bytes] | add // -1"; }
mine_in_cache() { ls -A "$CACHE" 2>/dev/null | grep -E '^dt-' | tr '\n' ' '; }
mib() { echo $(( $1 << 20 )); }
root_entries() { ls -A "$VMS" | grep -vE '^\.DS_Store$' | tr '\n' ' '; }
ROOT0=""; BASE_SUM=""
root_same() { [ "$(root_entries)" = "$ROOT0" ] || { echo "library root changed: [$ROOT0] → [$(root_entries)]"; return 1; }; }
base_sum() { (cd "$VMS/$BASE" && find . -type f ! -name .DS_Store ! -name '.lock' ! -name '.disk*.qcow2.lock' -print0 | sort -z | xargs -0 shasum -a 256) | shasum -a 256 | cut -c1-16; }
base_same() { local now; now=$(base_sum); [ "$now" = "$BASE_SUM" ] || { echo "$BASE's files changed"; return 1; }; }
others_running() { M list --json | jq -r '.[] | select(.state != "stopped" and (.name | startswith("dt-") | not)) | .name' | tr '\n' ' '; }
cleanup() {
    local v; for v in dt-a dt-b dt-c dt-d dt-ro dt-x; do stop_vm "$v"; exists "$v" && M delete "$v" >/dev/null 2>&1; done
    if [ -n "${SAVED_CACHE_YAML:-}" ]; then printf '%s\n' "$SAVED_CACHE_YAML" > "$LIB/config/cache.yaml"; else rm -f "$LIB/config/cache.yaml"; fi
    true
}
check() {
    local name=$1; shift
    if [ -n "$ONLY" ] && ! [[ "$name" =~ $ONLY ]]; then return; fi
    local t0=$SECONDS out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then PASS=$((PASS+1)); printf 'PASS  %-44s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    elif [ $rc -eq 77 ]; then SKIP=$((SKIP+1)); printf 'SKIP  %-44s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    else FAIL=$((FAIL+1)); FAILED+=("$name: $(echo "$out" | tail -1)"); printf 'FAIL  %-44s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"; fi
}
need() { "$@" || { echo "expected success: $*"; return 1; }; }
refuse() { if "$@" >/dev/null 2>&1; then echo "expected refusal: $*"; return 1; fi; }

app_quit() {
    M app quit --force >/dev/null 2>&1        # only called when no other VM runs
    local i; for i in $(seq 60); do [ -z "$(app_pid)" ] && return 0; sleep 1; done; return 1
}
app_up() { M clone no-such-vm x --snapshot s --disposable 2>&1 | grep -q "no VM named"; }    # the app answers
app_open() {
    M app open >/dev/null 2>&1
    local i; for i in $(seq 60); do app_up && return 0; sleep 1; done; return 1
}

# ---------------------------------------------------------------- creation

t_create() {
    refuse M clone "$BASE" dt-x --disposable || return 1                          # no snapshot
    refuse M clone "$BASE" dt-x --snapshot no-such-snap --disposable || return 1
    need M clone "$BASE" dt-a --snapshot "$SNAP" --disposable >/dev/null || return 1
    need M clone "$BASE" dt-b --snapshot "$SNAP" --disposable >/dev/null || return 1
    refuse M clone "$BASE" dt-a --snapshot "$SNAP" --disposable || return 1       # exists
    refuse M clone dt-a dt-x --snapshot "$SNAP" --disposable || return 1          # a disposable clone has no snapshots
    exists dt-x && { echo "a refused clone exists"; return 1; }
    [ "$(state dt-a)" = "stopped" ] || { echo "dt-a state: $(state dt-a)"; return 1; }
    M machines --json | jq -e '.[] | select(.name == "dt-a") | .type == "disposable clone"' >/dev/null || { echo "not in machines"; return 1; }
    root_same || return 1
    [ -z "$(mine_in_cache)" ] || { echo "files in lazy_cache: $(mine_in_cache)"; return 1; }
    [ ! -e "$CACHE/clones/dt-a.yaml" ] || { echo "a definition file was written"; return 1; }
    local ma mb; ma=$(M status dt-a | grep -c .); mb=$(M machines --json | jq -r '.[] | select(.name == "dt-b") | .name')
    [ "$ma" -gt 0 ] && [ "$mb" = "dt-b" ] || { echo "status/machines"; return 1; }
    base_same || return 1
    echo "dt-a, dt-b in list and machines (type disposable clone); no file anywhere; base unchanged"
}

t_refusals() {
    refuse M snapshot dt-a save s1 || return 1
    refuse M disk dt-a add 1 || return 1
    refuse M disk dt-a compact || return 1
    refuse M snapshot "$BASE" delete "$SNAP" || return 1
    refuse M snapshot "$BASE" save "$SNAP" --force || return 1
    refuse M delete "$BASE" || return 1
    M snapshot "$BASE" list | grep -q "^$SNAP" || { echo "$SNAP is gone"; return 1; }
    base_same || return 1
    echo "snapshot/add disk/compact of a clone; delete or replace of $BASE@$SNAP; delete of $BASE: refused while clones exist"
}

t_delete_defined() {
    need M delete dt-b >/dev/null || return 1
    exists dt-b && { echo "dt-b still listed"; return 1; }
    echo "a clone that never ran is deleted from memory"
}

# ---------------------------------------------------------------- running

t_run() {
    M cache set --total 4G --per-vm 64M >/dev/null || return 1
    need M set dt-a --memory 2 >/dev/null || return 1
    start_vm dt-a || return 1
    [ "$(state dt-a)" = "running" ] || { echo "state $(state dt-a)"; return 1; }
    local i h; for i in $(seq 60); do h=$(g dt-a hostname 10); [ "$h" = "dt-a" ] && break; sleep 2; done
    [ "$h" = "dt-a" ] || { echo "hostname '$h'"; return 1; }
    [ "$(share_of dt-a)" = "$(mib 64)" ] || { echo "RAM share $(share_of dt-a)"; return 1; }
    [ -f "$CACHE/dt-a/nvram.bin" ] || { echo "no runtime folder"; return 1; }
    root_same || return 1
    refuse M snapshot dt-a save live1 --live || return 1
    refuse M suspend dt-a || return 1
    refuse M disk "$BASE" compact || return 1
    refuse M snapshot "$BASE" rename "$SNAP" renamed || return 1
    echo "running in the app: hostname dt-a, 64 MiB share, runtime folder in lazy_cache; live snapshot, suspend, base compact/rename refused"
}

t_spill() {
    local p; p=$(app_pid)
    g dt-a "echo marker > /root/marker && sync" || return 1
    local w r1 r2
    w=$(g dt-a "dd if=/dev/urandom of=/root/big bs=1M count=160 status=none && sync && sha256sum /root/big | cut -c1-64" 600)
    [ "$(lsof -a -p "$p" +L1 2>/dev/null | grep -c "lazy_cache/cache-")" -ge 1 ] || { echo "no unlinked spill file"; return 1; }
    [ -z "$(ls "$CACHE" | grep '^cache-')" ] || { echo "a spill file has a name"; return 1; }
    r1=$(g dt-a "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/big | cut -c1-64" 600)
    r2=$(g dt-a "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/big | cut -c1-64" 600)
    [ -n "$w" ] && [ "$w" = "$r1" ] && [ "$r1" = "$r2" ] || { echo "checksums differ"; return 1; }
    echo "160 MiB file with a 64 MiB share: same sha256 after 2 cold re-reads; spill file unlinked"
}

t_reboot() {
    local before; before=$(g dt-a "cat /proc/sys/kernel/random/boot_id")
    g dt-a "nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &" 10
    local i now=""; for i in $(seq 180); do now=$(g dt-a "cat /proc/sys/kernel/random/boot_id" 5); [ -n "$now" ] && [ "$now" != "$before" ] && break; sleep 2; done
    [ -n "$now" ] && [ "$now" != "$before" ] || { echo "no reboot (state $(state dt-a))"; return 1; }
    g dt-a "test -f /root/marker && test -f /root/big" || { echo "data lost on guest reboot"; return 1; }
    echo "reboot inside the guest: still running, data kept"
}

t_stop_gone() {
    stop_vm dt-a || return 1
    exists dt-a && { echo "still listed"; return 1; }
    M machines --json | jq -e '.[] | select(.name == "dt-a")' >/dev/null && { echo "still in machines"; return 1; }
    [ -z "$(mine_in_cache)" ] || { echo "left in lazy_cache: $(mine_in_cache)"; return 1; }
    [ "$(share_of dt-a)" = "-1" ] || { echo "RAM still accounted"; return 1; }
    refuse M start dt-a || return 1
    root_same || return 1
    base_same || return 1
    echo "stopped: gone from list and machines, runtime folder deleted, RAM returned; library root and base unchanged"
}

t_sudden_stop() {
    need M clone "$BASE" dt-a --snapshot "$SNAP" --disposable >/dev/null || return 1
    start_vm dt-a || return 1
    g dt-a "nohup dd if=/dev/urandom of=/root/k bs=1M count=128 conv=fsync >/dev/null 2>&1 &" 20
    sleep 8
    M stop dt-a --force >/dev/null 2>&1
    wait_gone dt-a 60 || { echo "still listed after power-off"; return 1; }
    [ -z "$(mine_in_cache)" ] || { echo "left: $(mine_in_cache)"; return 1; }
    [ "$(share_of dt-a)" = "-1" ] || { echo "RAM still accounted"; return 1; }
    base_same || return 1
    echo "power-off mid-write: gone, nothing left, base identical"
}

t_quota() {
    M cache set --total 96M --per-vm 64M >/dev/null || return 1
    local v; for v in dt-a dt-b dt-c; do
        need M clone "$BASE" $v --snapshot "$SNAP" --disposable >/dev/null || return 1
        M set $v --memory 1 >/dev/null || return 1
    done
    start_vm dt-a || return 1; start_vm dt-b || return 1; start_vm dt-c || return 1
    local a b c; a=$(share_of dt-a); b=$(share_of dt-b); c=$(share_of dt-c)
    [ "$a" = "$(mib 64)" ] && [ "$b" = "$(mib 32)" ] && [ "$c" = "0" ] || { echo "shares $a $b $c"; return 1; }
    local w r; w=$(g dt-c "dd if=/dev/urandom of=/root/f bs=1M count=64 status=none && sync && sha256sum /root/f | cut -c1-64" 600)
    r=$(g dt-c "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/f | cut -c1-64" 600)
    [ -n "$w" ] && [ "$w" = "$r" ] || { echo "spill-only checksum differs"; return 1; }
    stop_vm dt-b || return 1
    [ "$(share_of dt-b)" = "-1" ] && [ "$(share_of dt-a)" = "$(mib 64)" ] || { echo "after stopping dt-b: $(M cache --json | jq -c .shares)"; return 1; }
    need M clone "$BASE" dt-d --snapshot "$SNAP" --disposable >/dev/null || return 1
    M set dt-d --memory 1 >/dev/null
    start_vm dt-d || return 1
    [ "$(share_of dt-d)" = "$(mib 32)" ] || { echo "dt-d got $(share_of dt-d)"; return 1; }
    stop_vm dt-a; stop_vm dt-c; stop_vm dt-d
    local mine; mine=$(M cache --json | jq '[.shares[] | select(.owner | startswith("dt-"))] | length')
    [ "$mine" = "0" ] && [ -z "$(mine_in_cache)" ] || { echo "left: $mine shares, $(mine_in_cache)"; return 1; }
    base_same || return 1
    echo "96M pool: 64M + 32M + 0 (spill-only, 64 MiB verified); a stopped clone's share went to a new one; ends with none"
}

t_ro_base() {
    [ -n "$RO_BASE" ] || { echo "RO_BASE not set"; return 77; }
    local img="$VMS/$RO_BASE/disk0.qcow2" before after
    before=$(M debug qcow2 info "$img" | grep " name=$SNAP ")
    need M clone "$RO_BASE" dt-ro --snapshot "$SNAP" --disposable >/dev/null || return 1
    M set dt-ro --memory 2 >/dev/null
    start_vm dt-ro || return 1
    g dt-ro "dd if=/dev/urandom of=/root/w bs=1M count=32 status=none && sync" 300 || return 1
    # Only meaningful if nothing else in the app has the image open for writing.
    local modes; modes=$(lsof -a -p "$(app_pid)" -Fa -- "$img" 2>/dev/null | grep '^a' | sort -u | tr '\n' ' ')
    stop_vm dt-ro || return 1
    after=$(M debug qcow2 info "$img" | grep " name=$SNAP ")
    [ -n "$before" ] && [ "$before" = "$after" ] || { echo "snapshot entry changed"; return 1; }
    case "$modes" in "ar ") echo "$RO_BASE's image open read-only (lsof: r); snapshot entry unchanged" ;;
        *) echo "snapshot entry unchanged (image modes '$modes': other VMs use it)" ;; esac
}

# ---------------------------------------------------------------- app quit / launch

t_app_quit() {
    local o; o=$(others_running); [ -z "$o" ] || { echo "other VMs running ($o): not quitting the app"; return 77; }
    need M clone "$BASE" dt-a --snapshot "$SNAP" --disposable >/dev/null || return 1
    need M clone "$BASE" dt-b --snapshot "$SNAP" --disposable >/dev/null || return 1
    start_vm dt-a || return 1
    app_quit || { echo "the app did not quit"; return 1; }
    [ ! -e "$CACHE" ] || { echo "lazy_cache still there: $(ls -A "$CACHE")"; return 1; }
    # With the app closed, disposable clones cannot be made.
    local msg; msg=$(M clone "$BASE" dt-x --snapshot "$SNAP" --disposable 2>&1) && { echo "clone made without the app"; app_open; return 1; }
    echo "$msg" | grep -q "open Scriptable MacVM" || { echo "unclear message: $msg"; app_open; return 1; }
    app_open || { echo "the app did not come back"; return 1; }
    exists dt-a || exists dt-b && { echo "clones survived the quit"; return 1; }
    root_same || return 1
    base_same || return 1
    echo "quit with dt-a running and dt-b defined: both gone, lazy_cache deleted; CLI without the app: \"$(echo "$msg" | cut -c1-60)…\""
}

t_crash_leftovers() {
    local o; o=$(others_running); [ -z "$o" ] || { echo "other VMs running ($o): not restarting the app"; return 77; }
    app_quit || return 1
    # What a crashed app leaves: a runtime folder, a named spill file, ledgers, an old definition.
    mkdir -p "$CACHE/dt-zz/guest-tools" "$CACHE/clones"
    : > "$CACHE/dt-zz/.lock"; : > "$CACHE/dt-zz/nvram.bin"; : > "$CACHE/cache-99999-leftover"
    echo "99999 tok 1048576 dt-zz" > "$CACHE/.ram-shares"; cp "$CACHE/.ram-shares" "$CACHE/.ramdisk-shares"
    echo "name: x" > "$CACHE/clones/dt-old.yaml"
    app_open || return 1
    [ ! -e "$CACHE" ] || { echo "left after launch: $(ls -A "$CACHE")"; return 1; }
    exists dt-old && { echo "an old definition shows up"; return 1; }
    echo "runtime folder, spill file, ledgers and an old definition left by a crash: removed at launch"
}

# ---------------------------------------------------------------- run

for v in dt-a dt-b dt-c dt-d dt-ro dt-x; do exists $v && { echo "$v exists: remove it first"; exit 2; }; done
M clone "$BASE" dt-probe --snapshot "$SNAP" --disposable >/dev/null 2>&1 && M delete dt-probe >/dev/null 2>&1 \
    || { echo "Scriptable MacVM (this version) must be running"; exit 2; }
SAVED_CACHE_YAML=$( [ -f "$LIB/config/cache.yaml" ] && cat "$LIB/config/cache.yaml" )
trap 'cleanup; exit 130' INT TERM
ROOT0=$(root_entries)
echo "checksumming $BASE…"; BASE_SUM=$(base_sum)
echo "app: $APP   logs: $LOGS"

check "create (in memory, no files)"              t_create
check "refusals while clones exist"               t_refusals
check "delete a clone that never ran"             t_delete_defined
check "run in the app"                            t_run
check "writes beyond the RAM share (spill)"       t_spill
check "guest reboot keeps data"                   t_reboot
check "stop: gone, nothing left"                  t_stop_gone
check "power-off mid-write: gone"                 t_sudden_stop
check "RAM quota with 3-4 clones"                 t_quota
check "read-only use of a shared image"           t_ro_base
check "app quit: clones and lazy_cache gone"      t_app_quit
check "crash leftovers removed at launch"         t_crash_leftovers

cleanup
echo
echo "$PASS passed, $FAIL failed, $SKIP skipped"
for f in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $f"; done
[ $FAIL -eq 0 ]
