# MacVM

MacVM runs virtual machines on Apple silicon Macs with Apple's
Virtualization framework.

It is two things:

* **A general-purpose VM app.** Create a VM, install macOS, start and stop it,
  give it disks, shared folders and snapshots, and use it in a window.
* **A VM you can drive from code.** Everything the app does, and everything
  a person can do at the guest's screen and keyboard, is also available
  through a command-line tool and local sockets. This is for development
  work: build a guest unattended, run commands in it, read its screen, take
  snapshots before an experiment, and inspect it when it stops responding.

The app and the CLI are one binary. MacVM is self-contained: Swift and the
macOS SDK only. The qcow2 disk format, the NBD server that feeds disks to the
framework, the YAML library and the image downloader are implemented here.

Guests: macOS on ARM64. Linux and Windows ARM64 guests are planned.

On macOS 27, a VM can present [custom PCI devices](doc/Hardware.md) backed by external hardware providers on the Mac.

## Build

```bash
src/scripts/build.sh          # release; src/scripts/build.sh debug
```

Needs Xcode's Swift toolchain and nothing else. Nothing is built next to the
sources; every product goes into one output directory:

* `MACVM_BUILD_DIR`, if set;
* otherwise `<superproject>/build/macvm` when this checkout is a git submodule;
* otherwise `build/` in the checkout (ignored by git).

| Path | What |
|---|---|
| `<out>/Scriptable MacVM.app` | the app; the CLI is the same binary |
| `<out>/bin/macvm` | symlink to the app's `Contents/MacOS/MacVM` |
| `<out>/swiftpm/` | SwiftPM scratch |

Signing is ad-hoc; the virtualization entitlement needs no developer account.
The app icon is one of the designs in `share/icons/` (`MACVM_ICON=…svg` picks
another). The guest OS glyphs shown for base VMs (`os-linux.svg`, `os-bsd.svg`)
are vector images there too; macOS VMs use the system Apple logo.

An ad-hoc signature changes with every build, so macOS asks again whether
the rebuilt app may access the Documents folder (where the library lives).
Until someone allows it, the first launch hangs and the CLI gets no answer
from the app: look for the privacy prompt.

To install a new build, quit the running app first (`macvm app quit` once no
VM runs; the build replaces the app bundle), build, then `macvm app open`.

## The library


`~/Documents/macvm/` (or `MACVM_HOME`):

| Folder | What |
|---|---|
| `vms/<name>/` | the VM folders |
| `config/` | `network.yaml` (private network, port forwards), `cache.yaml` (disposable clones' RAM) |
| `lazy_cache/` | what running disposable clones need on disk; emptied when the app quits and at launch |
| `logs/` | `app.log`, `run.log` (`macvm run`), and per VM `logs/<name>/console.log` (serial console; earlier boots `.1`, `.2`) and `activity.log`; every file capped at 10 MB, three generations kept |
| `run/` | the app's control socket and other runtime files |
| `tmp/` | transient files; macvm's own are under `tmp/macvm/` (downloads in progress, scratch), cleared when the app launches except downloads in progress; the rest of `tmp/` is never touched |

A library of the older layout (VM folders and `network.yaml` at the top) is
moved into this one the first time macvm runs: folders are renamed in
place, nothing is copied, a name that already exists is left alone and
reported, and nothing moves while a VM is in use.

## A VM is a folder

`~/Documents/macvm/vms/<name>/`:

| File | What |
|---|---|
| `vm.yaml` | all settings: CPUs, memory, display, MAC address, shares, disk sizes, hardware model and machine identifier, snapshot list, guest account |
| `disk0.qcow2`, `disk1.qcow2` … | qcow2 v3 disks; snapshots live inside them |
| `nvram.bin` | NVRAM, written by the framework |
| `snapshots/<snap>/` | NVRAM copy, plus the saved machine state for live snapshots |
| `guest-tools/` | regenerated each boot; shared read-only with the guest as `macvm-tools` |
| `.lock`, `control.sock`, `nbd.sock` | runtime only |

A linked clone's folder holds only `vm.yaml` (with a `linked:` entry naming
its parent VM, the snapshot it runs on, and the VM whose disk files hold its
data) and `nvram.bin`: its disks are heads inside the base VM's qcow2 files.
A disposable clone has no folder and no file: it exists only in the app's
memory (see below).

`network.yaml` in the library root holds the network settings shared by all
VMs; `cache.yaml` the RAM limits of disposable clones.

