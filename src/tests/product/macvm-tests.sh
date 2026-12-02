#!/bin/bash
# macvm-tests.sh — product-level tests of macvm, all through its CLI.
#
# Needs an installed VM ($BASE) with a snapshot ($SNAP) whose guest has the
# macvm guest agent, and MacVM.app built (it is started if not running).
# The tests make linked clones named mt-*, run them, and delete them again;
# $BASE itself is never started or changed (only clone heads are added to
# and removed from its disk files).
#
# Usage: MACVM=/path/to/macvm BASE=base SNAP=clean macvm-tests.sh [--offline] [--only SUBSTRING]
#   --offline   skip the tests that boot guests
#   BRIDGE_TEST=1  also boot a clone bridged onto the default host interface
set -u
MACVM=${MACVM:-macvm}
BASE=${BASE:?set BASE to an installed VM}
SNAP=${SNAP:?set SNAP to one of its snapshots}
LIB=${MACVM_HOME:-$HOME/Documents/macvm}
VMS="$LIB/vms"                      # VM folders (config/, run/, lazy_cache/ beside it)
OFFLINE=0; ONLY=""
while [ $# -gt 0 ]; do
    case $1 in --offline) OFFLINE=1 ;; --only) ONLY=$2; shift ;; esac; shift
done
PASS=0; FAIL=0; FAILED=()
M() { "$MACVM" "$@"; }
yaml() { grep -E "^[[:space:]]*$2:" "$VMS/$1/vm.yaml" | head -1 | sed -E "s/^[[:space:]]*$2: *//"; }
ip_of() { grep -A6 "^network:" "$VMS/$1/vm.yaml" | grep -E "^[[:space:]]+ip:" | awk '{print $2}'; }
gx() { timeout "${3:-60}" "$MACVM" exec "$1" -- sh -c "$2" 2>/dev/null; }
entries() { "$MACVM" debug qcow2 info "$VMS/$BASE/disk0.qcow2" 2>/dev/null; }
wait_agent() { local i; for i in $(seq "${2:-120}"); do gx "$1" true 10 && return 0; sleep 1; done; return 1; }
wait_stopped() { local i; for i in $(seq 60); do M list | grep -qE "^$1[[:space:]]+(stopped|suspended)" && return 0; sleep 1; done; return 1; }
app_pid() { pgrep -f "MacVM.app/Contents/MacOS/MacVM" | head -1; }
cleanup() {
    local v
    for v in mt-c mt-b mt-a mt-x mt-r mt-n1 mt-n2 mt-br; do
        [ -d "$VMS/$v" ] || continue
        M stop "$v" --force >/dev/null 2>&1; wait_stopped "$v" >/dev/null
    done
    for v in mt-c mt-b mt-r mt-x mt-a mt-n2 mt-n1 mt-br; do [ -d "$VMS/$v" ] && M delete "$v" >/dev/null 2>&1; done
    M network unreserve 02:00:00:00:00:42 >/dev/null 2>&1
    true
}
check() {   # check NAME FUNCTION
    local name=$1; shift
    if [ -n "$ONLY" ] && [[ "$name" != *"$ONLY"* ]]; then return; fi
    local t0=$SECONDS out rc
    out=$("$@" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then PASS=$((PASS+1)); printf 'PASS  %-40s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"
    else FAIL=$((FAIL+1)); FAILED+=("$name: $(echo "$out" | tail -1)"); printf 'FAIL  %-40s %4ds  %s\n' "$name" $((SECONDS-t0)) "$(echo "$out" | tail -1)"; fi
}
need() { "$@" || { echo "expected success: $*"; return 1; }; }
refuse() { if "$@" >/dev/null 2>&1; then echo "expected refusal: $*"; return 1; fi; }

# ---------------------------------------------------------------- engine

t_qcow2_selftest() {
    local seed d; d=$(mktemp -d)
    for seed in 11 12 13; do
        M debug qcow2 selftest "$d" --rounds 500 --seed $seed | grep -q "selftest OK" || { echo "seed $seed failed"; rm -rf "$d"; return 1; }
    done
    rm -rf "$d"; echo "3 seeds × 500 rounds (snapshots, reverts, clone heads)"
}

# ---------------------------------------------------------------- linked clones (offline)

t_clone_linked() {
    need M clone "$BASE" mt-a --snapshot "$SNAP" --hostname mt-alpha >/dev/null || return 1
    local files; files=$(ls "$VMS/mt-a" | tr '\n' ' ')
    [ "$files" = "nvram.bin vm.yaml " ] || { echo "clone folder holds: $files"; return 1; }
    grep -q "^linked:" "$VMS/mt-a/vm.yaml" || { echo "no link in vm.yaml"; return 1; }
    [ "$(yaml mt-a macAddress)" != "$(yaml "$BASE" macAddress)" ] || { echo "same MAC as $BASE"; return 1; }
    [ "$(yaml mt-a machineIdentifier)" != "$(yaml "$BASE" machineIdentifier)" ] || { echo "same machine identifier"; return 1; }
    [ "$(yaml mt-a pendingHostname)" = "mt-alpha" ] || { echo "hostname not pending"; return 1; }
    [ -n "$(ip_of mt-a)" ] || { echo "no private address"; return 1; }
    entries | grep -q "clone:" || { echo "no head in $BASE's image"; return 1; }
    echo "vm.yaml + nvram.bin only; new MAC, machine ID, address $(ip_of mt-a)"
}

t_clone_refusals() {
    refuse M clone "$BASE" mt-x || return 1                        # no --snapshot
    refuse M clone "$BASE" mt-a --snapshot "$SNAP" || return 1     # exists
    refuse M clone "$BASE" mt-x --snapshot no-such-snap || return 1
    refuse M clone "$BASE" "bad name" --snapshot "$SNAP" || return 1
    refuse M clone "$BASE" mt-x --snapshot "$SNAP" --hostname "bad_host" || return 1
    [ ! -d "$VMS/mt-x" ] || { echo "a refused clone left a folder"; return 1; }
    echo "missing snapshot, existing name, bad names refused; nothing left behind"
}

t_clone_snapshots() {
    need M snapshot mt-a save s1 >/dev/null || return 1
    entries | grep -q "@s1" || { echo "clone snapshot not stored as head@s1"; return 1; }
    need M snapshot mt-a rename s1 s2 >/dev/null || return 1
    entries | grep -q "@s2" && ! entries | grep -q "@s1" || { echo "rename not in the image"; return 1; }
    [ -d "$VMS/mt-a/snapshots/s2" ] || { echo "side files not renamed"; return 1; }
    refuse M snapshot mt-a rename s2 "bad/name" || return 1
    need M snapshot mt-a restore s2 >/dev/null || return 1
    echo "save, rename, restore on a linked clone"
}

t_clone_of_clone() {
    need M clone mt-a mt-b --snapshot s2 >/dev/null || return 1
    [ "$(yaml mt-b parent)" = "mt-a" ] && [ "$(yaml mt-b storage)" = "$BASE" ] || { echo "parent/storage wrong"; return 1; }
    [ "$(ip_of mt-b)" != "$(ip_of mt-a)" ] || { echo "same address as mt-a"; return 1; }
    echo "parent mt-a, data in $BASE's files, own address $(ip_of mt-b)"
}

t_rename_vm() {
    need M rename mt-a mt-r >/dev/null || return 1
    [ "$(yaml mt-b parent)" = "mt-r" ] || { echo "child's parent did not follow"; return 1; }
    refuse M rename mt-r mt-b || return 1                          # taken
    need M rename mt-r mt-a >/dev/null || return 1
    [ "$(yaml mt-b parent)" = "mt-a" ] || { echo "child's parent did not follow back"; return 1; }
    echo "rename follows into the child; taken name refused"
}

t_delete_rules() {
    refuse M delete mt-a || return 1                               # has a child
    refuse M delete "$BASE" || return 1                            # has linked clones
    local before; before=$(entries | grep -c "clone:")
    need M delete mt-b >/dev/null || return 1
    [ ! -d "$VMS/mt-b" ] || { echo "folder left"; return 1; }
    [ "$(entries | grep -c "clone:")" -lt "$before" ] || { echo "head not removed from the image"; return 1; }
    need M snapshot mt-a delete s2 >/dev/null || return 1
    entries | grep -q "@s2" && { echo "snapshot entry left"; return 1; }
    M debug qcow2 check "$VMS/$BASE/disk0.qcow2" | grep -q "^OK (0 leaked" || { echo "image check failed"; return 1; }
    echo "parents refused; clone's head and snapshot entries removed; image OK"
}

# ---------------------------------------------------------------- network & account (offline)

t_network_config() {
    refuse M network set --subnet 8.8.8.0/24 || return 1           # not RFC 1918
    refuse M network set --subnet 172.32.0.0/24 || return 1        # outside 172.16/12
    refuse M network set --subnet 172.16.0.5/24 || return 1        # host bits
    refuse M network set --range 172.16.0.0-172.16.0.20 || return 1
    refuse M network set --lease 5 || return 1
    M network show | grep -q "host:      172.16.0.1" || { echo "host address not .1"; return 1; }
    M network show --json | grep -q '"rangeStart" : "172.16.0.10"' || { echo "range not spelled out"; return 1; }
    echo "bad subnets, range, lease refused; actual addresses shown"
}

t_reservations() {
    need M network reserve 02:00:00:00:00:42 172.16.0.42 --name printer >/dev/null || return 1
    refuse M network reserve 02:00:00:00:00:43 172.16.0.42 || return 1          # address taken
    refuse M network reserve 02:00:00:00:00:44 "$(ip_of mt-a)" || return 1      # a VM's address
    refuse M network reserve zz:00:00:00:00:44 172.16.0.44 || return 1
    M network show | grep -q "printer.*172.16.0.42.*reservation" || { echo "not in the table"; return 1; }
    need M network reserve "$(yaml mt-a macAddress)" 172.16.0.77 >/dev/null || return 1
    [ "$(ip_of mt-a)" = "172.16.0.77" ] || { echo "VM MAC reservation did not set its address"; return 1; }
    refuse M set mt-a --ip 172.16.0.42 || return 1                # reserved
    refuse M set mt-a --ip 10.0.0.9 || return 1                   # outside
    need M network unreserve 02:00:00:00:00:42 >/dev/null || return 1
    echo "reserve/unreserve, VM MAC → VM address, conflicts refused"
}

t_global_mode() {
    need M network set --mode bridged >/dev/null || return 1
    M network show | grep -q "mode:      bridged" || { echo "mode not bridged"; return 1; }
    refuse M set mt-a --network nat || return 1                    # no per-VM mode
    need M network set --mode nat >/dev/null || return 1
    M network show | grep -q "mode:      NAT" || { echo "mode not back to NAT"; return 1; }
    echo "one mode for all VMs: bridged and back to NAT; per-VM mode refused"
}

t_account() {
    echo "s3cret-test" | M account mt-a set tester >/dev/null || return 1
    M account mt-a show | grep -q "(tester)" || { echo "not stored"; return 1; }
    echo "" | M account mt-a set tester >/dev/null 2>&1 && { echo "empty password accepted"; return 1; }
    echo "account set from stdin (never the command line)"
}

# ---------------------------------------------------------------- running guests

t_boot_clone() {
    need M start mt-a >/dev/null || return 1
    wait_agent mt-a 150 || { echo "agent did not answer"; return 1; }
    local ip; for i in $(seq 30); do ip=$(gx mt-a 'ipconfig getifaddr en0'); [ "$ip" = "$(ip_of mt-a)" ] && break; sleep 2; done
    [ "$ip" = "$(ip_of mt-a)" ] || { echo "guest has $ip, vm.yaml says $(ip_of mt-a)"; return 1; }
    for i in $(seq 20); do [ "$(gx mt-a 'scutil --get ComputerName')" = "mt-alpha" ] && break; sleep 2; done
    [ "$(gx mt-a 'scutil --get ComputerName')" = "mt-alpha" ] || { echo "computer name not applied"; return 1; }
    gx mt-a 'curl -sS -m 15 -o /dev/null -w "%{http_code}" https://www.apple.com' | grep -q 200 || { echo "no route out (NAT)"; return 1; }
    echo "lease $ip from macvm's DHCP, name mt-alpha, NAT to the outside"
}

t_two_vms_talk() {
    need M clone "$BASE" mt-n1 --snapshot "$SNAP" >/dev/null || return 1
    need M start mt-n1 >/dev/null || return 1
    wait_agent mt-n1 150 || { echo "mt-n1 agent did not answer"; return 1; }
    local a b; a=$(ip_of mt-a); b=$(ip_of mt-n1)
    for i in $(seq 30); do gx mt-n1 "ping -c 1 -t 2 $a" >/dev/null && break; sleep 2; done
    gx mt-n1 "ping -c 2 -t 4 $a" | grep -q " 0.0% packet loss" || { echo "mt-n1 cannot reach mt-a"; return 1; }
    gx mt-a "ping -c 2 -t 4 $b" | grep -q " 0.0% packet loss" || { echo "mt-a cannot reach mt-n1"; return 1; }
    echo "$a ↔ $b on the private network"
}

t_pause_resume_fast() {
    local t0 t1 t2
    t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    need M pause mt-a >/dev/null || return 1
    t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    gx mt-a true 3 && { echo "guest answered while paused"; return 1; }
    local t2a; t2a=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    need M resume mt-a >/dev/null || return 1
    gx mt-a true 10 || { echo "guest not back after resume"; return 1; }
    t2=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    printf 'pause %.0f ms, resume to agent answering %.0f ms\n' "$(echo "($t1-$t0)*1000" | bc)" "$(echo "($t2-$t2a)*1000" | bc)"
}

t_suspend_resume() {
    gx mt-a 'echo marker-$$ > /private/tmp/mt-marker; cat /private/tmp/mt-marker' > /tmp/mt-marker.expected || return 1
    local t0 t1 t2
    t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    need M suspend mt-a >/dev/null || return 1
    wait_stopped mt-a || { echo "did not stop"; return 1; }
    t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    need M start mt-a >/dev/null || return 1
    wait_agent mt-a 60 || { echo "agent did not answer after resume"; return 1; }
    t2=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    [ "$(gx mt-a 'cat /private/tmp/mt-marker')" = "$(cat /tmp/mt-marker.expected)" ] || { echo "state lost"; return 1; }
    printf 'suspend %.1f s, resume to agent answering %.1f s, memory state intact\n' "$(echo "$t1-$t0" | bc)" "$(echo "$t2-$t1" | bc)"
}

t_live_snapshot_resume() {
    gx mt-a 'echo live-$$ > /private/tmp/mt-live; cat /private/tmp/mt-live' > /tmp/mt-live.expected || return 1
    need M snapshot mt-a save live1 --live >/dev/null || return 1
    gx mt-a 'echo changed > /private/tmp/mt-live' >/dev/null
    M stop mt-a --force >/dev/null; wait_stopped mt-a || return 1
    need M start mt-a --resume live1 >/dev/null || return 1
    wait_agent mt-a 60 || { echo "agent did not answer"; return 1; }
    [ "$(gx mt-a 'cat /private/tmp/mt-live')" = "$(cat /tmp/mt-live.expected)" ] || { echo "not the snapshot's state"; return 1; }
    echo "live snapshot of a linked clone resumes with its memory"
}

t_concurrent_heads() {
    # Both clones write at once into the same base image.
    gx mt-a 'dd if=/dev/urandom of=/private/tmp/mt-io bs=1m count=200 2>/dev/null; md5 -q /private/tmp/mt-io' 180 > /tmp/mt-a.md5 &
    gx mt-n1 'dd if=/dev/urandom of=/private/tmp/mt-io bs=1m count=200 2>/dev/null; md5 -q /private/tmp/mt-io' 180 > /tmp/mt-n1.md5 &
    wait
    gx mt-a 'sync; purge 2>/dev/null; md5 -q /private/tmp/mt-io' 120 | cmp -s - /tmp/mt-a.md5 || { echo "mt-a data differs"; return 1; }
    gx mt-n1 'sync; purge 2>/dev/null; md5 -q /private/tmp/mt-io' 120 | cmp -s - /tmp/mt-n1.md5 || { echo "mt-n1 data differs"; return 1; }
    echo "200 MB each from two clones at once, read back intact"
}

t_app_survives_dropped_clients() {
    local before; before=$(app_pid)
    # Clients that hang up before the reply (timeouts, ^C) must not kill the app.
    for i in 1 2 3 4 5; do timeout 0.2 "$MACVM" exec mt-a -- sleep 3 >/dev/null 2>&1; timeout 0.1 "$MACVM" status mt-a >/dev/null 2>&1; done
    sleep 4
    [ -n "$before" ] && [ "$(app_pid)" = "$before" ] || { echo "MacVM exited (pid $before → $(app_pid))"; return 1; }
    gx mt-a true 10 || { echo "guest not reachable afterwards"; return 1; }
    echo "app pid $before kept running through 10 dropped clients"
}

t_stop_and_check() {
    local v; for v in mt-a mt-n1; do M stop "$v" >/dev/null 2>&1; done
    for v in mt-a mt-n1; do wait_stopped "$v" || { M stop "$v" --force >/dev/null; wait_stopped "$v"; }; done
    M debug qcow2 check "$VMS/$BASE/disk0.qcow2" | grep -q "^OK (0 leaked" || { echo "image check failed after running clones"; return 1; }
    echo "clones stopped; $BASE's image consistent, no leaks"
}

t_delete_reclaims_space() {
    # mt-n1 wrote 200 MB of its own; deleting it must give that back at once.
    local before after
    before=$(du -k "$VMS/$BASE/disk0.qcow2" | awk '{print $1}')
    need M delete mt-n1 >/dev/null || return 1
    after=$(du -k "$VMS/$BASE/disk0.qcow2" | awk '{print $1}')
    [ $((before - after)) -gt 150000 ] || { echo "only $(( (before - after) / 1024 )) MB given back"; return 1; }
    M debug qcow2 check "$VMS/$BASE/disk0.qcow2" | grep -q "^OK (0 leaked" || { echo "image check failed"; return 1; }
    echo "deleting a linked VM gave back $(( (before - after) / 1024 )) MB on the host"
}

t_bridged_boot() {
    need M clone "$BASE" mt-br --snapshot "$SNAP" >/dev/null || return 1
    need M network set --mode bridged >/dev/null || return 1
    need M start mt-br >/dev/null || { M network set --mode nat >/dev/null; return 1; }
    wait_agent mt-br 150 || { echo "agent did not answer"; return 1; }
    local ip; for i in $(seq 30); do ip=$(gx mt-br 'ipconfig getifaddr en0'); [ -n "$ip" ] && [[ "$ip" != 169.254.* ]] && break; sleep 2; done
    M stop mt-br --force >/dev/null; wait_stopped mt-br
    M network set --mode nat >/dev/null
    [ -n "$ip" ] && [[ "$ip" != 169.254.* ]] || { echo "no address on the bridged network"; return 1; }
    echo "bridged guest got $ip from the host network"
}

# ---------------------------------------------------------------- run

echo "macvm product tests: base $BASE, snapshot $SNAP"
pgrep -fq "Scriptable MacVM.app/Contents/MacOS/MacVM" || { "$MACVM" app open >/dev/null 2>&1 || true; sleep 4; }
for i in $(seq 30); do [ -S "$LIB/run/macvm-app.sock" ] && break; sleep 1; done
[ -S "$LIB/run/macvm-app.sock" ] || { echo "MacVM is not answering (no $LIB/run/macvm-app.sock); is it waiting on a permission prompt?"; exit 2; }
cleanup
check engine.qcow2-selftest            t_qcow2_selftest
check clone.linked                      t_clone_linked
check clone.refusals                    t_clone_refusals
check clone.snapshots                   t_clone_snapshots
check clone.clone-of-clone              t_clone_of_clone
check vm.rename                         t_rename_vm
check vm.delete-rules                   t_delete_rules
check network.config-validation         t_network_config
check network.reservations              t_reservations
check network.global-mode               t_global_mode
check vm.account                        t_account
if [ $OFFLINE -eq 0 ]; then
    check run.boot-dhcp-nat-hostname    t_boot_clone
    check run.two-vms-private-network   t_two_vms_talk
    check run.pause-resume-fast         t_pause_resume_fast
    check run.suspend-resume            t_suspend_resume
    check run.live-snapshot-resume      t_live_snapshot_resume
    check run.concurrent-clone-writes   t_concurrent_heads
    check run.app-survives-dropped-clients t_app_survives_dropped_clients
    check run.stop-image-check          t_stop_and_check
    check run.delete-reclaims-space     t_delete_reclaims_space
    [ "${BRIDGE_TEST:-0}" = 1 ] && check run.bridged-boot t_bridged_boot
fi
cleanup
echo
echo "$PASS passed, $FAIL failed"
for f in "${FAILED[@]+"${FAILED[@]}"}"; do echo "  FAIL $f"; done
[ $FAIL -eq 0 ]
