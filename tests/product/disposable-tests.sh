#!/bin/bash
# disposable-tests.sh — product-level tests of disposable clones, through the CLI.
#
# Needs a stopped, installed VM ($BASE) with a disk snapshot ($SNAP) whose
# guest is Linux with the macvm guest agent (Ubuntu cloud image), in the
# library $MACVM_HOME.  Use a library of its own: the tests run guests with
# `macvm run` (in this process, not the app), change the library's cache
# limits (cache.yaml) and its lazy_cache folder, and checksum every file of
# $BASE before and after.  $BASE must not be used by anything else meanwhile.
# Clones are named dt-*; they are deleted at the end.  A disposable clone keeps
# nothing in the library but lazy_cache/: its definition (clones/NAME.yaml),
# a runtime folder (NAME/) while it runs, and unlinked spill files.
#
# Usage: MACVM=/path/to/macvm MACVM_HOME=/path/to/test-library BASE=base SNAP=clean \
#            disposable-tests.sh [--only REGEX] [--big-mb N]
# Data written stays small (well under 0.5 GB on the host at any time; RAM
# shares of 64 MiB make the spill paths run with little data).
#   RO_BASE=NAME  also run one disposable clone of NAME@$SNAP (NAME may be in use by
#                 other VMs, e.g. linked clones) and check its image is only read
# Several `macvm run` processes cannot share the private network (nor can a new
# one use it for a while after a kill -9): those runs use the framework's NAT.
set -u
MACVM=${MACVM:-macvm}
BASE=${BASE:?set BASE to an installed VM}
SNAP=${SNAP:?set SNAP to one of its snapshots}
LIB=${MACVM_HOME:?set MACVM_HOME to a test library}
export MACVM_HOME
RO_BASE=${RO_BASE:-}
ONLY=""; BIG_MB=160
while [ $# -gt 0 ]; do
    case $1 in --only) ONLY=$2; shift ;; --big-mb) BIG_MB=$2; shift ;; esac; shift