`lazy_cache/` holds only what running disposable clones need on disk:
`<name>/` while one runs (NVRAM copied from its snapshot, sockets, lock,
file disks; removed when it stops), spill files (deleted as soon as they
are created) and the RAM pools' ledgers. The app deletes the whole folder
when it quits and, in case it crashed, when it launches.

macOS restore images download to `~/Downloads` (in progress in `tmp/macvm/downloads`, resumably) and are reused.

## Using it

Open `Scriptable MacVM.app` to create, install and run VMs in a window. The same from a
shell (`macvm help` lists every command; `--json` on `list`, `status` and
`snapshot list`):

```bash
M=build/bin/macvm
$M install dev                          # create "dev" and install macOS, with progress
$M start dev                            # boot it in the app
$M status dev
$M stop dev
$M pause dev; $M resume dev             # freeze / continue in memory
$M suspend dev                          # save state to disk and stop; the next start resumes
$M set dev --cpus 6 --memory 12         # VM stopped
$M set dev --display 2560x1600          # also applies to a running guest
$M set dev --ip 172.16.0.20             # its fixed address on the private network
$M disk dev add 64
$M disk dev compact                     # VM stopped: give back host space
$M share dev add src=~/src:ro           # "/Volumes/My Shared Files/src" from the next boot (or --ro; zsh: "${D}:ro")
$M snapshot dev save clean              # VM stopped: disks + NVRAM
$M snapshot dev save before --live      # VM running: memory included
$M snapshot dev restore clean
$M start dev --resume before            # continue from a live snapshot
$M clone dev dev2 --snapshot clean      # linked VM on a snapshot (dev may run)
$M clone dev tmp --snapshot clean --disposable   # disposable clone (in the app's memory; gone when it stops)
$M cache set --total 4G --per-vm 1G     # RAM for disposable clones' write caches
$M machines [--json]                    # every VM and snapshot: type, CPUs, disks, host space, state
$M rename dev2 dev-b; $M delete dev-b
$M snapshot dev rename clean base-clean
$M app quit                             # refused while VMs run (--force powers them off); app open
$M network show                         # mode, subnet, DHCP, every VM's address
$M network set --mode nat|bridged[:en0] # for all VMs
$M network set --subnet 172.16.5.0/24 --range 172.16.5.10-172.16.5.99 --lease 3600
$M network reserve aa:bb:cc:dd:ee:ff 172.16.0.50 --name printer
$M network forward add dev 445 --host-port 1445 --note smb   # host 127.0.0.1:1445 → dev:445
$M network forward add dev 5000-5010 --bind 0.0.0.0 --udp
$M network forward list | remove 1445
$M disk dev attach ~/disks/d0.img --name d0   # a raw image file (mkfile -n 2g ...) macvm does not own
$M disk dev detach d0                      # by label, path or URL; the image stays
$M disk dev add-file 8G --name zpool0      # a sparse image macvm owns, guest serial "zpool0"
$M disk dev add-ram 2G --name zil          # a disk in memory, emptied at every stop
$M disk dev list; $M disk dev remove zpool0
echo "$PASSWORD" | $M account dev set admin   # guest account macvm logs in with
```

The app's sidebar has three roots sharing one detail pane: **Hardware**,
**Network** and **Virtual Machines**. Selecting Virtual Machines shows a
sortable table of every VM and snapshot (type, CPUs, disks, host space,
state); double-click opens one. Below it is a tree: each VM
holds its snapshots, and each snapshot holds the linked and disposable
clones made from it.
Runs of three or more snapshots fold into one node. A VM node starts as a
VM; a snapshot node offers Create VM. Both can be renamed and deleted. A
VM's activity log is on its page and in its own window (Window › Activity
Log).

Snapshots are MacVM's own (qcow2 internal snapshots, an NVRAM copy and, for
live ones, the saved machine state); no host filesystem feature is used.

A linked clone is a separate machine on a snapshot: a new machine identifier
(so a new serial number and platform UUID in the guest), a new MAC address
and its own private address, and its guest's computer name is set to the
clone's name (or `--hostname`) once its agent answers at the first boot. It
has no disk copy: its disks are heads inside the base VM's qcow2 files that
share every cluster it has not changed, and its snapshots are stored there
too. A VM with linked clones cannot be deleted or moved while they exist;
deleting a linked VM gives its data back. A live snapshot's memory state
belongs to the source's hardware identity, so a linked VM boots afresh.

