#!/bin/bash
# extra-disks.sh — product-level tests of file and RAM disks (disk add-file /
# add-ram / remove / list), through the CLI, with guests run by `macvm run`.
#
# Needs, in the library $MACVM_HOME (use one of its own):
#   DBASE  a stopped Linux VM with snapshot $SNAP (macvm guest agent): the tests
#          make a disposable clone of it, which never writes its files;
#   LBASE  a stopped Linux VM with snapshot $SNAP that may get a linked clone
#          (its disk files are written: use a copy) and a file disk added and
#          removed again.  It is never started.
# Clones are named ed-*; they are deleted at the end.  Sizes are kept small
# (file disks 256 MB, RAM disks 128 MB at most at any time; all sparse, a few
# MB actually written) and everything is removed afterwards.
#
# Usage: MACVM=/path/to/macvm MACVM_HOME=/path/to/test-library DBASE=lin LBASE=lin-copy SNAP=clean \
#            extra-disks.sh [--only REGEX]
set -u
MACVM=${MACVM:-macvm}
DBASE=${DBASE:?set DBASE}; LBASE=${LBASE:?set LBASE}; SNAP=${SNAP:?set SNAP}
LIB=${MACVM_HOME:?set MACVM_HOME to a test library}
export MACVM_HOME
ONLY=""
while [ $# -gt 0 ]; do case $1 in --only) ONLY=$2; shift ;; esac; shift; done
LOGS=$(mktemp -d)
CACHE="$LIB/lazy_cache"
PASS=0; FAIL=0; FAILED=()
M() { "$MACVM" "$@"; }
vmfile() { if [ -f "$LIB/$1/vm.yaml" ]; then echo "$LIB/$1/vm.yaml"; else echo "$CACHE/clones/$1.yaml"; fi; }
g() { timeout "${3:-120}" "$MACVM" sh "$1" --timeout "${3:-120}" "$2" 2>/dev/null; }
pid_of() { local l="$LIB/$1/.lock"; [ -f "$l" ] || l="$CACHE/$1/.lock"; [ -f "$l" ] || return 1; local p; p=$(awk '{print $1}' "$l"); kill -0 "$p" 2>/dev/null && echo "$p"; }
wait_agent() { local i; for i in $(seq "${2:-180}"); do g "$1" true 10 >/dev/null && return 0; sleep 1; done; return 1; }
boot() { nohup "$MACVM" run "$1" --headless >>"$LOGS/$1.log" 2>&1 & wait_agent "$1" || { echo "$1 did not come up: $(tail -3 "$LOGS/$1.log")"; return 1; }; }
wait_exit() { local p=$1 i; for i in $(seq "${2:-90}"); do kill -0 "$p" 2>/dev/null || return 0; sleep 1; done; return 1; }
halt() { local p; p=$(pid_of "$1") || return 0; M stop "$1" >/dev/null 2>&1; wait_exit "$p" 90 || { M stop "$1" --force >/dev/null 2>&1; wait_exit "$p" 30; }; }
rd_used() { M cache --json | jq .ramDiskUsedBytes; }
rd_share() { M cache --json | jq "[.ramDiskShares[] | select(.owner == \"$1\") | .bytes] | add // 0"; }
cache_extra() { ls -A "$CACHE" 2>/dev/null | grep -v '^clones$' | tr '\n' ' '; }
alloc_kb() { du -k "$1" 2>/dev/null | awk '{print $1}'; }
mib() { echo $(( $1 << 20 )); }
SAVED_CACHE_YAML=""
cleanup() {
    local v
    for v in ed-d ed-l ed-x; do halt "$v"; done
    for v in ed-d ed-l ed-x; do { [ -e "$LIB/$v" ] || [ -e "$CACHE/clones/$v.yaml" ]; } && M delete "$v" >/dev/null 2>&1; done
    M disk "$LBASE" remove nkeep >/dev/null 2>&1
    M snapshot "$LBASE" delete ed-snap >/dev/null 2>&1
    M share "$LBASE" remove gone >/dev/null 2>&1
    if [ -n "$SAVED_CACHE_YAML" ]; then printf '%s\n' "$SAVED_CACHE_YAML" > "$LIB/cache.yaml"; else rm -f "$LIB/cache.yaml"; fi
    true
}
check() {
    local name=$1; shift
    if [ -n "$ONLY" ] && ! [[ "$name" =~ $ONLY ]]; then return; fi
    local t0=$SECONDS out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then PASS=$((PASS+1)); printf 'PASS  %-40s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    else FAIL=$((FAIL+1)); FAILED+=("$name: $(echo "$out" | tail -1)"); printf 'FAIL  %-40s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"; fi
}
need() { "$@" || { echo "expected success: $*"; return 1; }; }
refuse() { if "$@" >/dev/null 2>&1; then echo "expected refusal: $*"; return 1; fi; }

# In the guest: write 8 MiB of random data at MiB n/4 and the last MiB of
# disk LABEL (n MiB; direct I/O) and print their checksums; read them back likewise.
GW='d=/dev/disk/by-id/virtio-$L; n=$(( $(blockdev --getsize64 $d) >> 20 )); o=$((n/4));
  dd if=/dev/urandom of=/tmp/a bs=1M count=8 status=none; dd if=/dev/urandom of=/tmp/b bs=1M count=1 status=none;
  dd if=/tmp/a of=$d bs=1M seek=$o conv=notrunc oflag=direct status=none && dd if=/tmp/b of=$d bs=1M seek=$((n-1)) conv=notrunc oflag=direct status=none &&
  echo $(sha256sum /tmp/a | cut -c1-16)$(sha256sum /tmp/b | cut -c1-16)'
GR='d=/dev/disk/by-id/virtio-$L; n=$(( $(blockdev --getsize64 $d) >> 20 )); o=$((n/4));
  echo $(dd if=$d bs=1M skip=$o count=8 iflag=direct status=none | sha256sum | cut -c1-16)$(dd if=$d bs=1M skip=$((n-1)) count=1 iflag=direct status=none | sha256sum | cut -c1-16)'
ZERO='d=/dev/disk/by-id/virtio-$L; n=$(( $(blockdev --getsize64 $d) >> 20 )); o=$((n/4));
  dd if=$d bs=1M skip=$o count=8 iflag=direct status=none | cmp -s - <(head -c 8388608 /dev/zero) &&
  dd if=$d bs=1M skip=$((n-1)) count=1 iflag=direct status=none | cmp -s - <(head -c 1048576 /dev/zero) && echo zero'
gw() { g "$1" "L=$2; $GW" 300; }
gr() { g "$1" "L=$2; $GR" 300; }
gz() { [ "$(g "$1" "L=$2; $ZERO" 300)" = "zero" ]; }

# ---------------------------------------------------------------- setup and refusals

t_create_and_refuse() {
    need M clone "$DBASE" ed-d --snapshot "$SNAP" --disposable >/dev/null || return 1
    need M clone "$LBASE" ed-l --snapshot "$SNAP" >/dev/null || return 1
    refuse M disk ed-d add-file 0 || return 1
    refuse M disk ed-d add-file 1000 || return 1                        # not a multiple of 512
    refuse M disk ed-d add-file 64M --name this-label-is-far-too-long || return 1
    refuse M disk ed-d add-file 64M --name 'bad/label' || return 1
    refuse M disk ed-d add-ram 0 || return 1
    M cache set --ram-disks 128M >/dev/null || return 1
    refuse M disk ed-d add-ram 256M || return 1                         # over the RAM-disk limit
    refuse M cache set --ram-disks 100T || return 1                     # over half the host's memory
    M cache set --min-free 1000T >/dev/null || return 1
    local msg; msg=$(M disk ed-l add-file 64M 2>&1) && { echo "file disk accepted below the free-space margin"; return 1; }
    echo "$msg" | grep -q "less than .* free" || { echo "unclear message: $msg"; return 1; }
    M cache set --min-free 20G >/dev/null || return 1
    refuse M disk ed-d remove nosuch || return 1
    refuse M disk no-such-vm add-file 64M || return 1
    grep -q extraDisks "$(vmfile ed-d)" && { echo "a refused disk was recorded"; return 1; }
    [ ! -e "$LIB/ed-l/extra-disks" ] || { echo "a refused disk left files"; return 1; }
    echo "size 0 / not ×512 / label too long / bad label / over RAM limit / limit over half host RAM / below free-space margin / unknown label or VM: refused, nothing recorded"
}

t_add() {
    need M disk ed-d add-file 128M --name fdisk >/dev/null || return 1
    need M disk ed-d add-file 64M --name fdisk2 >/dev/null || return 1
    need M disk ed-d add-ram 128M --name rdisk >/dev/null || return 1
    refuse M disk ed-d add-file 64M --name fdisk || return 1            # duplicate label
    need M disk ed-l add-file 64M --name keep >/dev/null || return 1
    need M disk ed-l add-ram 64M --name lram >/dev/null || return 1
    # A disposable clone's disks are only recorded; nothing is created before it runs.
    [ -z "$(cache_extra)" ] || { echo "lazy_cache holds: $(cache_extra)"; return 1; }
    [ "$(ls "$CACHE/clones")" = "ed-d.yaml" ] || { echo "clones/: $(ls "$CACHE/clones")"; return 1; }
    local f="$LIB/ed-l/extra-disks/keep.img"
    [ "$(stat -f %z "$f")" = "$(mib 64)" ] || { echo "keep.img size $(stat -f %z "$f")"; return 1; }
    [ "$(alloc_kb "$f")" -lt 1024 ] || { echo "keep.img not sparse ($(alloc_kb "$f") KB)"; return 1; }
    local l; l=$(M disk ed-d list)
    echo "$l" | grep -qE "^fdisk	file	128 MB" && echo "$l" | grep -qE "^fdisk2	file	64 MB" && echo "$l" | grep -qE "^rdisk	ram	128 MB" \
        || { echo "list: $l"; return 1; }
    M machines --json | jq -e '.[] | select(.name == "ed-d") | .disks == 4' >/dev/null || { echo "table disk count"; return 1; }
    echo "disposable: 2 file + 1 RAM disk recorded only; linked: keep.img 64 MiB sparse ($(alloc_kb "$f") KB); list and table OK"
}

# ---------------------------------------------------------------- disposable clone

S_F=""; S_F2=""; S_R=""
t_disposable_run() {
    M set ed-d --memory 2 >/dev/null
    boot ed-d || return 1
    local rt="$CACHE/ed-d/extra-disks"
    [ "$(stat -f %z "$rt/fdisk.img")" = "$(mib 128)" ] && [ "$(stat -f %z "$rt/fdisk2.img")" = "$(mib 64)" ] \
        || { echo "runtime files: $(ls -l "$rt" 2>&1 | tail -2)"; return 1; }
    [ "$(rd_share ed-d)" = "$(mib 128)" ] || { echo "RAM-disk reservation $(rd_share ed-d)"; return 1; }
    # Order and serials: own disk, then fdisk, fdisk2, rdisk (then the seed).
    local order; order=$(g ed-d 'for b in vdb vdc vdd; do printf "%s:%s " $b $(cat /sys/block/$b/serial); done')
    [ "$order" = "vdb:fdisk vdc:fdisk2 vdd:rdisk " ] || { echo "guest order: $order"; return 1; }
    local sizes; sizes=$(g ed-d 'for l in fdisk fdisk2 rdisk; do printf "%s " $(blockdev --getsize64 /dev/disk/by-id/virtio-$l); done')
    [ "$sizes" = "134217728 67108864 134217728 " ] || { echo "sizes: $sizes"; return 1; }
    S_F=$(gw ed-d fdisk); S_F2=$(gw ed-d fdisk2); S_R=$(gw ed-d rdisk)
    [ ${#S_F} = 32 ] && [ ${#S_F2} = 32 ] && [ ${#S_R} = 32 ] || { echo "writes failed"; return 1; }
    [ "$(gr ed-d fdisk)" = "$S_F" ] && [ "$(gr ed-d fdisk2)" = "$S_F2" ] && [ "$(gr ed-d rdisk)" = "$S_R" ] \
        || { echo "read-back differs"; return 1; }
    printf '%s %s %s\n' "$S_F" "$S_F2" "$S_R" > "$LOGS/sums"
    echo "vdb/vdc/vdd = fdisk/fdisk2/rdisk (by-id), sizes exact, files in lazy_cache/ed-d, 128 MiB reserved; patterns read back"
}

t_disposable_reboot() {
    read -r S_F S_F2 S_R < "$LOGS/sums"
    local p; p=$(pid_of ed-d)
    local before; before=$(g ed-d "cat /proc/sys/kernel/random/boot_id")
    g ed-d "nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &" 10
    local i now=""; for i in $(seq 180); do now=$(g ed-d "cat /proc/sys/kernel/random/boot_id" 5); [ -n "$now" ] && [ "$now" != "$before" ] && break; sleep 2; done
    [ -n "$now" ] && [ "$now" != "$before" ] && [ "$(pid_of ed-d)" = "$p" ] || { echo "no reboot in the same process"; return 1; }
    [ "$(gr ed-d fdisk)" = "$S_F" ] && [ "$(gr ed-d fdisk2)" = "$S_F2" ] && [ "$(gr ed-d rdisk)" = "$S_R" ] \
        || { echo "data changed across the guest reboot"; return 1; }
    echo "guest reboot (same process): file and RAM disk data intact"
}

t_disposable_stop() {
    halt ed-d || return 1
    [ ! -e "$CACHE/ed-d" ] || { echo "runtime folder left: $(ls -R "$CACHE/ed-d" | head -5)"; return 1; }
    [ -z "$(cache_extra)" ] || { echo "lazy_cache holds: $(cache_extra)"; return 1; }
    [ "$(rd_used)" = "0" ] || { echo "RAM-disk reservation left: $(rd_used)"; return 1; }
    boot ed-d || return 1
    gz ed-d fdisk && gz ed-d fdisk2 && gz ed-d rdisk || { echo "a disk kept data across the stop"; return 1; }
    halt ed-d || return 1
    [ -z "$(cache_extra)" ] || { echo "lazy_cache holds: $(cache_extra)"; return 1; }
    echo "stop: image files deleted, RAM returned; next run: all three disks zero again"
}

t_disposable_kill9() {
    boot ed-d || return 1
    local p; p=$(pid_of ed-d)
    gw ed-d fdisk >/dev/null; gw ed-d rdisk >/dev/null
    kill -TERM "$p"; wait_exit "$p" 20 || { echo "process survived"; return 1; }
    # A sudden stop (SIGTERM: instant power-off, clean exit) leaves nothing behind.
    [ ! -e "$CACHE/ed-d/extra-disks/fdisk.img" ] || { echo "image left after a sudden stop"; return 1; }
    [ "$(rd_used)" = "0" ] || { echo "dead process still reserves RAM: $(rd_used)"; return 1; }
    # Stale cleanup happens at the next disposable-clone start (here one that fails).
    need M clone "$DBASE" ed-x --snapshot "$SNAP" --disposable >/dev/null || return 1
    sed -i '' -E "s/^cpuCount: .*/cpuCount: 999/" "$(vmfile ed-x)"
    timeout 120 "$MACVM" run ed-x --headless >"$LOGS/ed-x.log" 2>&1 && { echo "ed-x started"; return 1; }
    [ ! -e "$CACHE/ed-d" ] || { echo "stale runtime folder (with its image files) not removed"; return 1; }
    need M delete ed-x >/dev/null || return 1
    [ -z "$(cache_extra)" ] || { echo "lazy_cache holds: $(cache_extra)"; return 1; }
    echo "sudden stop (SIGTERM): image files removed at exit, no RAM reserved; stale leftovers are removed at the next start"
}

t_ram_limit() {
    M cache set --ram-disks 64M >/dev/null || return 1
    timeout 120 "$MACVM" run ed-d --headless >"$LOGS/ed-d-limit.log" 2>&1 && { echo "started over the limit"; return 1; }
    grep -q "RAM-disk limit" "$LOGS/ed-d-limit.log" || { echo "unclear message: $(tail -1 "$LOGS/ed-d-limit.log")"; return 1; }
    [ -z "$(cache_extra)" ] && [ "$(rd_used)" = "0" ] || { echo "left: $(cache_extra) / $(rd_used)"; return 1; }
    M cache set --ram-disks 256M >/dev/null
    echo "refused: $(grep -o "need .*free" "$LOGS/ed-d-limit.log" | head -1 | cut -c1-80)…; nothing left"
}

# ---------------------------------------------------------------- linked clone, normal VM

t_linked() { t_linked_body; local rc=$?; halt ed-l; return $rc; }
t_linked_body() {
    M set ed-l --memory 2 >/dev/null
    boot ed-l || return 1
    refuse M disk ed-l add-file 64M || return 1                       # running
    refuse M disk ed-l remove keep || return 1
    local sk sr; sk=$(gw ed-l keep); sr=$(gw ed-l lram)
    [ ${#sk} = 32 ] && [ ${#sr} = 32 ] || { echo "writes failed"; return 1; }
    halt ed-l || return 1
    local f="$LIB/ed-l/extra-disks/keep.img"
    [ -f "$f" ] && [ "$(alloc_kb "$f")" -ge 8192 ] || { echo "keep.img after stop: $(ls -l "$f" 2>&1)"; return 1; }
    boot ed-l || return 1
    [ "$(gr ed-l keep)" = "$sk" ] || { echo "file disk lost its data across the stop"; return 1; }
    gz ed-l lram || { echo "RAM disk kept data across the stop"; return 1; }
    halt ed-l || return 1
    need M disk ed-l remove keep >/dev/null || return 1
    [ ! -e "$f" ] || { echo "keep.img not deleted by remove"; return 1; }
    need M disk ed-l add-file 16M --name gone >/dev/null || return 1
    need M delete ed-l >/dev/null || return 1
    [ ! -e "$LIB/ed-l" ] || { echo "ed-l folder left"; return 1; }
    echo "file disk kept its data across a stop, RAM disk emptied; add/remove refused while running; remove and VM delete delete the image"
}

t_normal_vm() {
    need M disk "$LBASE" add-file 16M --name nkeep >/dev/null || return 1
    [ -f "$LIB/$LBASE/extra-disks/nkeep.img" ] || { echo "no image in the VM folder"; return 1; }
    M disk "$LBASE" list | grep -q "^nkeep	file	16 MB	$LIB/$LBASE/extra-disks/nkeep.img" || { echo "list: $(M disk "$LBASE" list)"; return 1; }
    need M disk "$LBASE" remove nkeep >/dev/null || return 1
    [ ! -e "$LIB/$LBASE/extra-disks" ] || { echo "extra-disks left in $LBASE"; return 1; }
    echo "$LBASE: image created in its folder, deleted (with the empty folder) by remove"
}

# ---------------------------------------------------------------- shares

t_shares() {
    mkdir -p "$LOGS/stage"
    local v; for v in ed-d "$LBASE"; do
        need M share $v add stage="$LOGS/stage:ro" >/dev/null || return 1
        need M share $v add st2="$LOGS/stage" --ro >/dev/null || return 1
        need M share $v add st3="$LOGS/stage" >/dev/null || return 1
        local l; l=$(M share $v list)
        echo "$l" | grep -qx "stage	$LOGS/stage	(ro)" && echo "$l" | grep -qx "st2	$LOGS/stage	(ro)" && echo "$l" | grep -qx "st3	$LOGS/stage" \
            || { echo "$v shares: $l"; return 1; }
        # What zsh makes of "$DIR:ro": the path with a trailing "o".
        local msg; msg=$(M share $v add bad="$LOGS/stageo" 2>&1) && { echo "accepted a missing folder"; return 1; }
        echo "$msg" | grep -q 'zsh' || { echo "no hint: $msg"; return 1; }
        for n in stage st2 st3; do need M share $v remove $n >/dev/null || return 1; done
    done
    echo "N=PATH:ro, --ro and plain parsed right on a disposable clone and a normal VM; a zsh-mangled path is refused with a hint"
}

t_missing_share() {
    # A share of the base whose folder is gone must not stop a clone from starting.
    mkdir -p "$LOGS/gone"
    need M share "$LBASE" add gone="$LOGS/gone" >/dev/null || return 1
    need M snapshot "$LBASE" save ed-snap >/dev/null || return 1
    need M clone "$LBASE" ed-x --snapshot ed-snap --disposable >/dev/null || return 1
    rmdir "$LOGS/gone"
    M set ed-x --memory 2 >/dev/null
    boot ed-x || return 1
    grep -q "skipping share" "$LOGS/ed-x.log" || { echo "no warning logged"; return 1; }
    halt ed-x; need M delete ed-x >/dev/null || return 1
    need M snapshot "$LBASE" delete ed-snap >/dev/null || return 1
    need M share "$LBASE" remove gone >/dev/null || return 1
    echo "clone of a base with a vanished share folder starts (share skipped with a warning)"
}

t_final() {
    need M delete ed-d >/dev/null || return 1
    [ -z "$(ls -A "$CACHE" 2>/dev/null)" ] || { echo "lazy_cache: $(ls -A "$CACHE")"; return 1; }
    [ "$(snapline)" = "$SNAPLINE0" ] || { echo "$DBASE's snapshot entry changed"; return 1; }
    [ "$(dsum)" = "$DSUM0" ] || { echo "$DBASE's files changed"; return 1; }
    echo "lazy_cache empty; $DBASE@$SNAP entry and its vm.yaml/NVRAM/seed unchanged"
}

snapline() { M debug qcow2 info "$LIB/$DBASE/disk0.qcow2" | grep " name=$SNAP "; }
dsum() { (cd "$LIB/$DBASE/" && shasum -a 256 vm.yaml nvram.bin cidata.iso snapshots/*/nvram.bin 2>/dev/null) | shasum | cut -c1-16; }

# ---------------------------------------------------------------- run

for v in ed-d ed-l ed-x; do { [ -e "$LIB/$v" ] || [ -e "$CACHE/clones/$v.yaml" ]; } && { echo "$v exists: remove leftovers first"; exit 2; }; done
SAVED_CACHE_YAML=$( [ -f "$LIB/cache.yaml" ] && cat "$LIB/cache.yaml" )
SNAPLINE0=$(snapline); DSUM0=$(dsum)
trap 'cleanup; exit 130' INT TERM
echo "logs: $LOGS"

check "create clones; refusals"              t_create_and_refuse
check "add file and RAM disks"               t_add
check "disposable: run, order, patterns"     t_disposable_run
check "disposable: guest reboot keeps data"  t_disposable_reboot
check "disposable: stop deletes, next empty" t_disposable_stop
check "disposable: sudden stop, stale cleanup"   t_disposable_kill9
check "RAM-disk limit refuses start"         t_ram_limit
check "linked clone: keep, remove, delete"   t_linked
check "normal VM: add and remove file disk"  t_normal_vm
check "shares: :ro parsing, zsh hint"        t_shares
check "missing share folder is skipped"      t_missing_share
check "end state"                            t_final

cleanup
echo
echo "$PASS passed, $FAIL failed"
for f in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $f"; done
[ $FAIL -eq 0 ]