done
LOGS=$(mktemp -d)
CACHE="$LIB/lazy_cache"
PASS=0; FAIL=0; FAILED=()
M() { "$MACVM" "$@"; }
vmfile() { if [ -f "$LIB/$1/vm.yaml" ]; then echo "$LIB/$1/vm.yaml"; else echo "$CACHE/clones/$1.yaml"; fi; }
yaml() { grep -E "^[[:space:]]*$2:" "$(vmfile "$1")" | head -1 | sed -E "s/^[[:space:]]*$2: *//"; }
ip_of() { grep -A6 "^network:" "$(vmfile "$1")" | grep -E "^[[:space:]]+ip:" | awk '{print $2}'; }
g() { timeout "${3:-120}" "$MACVM" sh "$1" --timeout "${3:-120}" "$2" 2>/dev/null; }   # guest shell, as root
pid_of() { local l="$LIB/$1/.lock"; [ -f "$l" ] || l="$CACHE/$1/.lock"; [ -f "$l" ] || return 1; local p; p=$(awk '{print $1}' "$l"); kill -0 "$p" 2>/dev/null && echo "$p"; }
running() { [ -n "$(pid_of "$1")" ] && M status "$1" 2>/dev/null | grep -q "^state: *running"; }
wait_agent() { local i; for i in $(seq "${2:-180}"); do g "$1" true 10 >/dev/null && return 0; sleep 1; done; return 1; }
boot() {   # boot NAME: `macvm run` headless in the background; waits for the agent
    nohup "$MACVM" run "$1" --headless >>"$LOGS/$1.log" 2>&1 &
    wait_agent "$1" || { echo "$1 did not come up: $(tail -3 "$LOGS/$1.log")"; return 1; }
}
wait_exit() { local p=$1 i; for i in $(seq "${2:-90}"); do kill -0 "$p" 2>/dev/null || return 0; sleep 1; done; return 1; }
halt() {   # halt NAME: guest shutdown, then power off if needed; waits for the process
    local p; p=$(pid_of "$1") || return 0
    M stop "$1" >/dev/null 2>&1
    wait_exit "$p" 90 || { M stop "$1" --force >/dev/null 2>&1; wait_exit "$p" 30; }
}
used() { M cache --json | jq .usedBytes; }
share_of() { M cache --json | jq "[.shares[] | select(.owner == \"$1\") | .bytes] | add // -1"; }
cache_names() { ls -A "$CACHE" 2>/dev/null | grep -v '^clones$' | tr '\n' ' '; }      # anything but definitions
spill_names() { ls -A "$CACHE" 2>/dev/null | grep '^cache-' | tr '\n' ' '; }
defs() { ls -A "$CACHE/clones" 2>/dev/null | tr '\n' ' '; }
root_entries() { ls -A "$LIB" | grep -vE '^(lazy_cache|cache\.yaml|\.DS_Store)$' | tr '\n' ' '; }
ROOT0=""
root_same() { [ "$(root_entries)" = "$ROOT0" ] || { echo "library root changed: [$ROOT0] → [$(root_entries)]"; return 1; }; }
unlinked_spill() { lsof -a -p "$1" +L1 2>/dev/null | grep -c "lazy_cache/cache-"; }
base_sum() { (cd "$LIB/$BASE" && find . -type f ! -name .DS_Store ! -name '.lock' ! -name '.disk*.qcow2.lock' -print0 | sort -z | xargs -0 shasum -a 256) | shasum -a 256 | cut -c1-16; }
BASE_SUM=""
base_same() { local now; now=$(base_sum); [ "$now" = "$BASE_SUM" ] || { echo "$BASE's files changed ($BASE_SUM → $now)"; return 1; }; }
mib() { echo $(( $1 << 20 )); }
cleanup() {
    local v
    for v in dt-a dt-b dt-c dt-d dt-ro; do halt "$v"; done
    full_volume_off
    for v in dt-a dt-b dt-c dt-d dt-ro dt-x; do [ -e "$CACHE/clones/$v.yaml" ] && M delete "$v" >/dev/null 2>&1; done
    [ -n "${SAVED_CACHE_YAML:-}" ] && printf '%s\n' "$SAVED_CACHE_YAML" > "$LIB/cache.yaml"
    [ -z "${SAVED_CACHE_YAML:-}" ] && rm -f "$LIB/cache.yaml"
    true
}
check() {   # check NAME FUNCTION
    local name=$1; shift
    if [ -n "$ONLY" ] && ! [[ "$name" =~ $ONLY ]]; then return; fi
    local t0=$SECONDS out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then PASS=$((PASS+1)); printf 'PASS  %-42s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    else FAIL=$((FAIL+1)); FAILED+=("$name: $(echo "$out" | tail -1)"); printf 'FAIL  %-42s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"; fi
}
need() { "$@" || { echo "expected success: $*"; return 1; }; }
refuse() { if "$@" >/dev/null 2>&1; then echo "expected refusal: $*"; return 1; fi; }

# ---------------------------------------------------------------- creation

t_refusals_create() {
    refuse M clone "$BASE" dt-x --disposable || return 1                          # no snapshot
    refuse M clone "$BASE" dt-x --snapshot no-such-snap --disposable || return 1  # not a snapshot
    [ ! -e "$LIB/dt-x" ] && [ ! -e "$CACHE/clones/dt-x.yaml" ] || { echo "a refused clone left something"; return 1; }
    echo "no --snapshot, unknown snapshot: refused, nothing left behind"
}

t_create() {
    local v
    for v in dt-a dt-b dt-c dt-d; do need M clone "$BASE" "$v" --snapshot "$SNAP" --disposable >/dev/null || return 1; done
    refuse M clone "$BASE" dt-a --snapshot "$SNAP" --disposable || return 1       # exists
    refuse M clone dt-a dt-x --snapshot "$SNAP" --disposable || return 1          # a disposable clone has no snapshots
    refuse M clone dt-a dt-x --snapshot "$SNAP" || return 1
    root_same || return 1
    [ "$(defs)" = "dt-a.yaml dt-b.yaml dt-c.yaml dt-d.yaml " ] || { echo "definitions: $(defs)"; return 1; }
    [ -z "$(cache_names)" ] || { echo "lazy_cache holds more than definitions: $(cache_names)"; return 1; }
    grep -q "^disposable:" "$(vmfile dt-a)" && ! grep -q "^linked:" "$(vmfile dt-a)" || { echo "definition kind wrong"; return 1; }
    # Unique identities: MAC, machine identifier, address — across the clones and the base.
    local macs ids ips
    macs=$(for v in "$BASE" dt-a dt-b dt-c dt-d; do yaml "$v" macAddress; done | sort | uniq -d)
    ids=$(for v in "$BASE" dt-a dt-b dt-c dt-d; do yaml "$v" machineIdentifier; done | sort | uniq -d)
    ips=$(for v in dt-a dt-b dt-c dt-d; do ip_of "$v"; done | sort | uniq -d)
    [ -z "$macs$ids$ips" ] || { echo "duplicate identity: $macs $ids $ips"; return 1; }
    [ "$(yaml dt-a pendingHostname)" = "dt-a" ] || { echo "hostname not pending"; return 1; }
    base_same || return 1
    echo "4 clones: only lazy_cache/clones/dt-*.yaml written, library root unchanged; distinct MAC, machine ID, address; base unchanged"
}

