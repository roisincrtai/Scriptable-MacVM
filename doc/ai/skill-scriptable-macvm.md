---
name: scriptable-macvm
description: Run, drive and test macOS guests with Scriptable MacVM (the `macvm` CLI) — create VMs from a clean base, linked clones, snapshots, guest commands, GUI automation by on-screen labels, the private NAT network, app install tests and DriverKit driver tests. Use whenever a task needs a macOS virtual machine.
---

# Scriptable MacVM — how an AI agent uses it

Scriptable MacVM runs macOS guests on Apple silicon with Virtualization.framework
and exposes everything a person can do in its window through one CLI, `macvm`.
Use it to test macOS software in machines you can reset: install an app like a
user would, drive its UI, run commands as root, load a DriverKit driver, take
snapshots and throw machines away.

Everything below is a `macvm` command. Get the authoritative syntax with
`macvm help`; this guide explains how to combine the commands.

## 1. Setup

- Build: `src/scripts/build.sh` in the macvm checkout (or the project's `run_build.sh`).
  It produces `Scriptable MacVM.app` and the CLI symlink `bin/macvm` in the
  build folder. Use the CLI by its full path, e.g. `M=build/macvm/bin/macvm`.
- The app owns running VMs. Most commands talk to it; it is launched if needed.
  Check it answers: `$M list`.
- VMs live in `~/Documents/macvm/vms/<NAME>/` (library: `$MACVM_HOME`). Network settings
  for all VMs: `~/Documents/macvm/config/network.yaml`. Also `run/` (app socket),
  `logs/`, `tmp/` and `lazy_cache/` in the library.
- After a rebuild, macOS may ask the person to let the app access Documents.
  If `$M list` hangs or the CLI says the app's socket did not appear, a
  permission prompt is waiting: ask the person to click Allow. Do not click
  macOS permission prompts on the host yourself.

## 2. Concepts you need

- **VM tree.** A standalone VM (usually `base`) holds snapshots. A **linked
  clone** runs on one of those snapshots: its folder has only `vm.yaml` and
  `nvram.bin`; its disk lives inside the base's qcow2 file and shares every
  cluster it has not changed. Creating one takes about two seconds.
- **Disposable clone** (`$M clone base tmp --snapshot clean --disposable`, app
  running): like a linked clone, but it exists only in the app's memory and
  writes no disk file; its writes stay in a RAM/temp-file cache. When it stops
  (or the app quits) it is gone — nothing to clean up. Make one per test run.
  It cannot be snapshotted or suspended.
- **Extra disks for storage tests** (VM stopped): `$M disk VM add-file 8G --name d0`
  (sparse image macvm owns) or `$M disk VM add-ram 2G --name r0` (in memory,
  emptied at every stop). The guest sees them after its own disks, in order,
  with the label as serial (Linux: `/dev/disk/by-id/virtio-d0`). A disposable
  clone's file disks exist only while it runs.
- **Attached images** (`$M disk VM attach PATH [--ro] [--name LABEL]`, VM
  stopped): a raw image file macvm does not own and never deletes. Works for
  disposable clones too (recorded in the app's memory), so one set of image
  files can go from one guest to the next: see section 7.
- **Focus:** VMs started from the CLI open their windows behind the person's
  current app and never take focus; screenshots and OCR still work.
- **A clone is a separate machine:** new machine identifier (serial number,
  platform UUID), new MAC, its own private IP, its own computer name.
- **A clone boots afresh** (the base's live memory state belongs to the base's
  hardware identity), so it arrives at the login screen: log it in with
  `do … unlock` (section 4).
- **At most two VMs can run at once** (Virtualization.framework limit). Stop one
  before starting a third, including the base.
- **Debug mode.** VMs started from the CLI start in debug mode: the person sees
  the guest but their keyboard and mouse do not reach it, so your automation is
  not disturbed. They can Take Control (debug mode stays on) and Release
  Control. `$M debug-mode NAME on` takes control back for automation.
- **The guest agent** (`com.cetuslab.macvm.guest-agent`, a root LaunchDaemon in
  the guest) runs your commands over vsock. It works at the login screen too.
- **Guest account.** Each VM's `vm.yaml` holds the guest account macvm logs in
  with. Its password is never printed: use the `secret password` step or
  `type NAME --account-password`; never read it into your context and never
  `type` it as text yourself.

## 3. The standard workflow: clean base → two test VMs

```bash
M=build/macvm/bin/macvm
$M snapshot base list                        # a clean snapshot, e.g. "clean"
$M clone base target-vm --snapshot clean --hostname cetus-target
$M clone base initiator-vm --snapshot clean --hostname cetus-initiator
$M start target-vm; $M start initiator-vm
# wait for the agent (it answers once macOS is up)
for v in target-vm initiator-vm; do
  for i in $(seq 150); do timeout 10 $M exec $v -- true >/dev/null 2>&1 && break; sleep 1; done
done
# log in (clones boot to the login screen); check a console session exists
for v in target-vm initiator-vm; do
  for t in 1 2 3; do
    timeout 90 $M do $v -- 'unlock; wait 8' >/dev/null
    [ "$($M exec $v -- sh -c 'who | grep -c console')" -gt 0 ] && break
  done
done
$M network show                              # each VM's fixed private address
```

Throw them away when done: `$M stop NAME --force`, wait for `stopped` in
`$M list`, then `$M delete NAME` (a linked clone's data goes back to the base
and the host space is reclaimed at once).

### Keeping the base clean

A test is only meaningful on a machine without the software under test. A
"clean base" has none of it: no apps, no system extensions, no data. When you
clean a base, check all of these — removing the `.app` is not enough:

| Trace | Where |
|---|---|
| Apps | `/Applications/<App>.app` |
| System extensions / drivers | `systemextensionsctl list`; reset needs a GUI admin prompt (section 7) |
| App data | `~/Library/Containers/<bundle id>`, `~/Library/Group Containers/…`, `~/Library/Application Scripts/<bundle id>` |
| Caches | `/private/var/folders/*/*/C/<bundle id>` |
| Dock | pinned and **recent** apps in `com.apple.dock` (`defaults export com.apple.dock -`) |
| Recents, Spotlight | `~/Library/Application Support/com.apple.sharedfilelist/…RecentApplications.sfl4`, `~/Library/Preferences/com.apple.corespotlightui.plist` |
| Old temp files | `/private/tmp`, `/private/var/dirs_cleaner` |
| Keychain items | `security find-generic-password -s <service>` |

Verify with a search over the whole disk by name *and* the user's settings by
content, then **look at the screen** (`$M screenshot`) — the Dock shows
leftovers a file search misses:

```bash
$M exec base -- sh -c 'find / -xdev \( -path /System -o -path "/Volumes/*" -o -path /dev \) -prune -o -iname "*yourapp*" -print'
$M exec base --user macvm -- sh -c 'cd ~/Library && grep -rlai "yourapp" Preferences "Application Support/com.apple.sharedfilelist"'
```

Then shut the base down (`$M stop base`), save the snapshot
(`$M snapshot base save clean`), and make clones from it. The guest has no
Python or developer tools; calling `python3` opens an install dialog — use
`sh`, `defaults`, `plutil` and `/usr/libexec/PlistBuddy` instead.

## 4. Driving the guest

### Commands and files

```bash
$M exec VM -- sw_vers                         # root; prints output, returns its status
$M exec VM --user macvm -- open -a Safari     # as the logged-in user (GUI apps need this)
$M exec VM --timeout 600 -- long-command
$M sh VM 'pgrep -fl MyApp; ls /Applications'
$M push VM ./file /private/tmp/file          # ≤ 48 MB
$M pull VM /private/tmp/out.log ./out.log
$M mount VM ./build --as build --ro          # live share: "/Volumes/My Shared Files/build"
```

For large files use a shared folder (`mount`, or `share NAME add N=PATH` for
every boot). Start long-running guest processes detached so they outlive the
agent call: `$M exec VM --user macvm -- sh -c '(cmd > /tmp/log 2>&1 < /dev/null &)'`.

### The screen: OCR and `do` scripts

- `$M ocr VM` prints every text on screen with its centre in screenshot pixels.
- `$M screenshot VM -o shot.png` — look at it whenever a step's result is not
  certain. OCR misses small or red text; screenshots do not.
- `$M do VM -- 'STEP; STEP; …'` runs a whole sequence in one round trip:

| Step | Effect |
|---|---|
| `click "Label"` / `click "Label" 2` | click the (2nd) text matching Label |
| `click X Y` / `click X Y right` / `double` | click at pixels |
| `click? "Label" 2` | click it if it appears within 2 s, else continue (dismiss optional dialogs) |
| `waittext "Label" 10` | wait up to 10 s for a text |
| `type TEXT` / `key cmd+a` / `key return` | keyboard (US layout) |
| `secret password` / `secret user` | type the guest account's password / name (never shown) |
| `unlock` | wake the display and log in at the login/lock screen |
| `wait 2` / `settle 3` | pause / wait until the screen stops changing |
| `move X Y`, `drag …`, `scroll DY` | pointer |

Add `--ocr` to get the resulting screen's text back in the same call.

Practical rules:
- Click by label, not by coordinates, when the label is unique. When a label is
  ambiguous (a toolbar button and a sheet button with the same name), click the
  lowest match or use coordinates from a fresh `ocr`.
- A field next to a label: take the label's position from `ocr` and click at an
  offset. A disclosure arrow sits in a fixed column of an outline; click by row.
- UIs update a moment after input: when checking for a message, look again for
  a few seconds instead of once.
- System alerts ("disk not readable", notifications) can cover controls: clear
  them with `click? "Ignore"` and similar before acting.
- If `unlock` reports "not locked" but nobody is logged in (`who` shows no
  console), the password field may hold stray text: click it, `key cmd+a`,
  `key delete`, then `unlock` again.

## 5. Snapshots, pause and suspend

```bash
$M snapshot VM save before-change --live      # running VM: memory + disks
$M start VM --resume before-change            # continue from that moment (VM stopped first)
$M snapshot VM save clean                     # stopped VM: disks + NVRAM
$M snapshot VM restore clean                  # roll disks back (VM stopped)
$M snapshot VM rename OLD NEW; $M snapshot VM delete OLD   # delete gives host space back
$M pause VM; $M resume VM                     # ~30 ms / ~50 ms
$M suspend VM; $M start VM                    # save state to disk; start resumes (~3 s)
```

A linked clone can have its own snapshots and its own clones.

## 6. Network

- One mode for all VMs: `network set --mode nat` (default) or
  `--mode bridged[:en0]` (bridged needs Apple's `com.apple.vm.networking`
  entitlement in the build).
- NAT: a private network, default `172.16.0.0/24`. The host is `.1` — DHCP
  server, router and DNS. Each VM keeps a fixed address (`$M network show`,
  `$M ip VM`, `$M set VM --ip 172.16.0.50`). VMs reach each other and the
  internet; nothing outside reaches them.
- Reservations for other devices: `network reserve MAC IP [--name N]`.
- Test client/server software across two VMs over these addresses, not over
  127.0.0.1 inside one VM.

## 7. Recipes

### Install an app as a user would (release test)

```bash
cp MyApp.zip SHARED_DIR/                       # a folder shared into the VM
$M exec VM --user macvm -- sh -c 'Z=~/Downloads/MyApp.zip; cp "/Volumes/My Shared Files/xfer/MyApp.zip" "$Z"; xattr -w com.apple.quarantine "0083;$(printf %x $(date +%s));Safari;" "$Z"'
$M exec VM --user macvm -- open -a "Archive Utility" /Users/macvm/Downloads/MyApp.zip
$M exec VM --user macvm -- mv "/Users/macvm/Downloads/MyApp.app" /Applications/
$M exec VM --user macvm -- spctl -a -vv /Applications/MyApp.app   # expect: accepted, Notarized Developer ID
$M exec VM --user macvm -- open /Applications/MyApp.app
$M do VM -- 'click "Open"; wait 5'             # Gatekeeper's first-open prompt
```

The quarantine attribute makes Gatekeeper treat it as downloaded. The
first-open prompt ("Apple checked it for malicious software…") confirms the
notarization. An app moved by `mv` instead of Finder runs translocated; that is
expected.

### Test a DriverKit driver

- The base must have SIP disabled and driver development enabled (Recovery →
  `csrutil disable`; then `sudo "/Volumes/My Shared Files/macvm-tools/enable-driver-dev.sh"`).
- Ad-hoc sign the driver and app with their entitlements; copy the app to
  `/Applications`; launch it so it requests activation.
- A **higher CFBundleVersion with the same bundle ID** replaces an approved
  driver without a new approval. The old instance may linger "terminating for
  upgrade" while clients hold it: kill the old driver process to finish.
- A **new bundle ID** needs approval in System Settings → General → Login
  Items & Extensions → Driver Extensions; the admin prompt is answered with the
  `secret password` step.
- Commands that need an admin prompt (`systemextensionsctl reset`) do not work
  through `exec`; run them in Terminal in the guest's GUI:
  `$M exec VM --user macvm -- open -a Terminal`, then
  `$M do VM -- 'type systemextensionsctl reset; key return; wait 4'`, then
  `$M do VM -- 'click 960 572; secret password; key return; wait 6'`
  (click the password field from a fresh `ocr`).
- Look at the driver: `systemextensionsctl list`, `$M ioreg VM ClassName`,
  `log show --last 5m --predicate 'eventMessage CONTAINS "YourDriver"'` in the guest.

### Linux guests

```bash
$M import linux-base ~/Downloads/noble-server-cloudimg-arm64.img --disk 32 --memory 4
$M start linux-base            # cloud-init: account, autologin on tty1, DHCP, shares, agent
$M exec linux-base -- uname -a # the Linux guest agent (src/guest-agent/linux), same protocol
$M snapshot linux-base save clean; $M clone linux-base test1 --snapshot clean
```

An imported image (qcow2, including compressed clusters, or raw) boots with
UEFI on the generic platform. Its read-only seed disk (`cidata.iso`) sets up
the guest account from vm.yaml with passwordless sudo, autologin on the
console, DHCP on any Ethernet interface (so clones keep working), the macvm
shares at `/mnt/macvm`, and the guest agent as a systemd service on vsock.
Drive the console like a person: `type`, `key`, `ocr`, `screenshot`.

**FreeBSD** (`--os freebsd`): same generic platform and seed format. FreeBSD
has no stock virtio-vsock, so its agent (`src/guest-agent/freebsd`: the same
Python agent plus an rc.d service) listens on TCP port 7219 and accepts only
the host (the private network's gateway); macvm connects to the guest's
address. The seed installs `python3` with `pkg`. Booting stock FreeBSD on
Virtualization.framework is experimental; this path has not been exercised on
a FreeBSD guest yet.

### Give a guest a disk from an NBD server

```bash
$M disk VM attach nbd://127.0.0.1:10809/EXPORT      # VM stopped; [--ro] for read-only
$M disk VM attach nbd://172.16.0.13:10809/EXPORT    # served by another guest
$M disk VM list                                     # qcow2 disks, then NBD disks
$M disk VM detach nbd://127.0.0.1:10809/EXPORT
```

The disk shows up at the next boot as an extra virtio disk after the VM's own
disks. Virtualization.framework's NBD client runs on the host, so the URL is
seen from the host: `127.0.0.1` for a server on the Mac, or another guest's
NAT address. `nbd+unix:///EXPORT?socket=PATH` works too. The server must be
running before the VM boots.

### Move a disk set between guests (e.g. ZFS pools from Linux to macOS)

```bash
D=~/Documents/macvm/work/compat-disks/set1; mkdir -p "$D"
for i in 0 1 2; do mkfile -n 1g "$D/d$i.img"; done   # outside VM folders and lazy_cache
$M clone linux-base lx --snapshot clean --disposable
for i in 0 1 2; do $M disk lx attach "$D/d$i.img" --name d$i; done   # before the start
$M start lx                     # Linux: /dev/disk/by-id/virtio-d0 …
# … create the pools, export them …
$M stop lx                      # lx is gone; the image files stay
$M clone base mac --snapshot clean --disposable
for i in 0 1 2; do $M disk mac attach "$D/d$i.img" --name d$i; done
$M start mac
```

An image is used read-write by one running VM at a time (a second start is
refused); attach and detach need the VM stopped. Delete the image files
yourself when done: macvm never does.

### A guest that stopped responding

`$M stackshot VM -o hang.kcdata` and `$M ioreg VM CLASS` work even when the
guest cannot start programs; `$M console VM` shows the serial log
(`~/Documents/macvm/logs/VM/console.log`; the app's own log is `logs/app.log`).

## 8. Rules

- Never print, log or type the guest password as text; use `secret password`
  or `--account-password`.
- Never click permission or approval prompts on the **host** (they belong to the
  person); prompts inside a test VM are part of the test.
- Delete only what you can name: pass literal paths to `rm`, never variables
  that might be empty.
- Before deleting or recreating VMs or snapshots someone else may use, check
  `$M list` and `$M snapshot NAME list`; if the person is working in the app,
  coordinate instead of racing them.
- Keep at most two VMs running.
- Verify with your own eyes: after a change in a guest's UI, take a screenshot.

## 9. Testing macvm itself

```bash
MACVM=$M BASE=base SNAP=clean src/tests/product/macvm-tests.sh [--offline]
$M debug qcow2 selftest /tmp/q --rounds 600 --seed 1
```

The product tests create linked clones named `mt-*`, boot them, and delete
them again; the base itself is never changed.