A disposable clone is made the same way (Create VM › Disposable clone, or
`clone --disposable`, which needs the app running) and is a machine of its
own in the same sense, but it exists only in the app's memory and writes no
disk file. It is shown like any VM (flame icon) until it stops — by a guest
shutdown, `macvm stop`, a power-off or the app quitting — and then it is
gone; a VM to keep is a linked clone. It reads its snapshot's clusters (read-only, no
lock: they never change while the snapshot exists) and keeps the guest's
writes in a block cache: in RAM up to its share (most recently and often
used blocks first), the rest in a temporary file in `lazy_cache/`, created
only when needed and unlinked at once, so it disappears even if macvm
crashes. When it stops, everything it wrote is dropped and its RAM share
goes back to the pool. A reboot inside the guest keeps the data. The RAM pool (default 4 GB for all disposable clones together,
at most 1 GB each; Hardware page or `cache set`) is shared by every macvm
process; a clone started when it is used up runs on the file alone.
While a disposable clone exists it counts as a reference on its snapshot
and base (held in the app's memory): they cannot be deleted, replaced,
renamed or compacted. It cannot itself be snapshotted, suspended or given
qcow2 disks.

### Extra disks

For testing storage software against real block devices, a VM can get
disks that macvm makes and owns (VM stopped; next start), besides its qcow2
disks and attached image files / NBD disks:

* **file** (`disk add-file SIZE`): a sparse raw image in the VM folder
  (`extra-disks/LABEL.img`), attached directly. `disk remove` or deleting the
  VM deletes it. A disposable clone's file is created empty in
  `lazy_cache/<name>/` when it starts and deleted when it stops (or, after a
  crash, when the app launches).
  A file disk is refused if, once full, it could leave less than 20 GB free
  on the host volume (counting the VM's other file disks; `cache set
  --min-free`).
* **ram** (`disk add-ram SIZE`): served from memory by the VM's own NBD
  server; memory is taken as the guest writes, trim gives it back, and the
  contents are lost at every stop (a reboot inside the guest keeps them).
  A VM reserves the full size of its RAM disks when it starts and is refused
  if all RAM disks together would exceed the limit (default a quarter of the
  host's memory, at most half; Hardware page or `cache set --ram-disks`). A VM with RAM disks
  cannot be suspended or live-snapshotted.
The guest sees them after the VM's own disks and attached disks, in the
order added (then a Linux guest's seed), each with its label as serial
number: on Linux, `/dev/disk/by-id/virtio-LABEL`. Labels are 1–20 letters,
digits, `.`, `_` or `-`. Clones do not inherit them, and snapshots do not
include file disks.

### Attached images

`disk attach PATH|URL [--ro] [--name LABEL]` gives a VM (stopped) a disk
macvm does not own: a raw image file on the host, attached directly, or a
disk of an external NBD server. The guest sees it after the VM's own disks
and before the extra disks, with LABEL (default `img1`, `nbd1`, …) as serial.
`disk detach LABEL|PATH|URL` removes it. macvm never creates, changes or
deletes an attached image: not when the VM stops, not when it is deleted,
not when the app quits; only the attachment goes.

* Disposable clones take them too (before they start, through the app):
  the attachment is kept only in the app's memory and is gone with the
  clone. This is how one set of image files moves between guests, e.g. a
  Linux clone makes ZFS pools on them, stops, and a macOS clone imports them.
* An image must be a regular file (symbolic links are resolved), a non-zero
  multiple of 512 bytes, and outside every VM folder and `lazy_cache`.
* While a VM runs, an image it uses read-write cannot be used by another
  running VM, and one it uses read-only can be shared read-only only; the
  second start is refused, naming the VM that has it.
* Virtualization cannot add a disk to a running VM: attach and detach need
  the VM stopped.

### Network

One setting for all VMs: **NAT** or **Bridged** (`network set --mode`).

With NAT, every VM is on macvm's private network (default `172.16.0.0/24`;
any RFC 1918 range can be set). The host is `.1`: it is the DHCP server, the
router (NAT to the outside) and the DNS server. macvm's own DHCP server gives
each VM a fixed address from the range, kept in its `vm.yaml`; reservations
pin addresses for other MAC addresses, and unknown devices get free
addresses from the range. VMs reach each other and the outside; nothing
outside can reach them, except through port forwards.

Port forwards relay ports of the host to ports of a VM (single ports or
ranges, TCP or UDP), for this Mac only (127.0.0.1) or for other machines too
(0.0.0.0). The target is a VM name or a host name, looked up at each
connection, so a changed address is followed. They are set in the Network
page or with `network forward`, kept in `network.yaml`, and applied at once
by the process running the VMs.

One process owns the private network (normally the app). A `macvm run`
started while another process has it runs that VM on the framework's own
NAT instead (its own DHCP: no fixed address, no port forwards).

With Bridged, every VM is on the chosen host interface's network. That needs
Apple's `com.apple.vm.networking` entitlement in the build.

AI agents: [doc/ai/skill-scriptable-macvm.md](doc/ai/skill-scriptable-macvm.md) explains how to use macvm for testing.


`macvm run` runs a VM in its own process and only when the app is not running; while the app runs, VMs are started in it (`macvm start`), and only one app instance runs at a time. Stopping a `macvm run` process: Ctrl-C (SIGINT) asks the guest to shut down, a second Ctrl-C powers it off; SIGTERM or SIGHUP power it off at once and exit cleanly (a sudden power loss for the guest, no crash on the host). Never use `kill -9` on it: that also kills the framework's VM process.

## The development interface

### Run commands and move files

A small agent in the guest (a root LaunchDaemon on a virtio socket; no network
or SSH involved) runs commands and streams their output and exit status.
Install it once in the guest:
`sudo "/Volumes/My Shared Files/macvm-tools/install-agent.sh"`.

```bash
$M exec dev -- sw_vers                  # as root
$M exec dev --user me -- whoami         # inside that user's login session
$M push dev file /tmp/file;  $M pull dev /tmp/file copy
$M mount dev ~/build --as build --ro    # share a host folder with a running guest
```

### Screen, keyboard and mouse

```bash
$M screenshot dev -o screen.png
$M ocr dev                              # the screen's text with pixel coordinates
$M key dev cmd+space;  $M type dev 'hello';  $M click dev 400 300
```

`macvm do NAME [--ocr] [--shot F --scale S] -- 'step; step; …'` runs a whole
sequence inside the VM's process in one round trip:

| Step | Meaning |
|---|---|
| `click X Y [right\|double]` | screenshot-pixel coordinates |
| `click "Label" [N]` | find the label on screen (text recognition) and click it |
| `click? "Label" [MAX]` | click the label if it shows up within MAX seconds (default 1.5); otherwise carry on. For dialogs that may or may not appear |
| `waittext "Label" [MAX]` | wait until the label appears |
| `unlock` | wake the display and, if the lock screen is showing, log the guest account in |
| `settle [MAX]` | wait until the screen stops changing |
| `type TEXT`, `key CHORD…` | US layout; real modifier keys |
| `secret password\|user` | type the guest account's password or name from `vm.yaml` without printing it |
| `wait SEC`, `move`, `drag`, `scroll` | |

`--ocr` returns the resulting screen's text, so a script can read a screen
without looking at an image. `macvm account NAME generate` creates a test
admin account whose password stays in `vm.yaml`.

### Debug mode

`macvm start` from the CLI starts the VM in debug mode: its window shows the
guest live, but the guest ignores the person's keyboard and mouse and the
app's controls are view-only, so a running script is not disturbed. Injected
events still reach the guest. `macvm debug-mode NAME on|off` toggles it.

"Take Control" (in the window's banner or the VM's page) gives the person the
keyboard, mouse and controls without ending debug mode: automation keeps
running alongside. "Release Control" hands it back and the guest is view-only
again; `macvm debug-mode NAME on` also takes control back.

### Focus

Windows opened by automation (`macvm start`, `show`, `app open`, a VM that
starts by itself, an installer) never take the keyboard focus and never come
in front of the app the person is using: with Scriptable MacVM in the
background they open behind other windows (screenshots and OCR still work).
Only a click in the app itself (Start, Show Window, the Dock) brings it
forward.

### Inspecting a guest that has stopped responding

These work from outside or from inside the agent's own process, so they do
not depend on the guest being able to start a program or use its disk:

```bash
$M screenshot dev -o screen.png         # taken on the host
$M stackshot dev -o threads.kcdata      # kernel and user stacks of every thread
$M ioreg dev IOMedia                    # IORegistry properties of a class, as a plist
$M console dev --follow                 # serial console
$M stop dev --force                     # power off; then restore a snapshot
```

### Driver development in a guest

A guest can load ad-hoc-signed system extensions, so a driver can be tried
without registering a device in a developer account:

1. `macvm start NAME --recovery`, then Utilities → Terminal → `csrutil disable`, and restart.
2. `macvm exec NAME -- "/Volumes/My Shared Files/macvm-tools/enable-driver-dev.sh"`,
   then `macvm exec NAME --user USER -- systemextensionsctl developer on`, and restart.
3. Sign the driver and its app ad-hoc with their entitlements, share the build
   folder, install and activate; approve the extension once in System Settings.

Do this only in a guest: it relaxes the system's code-signing checks.

### Control model

* **App socket** (`<library>/.macvm-app.sock`): library-level commands. The CLI
  uses it whenever the app is running; `start` and `install` launch the app first.
* **Per-VM socket** (`<vm>/control.sock`): status, stop, pause, resume, suspend, live snapshot,
  screenshot, input, scripts, mount, exec. Every action appears in the VM's
  Activity log in the app.
* **Guest agent**: virtio-vsock port 7219.

All three speak newline-delimited JSON, one request per connection
(`src/core/AppProtocol.swift`, `src/core/ControlServer.swift`,
`src/wire`).

## Design notes

* The Virtualization framework boots raw images, host block devices or NBD.
  MacVM serves its qcow2 disks through a private Unix-socket NBD server that
  runs as threads in the VM's own process.
* qcow2 engine (`src/core/QCOW2.swift`): v2/v3, 16-bit refcounts,
  copy-on-write, discard/zero, internal snapshots, consistency check, in-place
  compaction (zero clusters freed, free clusters punched out, tail truncated;
  snapshots kept). Metadata
  is written through, so a crash can only leak clusters. Not supported:
  backing files, encryption, compressed clusters.
* Input is delivered to the VM view as key and mouse events with explicit
  modifier flags.
* Screenshots capture the app's own window (no Screen Recording permission);
  text recognition uses the Vision framework.
* Disk snapshots need the VM stopped; a live snapshot pauses, saves and resumes.
* Suspend saves the machine state in `<vm>/suspended/` with the shares it ran
  with; until it is resumed or discarded, changes that would break the restore
  (hardware, disks, snapshot restore) are refused.

## Tests

```bash
swift test --scratch-path <out>/swiftpm          # YAML library, disposable clones' block cache
$M debug qcow2 selftest /tmp/q --rounds 600      # random I/O and snapshots against a shadow copy
$M debug qcow2 check FILE
MACVM=$M BASE=dev SNAP=clean src/tests/product/macvm-tests.sh [--offline]
MACVM=$M BASE=lin-copy SNAP=clean [RO_BASE=lin] src/tests/product/disposable-tests.sh   # app running
MACVM=$M DBASE=lin LBASE=lin-copy SNAP=clean src/tests/product/extra-disks.sh            # app running
MACVM=$M BASE=lin SNAP=clean src/tests/product/focus-tests.sh
```

`src/tests/product/macvm-tests.sh` tests the product through the CLI: linked
clones (and clones of clones), rename, delete rules, snapshot rename and
delete, network settings, reservations and the global mode, guest accounts;
and, booting linked clones of `BASE`: DHCP, NAT and computer name, two VMs on
the private network, pause/resume and suspend/resume timing, live snapshots,
concurrent writes into the shared image, and the image check afterwards.
Both product scripts below drive the running app (`macvm start/stop`).
`src/tests/product/extra-disks.sh` runs disposable and linked clones with file
and RAM disks: guest order and serials, data patterns, a guest reboot, what
is kept or emptied at stop, deletion of image files (stop, power-off,
`disk remove`, VM delete), the RAM-disk limit, refusals and share parsing;
and attached images: attach to a defined disposable clone, data kept in the
image after its stop and seen by a second clone, one read-write user at a
time, refused places, the image kept through VM delete and app quit.
`src/tests/product/disposable-tests.sh` checks that disposable clones exist only
in memory (no file at creation; gone, with nothing left, after a stop or a
power-off; gone and `lazy_cache` deleted when the app quits; crash leftovers
removed at launch; the CLI refuses to make one without the app), that the
base stays byte-identical, the snapshot/base protections, spill and RAM
accounting with several clones, and a guest reboot.

`src/tests/product/focus-tests.sh` checks that `app open`, `start`, `show`
and screenshots leave the frontmost app in front, with no macvm window above
it.