t_machines_table() {
    local j; j=$(M machines --json) || return 1
    local types; types=$(echo "$j" | jq -r '[.[] | select(.name | startswith("dt-")) | .type] | unique | join(",")')
    [ "$types" = "disposable clone" ] || { echo "types: $types"; return 1; }
    local snapRow dtRow
    snapRow=$(echo "$j" | jq "[.[] | select(.type == \"snapshot\" and .parent == \"$BASE\" and .snapshot == \"$SNAP\") | .order][0]")
    dtRow=$(echo "$j" | jq '[.[] | select(.name == "dt-a") | .order][0]')
    [ "$dtRow" -gt "$snapRow" ] || { echo "dt-a (row $dtRow) not under its snapshot (row $snapRow)"; return 1; }
    echo "$j" | jq -e '.[] | select(.name == "dt-a") | .state == "stopped" and .cpus > 0 and .disks == 1 and .storageBytes != null' >/dev/null \
        || { echo "dt-a row: $(echo "$j" | jq -c '.[] | select(.name == "dt-a")')"; return 1; }
    echo "$j" | jq -e ".[] | select(.name == \"$BASE\") | .type == \"base\"" >/dev/null || { echo "base row wrong"; return 1; }
    echo "$(echo "$j" | jq length) rows; dt-* typed disposable clone, listed under $BASE › $SNAP"
}

t_refusals_offline() {
    refuse M snapshot dt-a save s1 || return 1
    refuse M disk dt-a add 1 || return 1
    refuse M disk dt-a compact || return 1
    refuse M snapshot "$BASE" delete "$SNAP" || return 1        # disposable clones run on it
    refuse M delete "$BASE" || return 1                          # it has clones
    refuse M snapshot "$BASE" save "$SNAP" --force || return 1  # would replace the snapshot they read
    M snapshot "$BASE" list | grep -q "^$SNAP" || { echo "$SNAP is gone"; return 1; }
    base_same || return 1
    echo "snapshot/add disk/compact of a disposable clone; deleting or replacing $BASE@$SNAP or $BASE: refused"
}

# ---------------------------------------------------------------- running

t_first_run() {
    M cache set --total 4G --per-vm 64M >/dev/null || return 1
    M set dt-a --memory 2 >/dev/null || return 1
    boot dt-a || return 1
    local i h; for i in $(seq 60); do h=$(g dt-a hostname 10); [ "$h" = "dt-a" ] && break; sleep 2; done
    [ "$h" = "dt-a" ] || { echo "guest hostname is '$h'"; return 1; }
    [ "$(share_of dt-a)" = "$(mib 64)" ] || { echo "RAM share $(share_of dt-a)"; return 1; }
    M machines --json | jq -e '.[] | select(.name == "dt-a") | .state == "running"' >/dev/null || { echo "table state not running"; return 1; }
    root_same || return 1
    [ -f "$CACHE/dt-a/nvram.bin" ] && [ -f "$CACHE/dt-a/.lock" ] || { echo "no runtime folder in lazy_cache: $(cache_names)"; return 1; }
    local net="address $(ip_of dt-a)"
    if grep -q "framework's NAT" "$LOGS/dt-a.log"; then
        net="framework NAT (private network held by another process)"
    else
        g dt-a "ip -4 addr show enp0s1 | grep -q '$(ip_of dt-a)/'" || { echo "guest address is not $(ip_of dt-a)"; return 1; }
    fi
    echo "booted; hostname dt-a, $net, RAM share 64 MiB; library root unchanged, runtime folder in lazy_cache"
}

