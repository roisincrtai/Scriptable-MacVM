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

## Build

```bash
./build.sh            # release; ./build.sh debug
```

Needs Xcode's Swift toolchain and nothing else. Nothing is built next to the
sources; every product goes into one output directory:

* `MACVM_BUILD_DIR`, if set;
* otherwise `<superproject>/build/macvm` when this checkout is a git submodule;
* otherwise `./build` (ignored by git).

| Path | What |
|---|---|
| `<out>/MacVM.app` | the app; the CLI is the same binary |
| `<out>/bin/macvm` | symlink to `MacVM.app/Contents/MacOS/MacVM` |
| `<out>/swiftpm/` | SwiftPM scratch |

Signing is ad-hoc; the virtualization entitlement needs no developer account.
The app icon is one of the designs in `share/icon/` (`MACVM_ICON=…svg` picks
another).

## A VM is a folder

`~/Documents/macvm/<name>/` (library root: `MACVM_HOME`):

| File | What |
|---|---|
| `vm.yaml` | all settings: CPUs, memory, display, MAC address, shares, disk sizes, hardware model and machine identifier, snapshot list, guest account |
| `disk0.qcow2`, `disk1.qcow2` … | qcow2 v3 disks; snapshots live inside them |
| `nvram.bin` | NVRAM, written by the framework |
| `snapshots/<snap>/` | NVRAM copy, plus the saved machine state for live snapshots |
| `guest-tools/` | regenerated each boot; shared read-only with the guest as `macvm-tools` |
| `console.log` | serial console capture |
| `.lock`, `control.sock`, `nbd.sock` | runtime only |

macOS restore images download to `~/Downloads`, resumably, and are reused.

## Using it

Open `MacVM.app` to create, install and run VMs in a window. The same from a
shell (`macvm help` lists every command; `--json` on `list`, `status` and
`snapshot list`):

```bash
M=build/bin/macvm
$M install dev                          # create "dev" and install macOS, with progress
$M start dev                            # boot it in the app
$M status dev
$M stop dev
$M set dev --cpus 6 --memory 12         # VM stopped
$M disk dev add 64
$M share dev add src=~/src:ro           # "/Volumes/My Shared Files/src" from the next boot
$M snapshot dev save clean              # VM stopped: disks + NVRAM
$M snapshot dev save before --live      # VM running: memory included
$M snapshot dev restore clean
$M start dev --resume before            # continue from a live snapshot
```

Snapshots are MacVM's own (qcow2 internal snapshots, an NVRAM copy and, for
live ones, the saved machine state); no host filesystem feature is used.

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
events still reach the guest. `macvm debug-mode NAME on|off` toggles it; the
banner's "Take Control" button ends it from the window.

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
* **Per-VM socket** (`<vm>/control.sock`): status, stop, live snapshot,
  screenshot, input, scripts, mount, exec. Every action appears in the VM's
  Activity log in the app.
* **Guest agent**: virtio-vsock port 7219.

All three speak newline-delimited JSON, one request per connection
(`Sources/macvm/Core/AppProtocol.swift`, `Sources/macvm/Core/ControlServer.swift`,
`Sources/MacVMWire`).

## Design notes

* The Virtualization framework boots raw images, host block devices or NBD.
  MacVM serves its qcow2 disks through a private Unix-socket NBD server that
  runs as threads in the VM's own process.
* qcow2 engine (`Sources/macvm/Core/QCOW2.swift`): v2/v3, 16-bit refcounts,
  copy-on-write, discard/zero, internal snapshots, consistency check. Metadata
  is written through, so a crash can only leak clusters. Not supported:
  backing files, encryption, compressed clusters.
* Input is delivered to the VM view as key and mouse events with explicit
  modifier flags.
* Screenshots capture the app's own window (no Screen Recording permission);
  text recognition uses the Vision framework.
* Disk snapshots need the VM stopped; a live snapshot pauses, saves and resumes.

## Tests

```bash
swift test --scratch-path build/swiftpm          # YAML library
$M debug qcow2 selftest /tmp/q --rounds 600      # random I/O and snapshots against a shadow copy
$M debug qcow2 check FILE
```