t_refusals_running() {
    refuse M snapshot dt-a save live1 --live || return 1
    refuse M suspend dt-a || return 1
    refuse M disk "$BASE" compact || return 1                    # a disposable clone reads its image
    refuse M snapshot "$BASE" rename "$SNAP" renamed || return 1
    running dt-a || { echo "dt-a stopped"; return 1; }
    echo "live snapshot, suspend; compact or snapshot rename of $BASE while it runs: refused"
}

t_spill_big_file() {
    local p; p=$(pid_of dt-a)
    g dt-a "echo marker > /root/marker && sync" || return 1
    local w r1 r2
    w=$(g dt-a "dd if=/dev/urandom of=/root/big bs=1M count=$BIG_MB status=none && sync && sha256sum /root/big | cut -c1-64" 900) || { echo "write failed"; return 1; }
    [ "$(unlinked_spill "$p")" -ge 1 ] || { echo "no unlinked spill file open"; return 1; }
    [ -z "$(spill_names)" ] || { echo "spill file has a name: $(spill_names)"; return 1; }
    root_same || return 1
    r1=$(g dt-a "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/big | cut -c1-64" 900)
    r2=$(g dt-a "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/big | cut -c1-64" 900)
    [ -n "$w" ] && [ "$w" = "$r1" ] && [ "$r1" = "$r2" ] || { echo "checksums differ: $w / $r1 / $r2"; return 1; }
    local spill; spill=$(lsof -a -p "$p" +L1 2>/dev/null | awk '/lazy_cache\/cache-/ {print $7}' | head -1)
    echo "$BIG_MB MiB random file (share 64 MiB): sha256 same after 2 cold re-reads; spill file ${spill:-?} B, unlinked"
}

t_guest_reboot() {
    local p; p=$(pid_of dt-a)
    local before; before=$(g dt-a "cat /proc/sys/kernel/random/boot_id")
    g dt-a "nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &" 10
    local i now=""; for i in $(seq 180); do
        now=$(g dt-a "cat /proc/sys/kernel/random/boot_id" 5)
        [ -n "$now" ] && [ "$now" != "$before" ] && break; sleep 2
    done
    [ -n "$now" ] && [ "$now" != "$before" ] || { echo "guest did not come back from reboot (process $(kill -0 "$p" 2>/dev/null && echo alive || echo gone))"; return 1; }
    [ "$(pid_of dt-a)" = "$p" ] || { echo "the VM process changed"; return 1; }
    g dt-a "test -f /root/marker && test -f /root/big" || { echo "data lost on guest reboot"; return 1; }
    echo "rebooted inside the guest (same process): marker and big file still there"
}

t_stop_clean() {
    local p; p=$(pid_of dt-a)
    halt dt-a || return 1
    kill -0 "$p" 2>/dev/null && { echo "process still alive"; return 1; }
    [ -z "$(cache_names)" ] || { echo "left in lazy_cache: $(cache_names)"; return 1; }
    [ "$(defs)" = "dt-a.yaml dt-b.yaml dt-c.yaml dt-d.yaml " ] || { echo "definitions: $(defs)"; return 1; }
    [ "$(used)" = "0" ] || { echo "RAM still accounted: $(used)"; return 1; }
    root_same || return 1
    base_same || return 1
    echo "process gone; lazy_cache holds only the definitions; RAM returned; library root and base files unchanged"
}

t_second_run_clean() {
    boot dt-a || return 1
    g dt-a "test ! -e /root/marker && test ! -e /root/big" || { echo "changes survived the stop"; return 1; }
    local i h; for i in $(seq 60); do h=$(g dt-a hostname 10); [ "$h" = "dt-a" ] && break; sleep 2; done
    [ "$h" = "dt-a" ] || { echo "hostname '$h' on the second run"; return 1; }
    halt dt-a || return 1
    echo "second run starts from $SNAP: files gone, hostname set again"
}

t_kill9_midwrite() {
    boot dt-a || return 1
    local p; p=$(pid_of dt-a)
    g dt-a "echo k > /root/killmarker; sync; nohup dd if=/dev/urandom of=/root/k bs=1M count=128 conv=fsync >/dev/null 2>&1 &" 20
    sleep 12
    [ "$(unlinked_spill "$p")" -ge 1 ] || echo "(note: no spill yet at kill time)"
    kill -TERM "$p"; wait_exit "$p" 20 || { echo "process survived kill -TERM"; return 1; }
    [ -z "$(spill_names)" ] || { echo "spill file left: $(spill_names)"; return 1; }
    [ "$(used)" = "0" ] || { echo "dead process still accounted: $(used)"; return 1; }
    local leftover; leftover=$(cache_names)        # its runtime folder: removed by the next start
    base_same || return 1
    # A leftover file of a dead process is removed by the next start.
    local dead=99999; while kill -0 $dead 2>/dev/null; do dead=$((dead+1)); done
    mkdir -p "$CACHE"; : > "$CACHE/cache-$dead-stale1"
    boot dt-a || return 1
    [ ! -e "$CACHE/cache-$dead-stale1" ] || { echo "stale file not removed at start"; return 1; }
    [ "$(spill_names)" = "" ] || { echo "spill names: $(spill_names)"; return 1; }
    g dt-a "test ! -e /root/killmarker && test ! -e /root/k" || { echo "writes survived a sudden stop"; return 1; }
    [ "$(share_of dt-a)" = "$(mib 64)" ] || { echo "share after restart: $(share_of dt-a)"; return 1; }
    halt dt-a || return 1
    [ "$(used)" = "0" ] || { echo "RAM still accounted: $(used)"; return 1; }
    [ -z "$(cache_names)" ] || { echo "left in lazy_cache: $(cache_names)"; return 1; }
    echo "sudden stop (SIGTERM) mid-write: no spill file, no RAM accounted, base identical; leftover [${leftover% }] and a stale file removed by the next start, which was clean"
}

t_error_exit() {
    # A runtime folder left by a process that ended (unlocked) goes at the next start.
    mkdir -p "$CACHE/dt-zz"; : > "$CACHE/dt-zz/.lock"; : > "$CACHE/dt-zz/nvram.bin"
    local saved; saved=$(yaml dt-b cpuCount)
    sed -i '' -E "s/^cpuCount: .*/cpuCount: 999/" "$(vmfile dt-b)"
    timeout 120 "$MACVM" run dt-b --headless >"$LOGS/dt-b-error.log" 2>&1; local rc=$?
    sed -i '' -E "s/^cpuCount: .*/cpuCount: $saved/" "$(vmfile dt-b)"
    [ $rc -ne 0 ] || { echo "run with 999 CPUs succeeded"; return 1; }
    [ ! -e "$CACHE/dt-zz" ] || { echo "stale runtime folder not removed"; return 1; }
    [ -z "$(cache_names)" ] || { echo "left in lazy_cache: $(cache_names)"; return 1; }
    [ "$(used)" = "0" ] || { echo "RAM still accounted: $(used)"; return 1; }
    echo "failed start (exit $rc: $(tail -1 "$LOGS/dt-b-error.log" | cut -c1-60)): nothing left, no RAM accounted; a stale runtime folder was removed"
}

t_quota() {
    M cache set --total 96M --per-vm 64M >/dev/null || return 1
    local v; for v in dt-a dt-b dt-c; do M set "$v" --memory 1 >/dev/null || return 1; done
    boot dt-a || return 1; boot dt-b || return 1; boot dt-c || return 1
    local a b c
    a=$(share_of dt-a); b=$(share_of dt-b); c=$(share_of dt-c)
    [ "$a" = "$(mib 64)" ] && [ "$b" = "$(mib 32)" ] && [ "$c" = "0" ] || { echo "shares $a $b $c"; return 1; }
    [ "$(used)" = "$(mib 96)" ] || { echo "used $(used)"; return 1; }
    # dt-c has no RAM: everything it writes goes to its spill file.
    local w r; w=$(g dt-c "dd if=/dev/urandom of=/root/f bs=1M count=64 status=none && sync && sha256sum /root/f | cut -c1-64" 600)
    [ "$(unlinked_spill "$(pid_of dt-c)")" -ge 1 ] || { echo "dt-c has no spill file"; return 1; }
    r=$(g dt-c "echo 3 > /proc/sys/vm/drop_caches; sha256sum /root/f | cut -c1-64" 600)
    [ -n "$w" ] && [ "$w" = "$r" ] || { echo "spill-only checksum differs"; return 1; }
    # Stopping returns the share: the next start gets it.
    halt dt-b || return 1
    [ "$(used)" = "$(mib 64)" ] || { echo "used after stopping dt-b: $(used)"; return 1; }
    boot dt-d || return 1
    [ "$(share_of dt-d)" = "$(mib 32)" ] || { echo "dt-d got $(share_of dt-d)"; return 1; }
    # a sudden stop frees a share too, and accounting never goes negative.
    local p; p=$(pid_of dt-a); kill -TERM "$p"; wait_exit "$p" 20
    [ "$(used)" = "$(mib 32)" ] || { echo "used after a sudden stop of dt-a: $(used)"; return 1; }
    halt dt-c; halt dt-d
    [ "$(used)" = "0" ] || { echo "used at the end: $(used)"; return 1; }
    [ -z "$(cache_names)" ] || { echo "left in lazy_cache: $(cache_names)"; return 1; }
    base_same || return 1
    echo "96M total: 64M + 32M + 0 (spill-only, 64 MiB verified); stop and sudden stop return shares; ends at 0"
}

# A small volume for lazy_cache, to fill it.
FULL_DMG="$LOGS/full.dmg"; FULL_MNT="$LOGS/full"; CACHE_MOVED="$LOGS/lazy_cache.moved"
full_mounted() { [ -d "$FULL_MNT" ] && [ "$(stat -f %d "$FULL_MNT")" != "$(stat -f %d "$LOGS")" ]; }
full_volume_off() {     # also from cleanup (tests run in subshells): idempotent
    if full_mounted && [ -d "$FULL_MNT/clones" ] && [ -d "$CACHE_MOVED" ]; then
        rm -rf "$CACHE_MOVED/clones"; cp -R "$FULL_MNT/clones" "$CACHE_MOVED/"
    fi
    full_mounted && hdiutil detach "$FULL_MNT" -force >/dev/null 2>&1
    [ -L "$CACHE" ] && rm -f "$CACHE"
    [ -n "$CACHE_MOVED" ] && [ -d "$CACHE_MOVED" ] && mv "$CACHE_MOVED" "$CACHE"
    rm -f "$FULL_DMG"
}

t_disk_full() {
    hdiutil create -size 48m -fs APFS -volname dtfull "$FULL_DMG" >/dev/null || return 1
    mkdir -p "$FULL_MNT"; hdiutil attach "$FULL_DMG" -nobrowse -mountpoint "$FULL_MNT" >/dev/null || return 1
    rm -rf "$CACHE_MOVED"; [ -d "$CACHE" ] && mv "$CACHE" "$CACHE_MOVED"
    ln -s "$FULL_MNT" "$CACHE" || return 1
    cp -R "$CACHE_MOVED/clones" "$FULL_MNT/" || return 1      # the definitions live there too
    M cache set --total 4G --per-vm 16M >/dev/null || return 1
    M set dt-a --memory 2 >/dev/null || return 1
    boot dt-a || return 1
    local p; p=$(pid_of dt-a)
    # Direct writes to the raw /boot partition (not used while running): each
    # failed write reaches dd itself instead of hanging in a filesystem.
    local out; out=$(g dt-a "dd if=/dev/urandom of=/dev/vda16 bs=1M count=128 oflag=direct status=none 2>/tmp/dd.err; echo dd=\$?; head -c 80 /tmp/dd.err; echo; dmesg | grep -ciE 'I/O error'" 300)
    local ddrc errs; ddrc=$(echo "$out" | sed -n 's/^dd=//p'); errs=$(echo "$out" | tail -1)
    local hostErrs; hostErrs=$(grep -c "disk: NBD write" "$LOGS/dt-a.log")
    kill -0 "$p" 2>/dev/null || { echo "the VM process died"; return 1; }
    [ "$hostErrs" -gt 0 ] || { echo "no write errors reported by the host (dd=$ddrc)"; return 1; }
    [ -n "$ddrc" ] && [ "$ddrc" != "0" ] && [ "${errs:-0}" -gt 0 ] || { echo "guest saw no I/O error: $out"; return 1; }
    # Like a real disk that fails writes, the guest's own filesystem may give
    # up too (its journal writes fail at the same time); reported, not required.
    local after="guest still reads its disk"
    g dt-a "echo 3 > /proc/sys/vm/drop_caches && ls /usr/bin >/dev/null" 60 || after="guest filesystem gave up after failed writes"
    full_mounted || { echo "volume not mounted"; return 1; }
    M stop dt-a --force >/dev/null 2>&1; wait_exit "$p" 60 || return 1
    [ -z "$(cache_names)" ] || { echo "left on the volume: $(cache_names)"; return 1; }
    root_same || return 1
    local freeKB; freeKB=$(df -k "$FULL_MNT" | awk 'NR==2 {print $4}')
    [ "$(used)" = "0" ] || { echo "RAM still accounted: $(used)"; return 1; }
    base_same || return 1
    full_volume_off
    echo "48 MB volume filled: dd in the guest failed with an I/O error ($(echo "$out" | sed -n 2p | cut -c1-40)), $errs kernel I/O errors, $hostErrs on the host; $after; volume free again (${freeKB} KB); base identical"
}

t_ro_base() {
    [ -n "$RO_BASE" ] || { echo "skipped (RO_BASE not set)"; return 0; }
    local img="$LIB/$RO_BASE/disk0.qcow2"
    local before; before=$(M debug qcow2 info "$img" | grep " name=$SNAP ")
    need M clone "$RO_BASE" dt-ro --snapshot "$SNAP" --disposable >/dev/null || return 1
    M set dt-ro --memory 2 >/dev/null
    boot dt-ro || return 1
    local p; p=$(pid_of dt-ro)
    local modes; modes=$(lsof -a -p "$p" -Fa -- "$img" 2>/dev/null | grep '^a' | sort -u | tr '\n' ' ')
    g dt-ro "dd if=/dev/urandom of=/root/w bs=1M count=32 status=none && sync" 300 || return 1
    halt dt-ro || return 1
    local after; after=$(M debug qcow2 info "$img" | grep " name=$SNAP ")
    M delete dt-ro >/dev/null || return 1
    root_same || return 1
    [ "$modes" = "ar " ] || { echo "image opened with modes: $modes"; return 1; }
    [ -n "$before" ] && [ "$before" = "$after" ] || { echo "snapshot entry changed: $before / $after"; return 1; }
    echo "$RO_BASE/disk0.qcow2 open read-only (lsof: r) while in use by others; snapshot entry unchanged"
}

t_delete() {
    local v; for v in dt-a dt-b dt-c dt-d; do need M delete "$v" >/dev/null || return 1; [ ! -e "$CACHE/clones/$v.yaml" ] || return 1; done
    [ -z "$(ls -A "$CACHE" 2>/dev/null)" ] || { echo "lazy_cache not empty: $(ls -A "$CACHE" | tr '\n' ' ')"; return 1; }
    root_same || return 1
    M snapshot "$BASE" list | grep -q "^$SNAP" || { echo "$SNAP is gone"; return 1; }
    base_same || return 1
    echo "4 disposable clones deleted: lazy_cache empty (${CACHE##*/} $( [ -e "$CACHE" ] && echo 'empty' || echo 'removed')), library root and $BASE@$SNAP unchanged"
}

# ---------------------------------------------------------------- run

for v in dt-a dt-b dt-c dt-d dt-ro dt-x; do
    { [ -e "$LIB/$v" ] || [ -e "$CACHE/clones/$v.yaml" ]; } && { echo "$v exists: remove leftovers first"; exit 2; }
done
ROOT0=$(root_entries)
SAVED_CACHE_YAML=$( [ -f "$LIB/cache.yaml" ] && cat "$LIB/cache.yaml" )
trap 'cleanup; exit 130' INT TERM
echo "computing checksums of $BASE's files…"
BASE_SUM=$(base_sum)
echo "base: $BASE_SUM   logs: $LOGS"

check "refuse: create without a snapshot"     t_refusals_create
check "create 4 disposable clones"            t_create
check "machines table (json)"                 t_machines_table
check "refuse: offline operations"            t_refusals_offline
check "first run (hostname, address, share)"  t_first_run
check "refuse: while running"                 t_refusals_running
check "writes beyond RAM share (spill)"       t_spill_big_file
check "guest reboot keeps data"               t_guest_reboot
check "stop: dropped, cache empty, base same" t_stop_clean
check "second run is clean"                   t_second_run_clean
check "sudden stop mid-write"                     t_kill9_midwrite
check "start fails: nothing left"             t_error_exit
check "RAM quota, 4 clones"                   t_quota
check "lazy_cache volume full"                t_disk_full
check "read-only use of a shared image"       t_ro_base
check "delete"                                t_delete

cleanup
echo
echo "$PASS passed, $FAIL failed"
for f in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $f"; done
[ $FAIL -eq 0 ]
