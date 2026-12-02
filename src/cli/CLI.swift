import AppKit
import Foundation
import MacVMBlockCache
import MacVMWire
import Virtualization

/// Command-line front end — the same binary as MacVM.app.  Launched with a
/// command it runs here; launched without one it opens the app.
///
/// Library commands go through the running app (so its window shows what
/// happens); `start` and `install` launch the app if needed.  Commands for a
/// running guest talk to that VM's own control socket.  With no app running,
/// offline commands work directly on the VM folder.
enum CLI {
    static let usage = """
    usage: macvm <command> …          (no command: open Scriptable MacVM)

    VMs are folders in $MACVM_HOME or ~/Documents/macvm/<NAME>/ with disk<N>.qcow2.

    VMs
      list [--json]                          all VMs, state, install progress
      import NAME IMAGE [--os linux|freebsd] [--cpus N] [--memory GB] [--disk GB]
                                             create a Linux VM from a cloud image (qcow2, including
                                             compressed clusters, or raw); cloud-init sets up the
                                             guest account, DHCP, shares at /mnt/macvm and the guest
                                             agent on first boot
      install NAME [--cpus N] [--memory GB] [--disk GB] [--ipsw FILE] [--force] [--no-wait]
                                             create NAME and install macOS in the app
                                             (restore image downloads to ~/Downloads)
      start NAME [--recovery] [--resume SNAP] [--no-debug]
                                             boot NAME in the app; its window shows the guest.
                                             Starts in debug mode: you see everything, but the
                                             guest and the app's controls are view-only
      clone NAME NEW --snapshot SNAP [--hostname H] [--disposable]
                                             linked clone NEW running on NAME's snapshot SNAP (NAME
                                             may be running): no disk files of its own, it shares
                                             NAME's.  NEW gets its own machine identifier and MAC
                                             address and uses NAT; its guest is renamed H (default
                                             NEW) at first boot.  It boots afresh.
                                             --disposable: a disposable clone instead, made in the
                                             running app (open it first): it exists only in the app's
                                             memory and writes no disk file; its changes live in a
                                             RAM/temp-file cache.  When it stops, or the app quits,
                                             it is gone.  (A VM to keep is a linked clone.)
      rename NAME NEW                        rename a stopped VM (its linked clones follow)
      delete NAME                            delete a stopped VM: a linked clone's data goes back to
                                             its base for good; a standalone VM goes to the Trash.
                                             A VM with linked or disposable clones is refused
      machines [--json]                      every VM and snapshot: type (base, snapshot, clone,
                                             disposable clone), CPUs, disks, host space, state
      cache [show] [--json] | cache set [--total SIZE] [--per-vm SIZE] [--ram-disks SIZE] [--min-free SIZE]
                                             RAM for disposable clones' write caches: all of them
                                             together (default 4G) and each one (default 1G); beyond
                                             that, writes go to an unlinked temp file in lazy_cache/
      debug-mode NAME on|off                 lock / unlock human control of a running VM
      stop NAME [--force]                    shut down (--force: power off)
      pause NAME | resume NAME               freeze / continue a running guest in memory
      suspend NAME [--discard]               save the guest's state to disk and stop; the next
                                             start (or resume) continues where it left off.
                                             --discard forgets a saved state (next start boots)
      stackshot NAME [-o FILE]               kernel stackshot of every guest thread (raw kcdata),
                                             taken by the agent without spawning: works when unresponsive
      ioreg NAME CLASS [-o FILE]             IORegistry properties of CLASS services (XML plist),
                                             read by the agent in-process: works when unresponsive
      show NAME                              bring NAME's window forward
      status NAME [--json]                   state, IP, guest agent, display, snapshots
      ip NAME                                guest IPv4 on the NAT network
      set NAME [--cpus N] [--memory GB] [--display WxH]     (VM stopped; --display also live)
      set NAME [--ip IP|auto] [--dns IP,IP|auto]
                                             the VM's fixed address on the private network; DNS
                                             also applies live
      network show [--json]                  the private NAT network and every VM's address
      network set [--subnet CIDR] [--range FIRST-LAST] [--lease SECONDS] [--dns IP,IP|auto]
                  [--mode nat|bridged[:IFACE]]
                                             network settings for all VMs (network.yaml): NAT on
                                             the private network (default 172.16.0.0/24) or
                                             bridged; apply when no VM is running
      network reserve MAC IP [--name N] | unreserve MAC
      network forward add TARGET PORT[-LAST] [--host-port N[-M]] [--bind ADDR] [--udp] [--note TEXT]
                                         relay host ports to a VM's ports (NAT port forwarding).
                                         TARGET is a VM name or a host name, looked up at each
                                         connection (a changed address is followed); a range maps
                                         port by port; --bind 127.0.0.1 (default, this Mac) or
                                         0.0.0.0 (reachable from other machines); applies at once
      network forward remove HOSTPORT [--udp] | list
                                             DHCP reservation (a VM's MAC sets that VM's address)
      disk NAME attach PATH|URL [--ro] [--name LABEL] | detach LABEL|PATH|URL
                                         a disk macvm does not own, after the VM's own disks (VM
                                         stopped, disposable clones too; next boot), with LABEL as
                                         serial (default img1, nbd1, …): a raw image file on the host
                                         (mkfile -n 2g PATH; a regular file outside the VM folders and
                                         lazy_cache), attached directly, or a disk from an external
                                         NBD server (nbd://HOST[:PORT]/EXPORT or
                                         nbd+unix:///EXPORT?socket=PATH).  macvm never deletes an
                                         attached image (stop, delete, app quit); a disposable
                                         clone's attachment lives in the app's memory.  An image
                                         is used read-write by one running VM at a time
      disk NAME list | add GB | compact      qcow2 disks (add, compact: VM stopped); compact gives
                                             back host space of zeroed and freed clusters
      disk NAME add-file SIZE [--name LABEL] | add-ram SIZE [--name LABEL] | remove LABEL
                                             disks macvm makes and owns (VM stopped), attached last in
                                             the order added, with LABEL as serial (Linux:
                                             /dev/disk/by-id/virtio-LABEL).  file: a sparse raw image
                                             in the VM folder, deleted by remove or with the VM; for a
                                             disposable clone, created empty at each start and deleted
                                             at stop.  ram: memory, allocated as written, emptied at
                                             every stop; all RAM disks share a limit (cache set
                                             --ram-disks, default a quarter of the host's memory, at
                                             most half).  A file disk must leave 20 GB free on the
                                             host volume, counting its full size (cache set --min-free)
      share NAME list | add N=PATH[:ro] [--ro] | remove N
                                             host folders, mounted in the guest at
                                             "/Volumes/My Shared Files/N" (next boot)
      run NAME [--headless] [--recovery] [--resume SNAP] [--debug] [--share N=PATH[:ro]]…
                                             boot NAME in this process instead of the app (if the
                                             private network is taken by another process, on the
                                             framework's NAT: no fixed address, no port forwards)

    App
      app open                               launch Scriptable MacVM (if it is not running)
      app quit [--force]                     quit it; refused while VMs run, unless --force (powers
                                             them off; disposable clones are gone, lazy_cache deleted)

    Snapshots (macvm's own: qcow2 internal snapshots + NVRAM + machine state)
      snapshot NAME list [--json]
      snapshot NAME save SNAP [--live] [--force]   --live: running guest, memory included
      snapshot NAME restore SNAP             revert disks (VM stopped)
      snapshot NAME rename SNAP NEW
      snapshot NAME delete SNAP

    Files (running VM)
      mount NAME HOSTPATH [--as N] [--ro] [--persist]
                                             share a host folder now, at
                                             "/Volumes/My Shared Files/N" (--persist: every boot)
      unmount NAME N
      push NAME LOCALFILE GUESTPATH          copy a file into the guest (agent; ≤ 48 MB)
      pull NAME GUESTPATH LOCALFILE          copy a file out of the guest
      console NAME [--follow] [--previous]   serial console log (console.log)

    Fast automation (one round trip, executed inside the VM's process)
      do NAME [--ocr] [--shot FILE.png] [--scale S] -- STEP; STEP; …
           click X Y [right|double]   click "Label" [N]   (finds the label on screen)
           key CHORD…   type TEXT   secret password|user   wait SEC   settle [MAX]
           waittext "Label" [MAX]   move X Y   drag X1 Y1 X2 Y2   scroll DY
           click? "Label" [MAX]   click the label if it shows up within MAX s (default 1.5), else go on
           unlock                 wake the display and, at the lock screen, log the guest account in
           --ocr prints the resulting screen's text with coordinates
      ocr NAME                               the screen's text with coordinates

    Guest (running VM)
      exec NAME [--user U] [--cwd D] [--timeout S] [--env K=V]… [--stdin] -- CMD [ARG…]
                                             run CMD in the guest (root unless --user);
                                             prints its output, exits with its status
      sh NAME [--user U] [--timeout S] 'SCRIPT'
      screenshot NAME [-o FILE.png]          guest display as PNG (prints WxH and path)
      key NAME CHORD…                        e.g. return, cmd+space, shift+tab, f5
      type NAME 'TEXT'                       US layout, ASCII
      type NAME --account-user | --account-password
                                             type the guest account's name / password
                                             (from vm.yaml; never printed)
      account NAME generate [--user U] [--full-name F] | set USER [--full-name F] | show
                                         the guest account macvm logs in with, kept in vm.yaml
                                         (set: password on stdin, never on the command line)
      click NAME X Y [--right] [--double]    X Y in screenshot pixels
      move NAME X Y
      drag NAME X1 Y1 X2 Y2
      scroll NAME DY [--dx DX] [--at X,Y]    pixels; positive DY scrolls content down

    Guest agent (once, in the guest): sudo "/Volumes/My Shared Files/macvm-tools/install-agent.sh"
    """

    static func main(_ args: [String]) -> Never {
        var parser = ArgParser(args)
        do {
            guard let command = parser.next() else { print(usage); exit(0) }
            switch command {
            case "help", "-h", "--help": print(usage); exit(0)
            case "list", "ls": try list(&parser)
            case "install", "create": try install(&parser)
            case "start": try start(&parser)
            case "stop": try stop(&parser)
            case "pause", "resume", "suspend": try pauseResume(command, &parser)
            case "stackshot": try stackshot(&parser)
            case "ioreg": try ioreg(&parser)
            case "debug-mode": try debugMode(&parser)
            case "clone": try clone(&parser)
            case "cache": try cache(&parser)
            case "machines": try machines(&parser)
            case "delete", "rm": try deleteVM(&parser)
            case "rename", "mv": try renameVM(&parser)
            case "network", "net": try network(&parser)
            case "show": try show(&parser)
            case "status": try status(&parser)
            case "ip": try ip(&parser)
            case "set": try set(&parser)
            case "disk": try disk(&parser)
            case "app": try appCommand(&parser)
            case "import": try importImage(&parser)
            case "share": try share(&parser)
            case "run": try run(&parser)
            case "snapshot", "snap": try snapshot(&parser)
            case "exec": try exec(&parser)
            case "sh": try sh(&parser)
            case "screenshot", "shot": try screenshot(&parser)
            case "account": try account(&parser)
            case "do": try runScript(&parser)
            case "ocr": try ocr(&parser)
            case "mount": try mount(&parser)
            case "unmount": try unmount(&parser)
            case "push": try push(&parser)
            case "pull": try pull(&parser)
            case "console": try console(&parser)
            case "key", "type", "click", "move", "drag", "scroll": try input(command, &parser)
            case "debug": try DebugCommands.run(&parser)
            default: throw MacVMError("unknown command \"\(command)\" (try `macvm help`)")
            }
        } catch {
            log("\(error)")
            exit(1)
        }
        exit(0)
    }

    // MARK: App routing

    /// Sends a request to the app and fails on an error reply.
    @discardableResult
    static func app(_ request: AppRequest) throws -> AppReply {
        let reply = try AppClient.request(request)
        guard reply.ok else { throw MacVMError(reply.message ?? "\(request.cmd.rawValue) failed") }
        return reply
    }

    /// app() for a request an older app does not know (it closes the
    /// connection without a reply).
    @discardableResult
    static func appNewer(_ request: AppRequest, _ what: String) throws -> AppReply {
        do { return try app(request) } catch let e as MacVMError where "\(e)".contains("no reply from the MacVM app") {
            throw MacVMError("the running Scriptable MacVM is an older version that cannot \(what): quit it and open this build")
        }
    }

    /// `app open` / `app quit [--force]`.
    private static func appCommand(_ p: inout ArgParser) throws {
        let action = try p.required("open|quit")
        switch action {
        case "open", "launch":
            try p.finish()
            if AppClient.isAppRunning { return print("Scriptable MacVM is running") }
            try ensureApp()
            print("Scriptable MacVM is running")
        case "quit":
            let force = p.flag("--force")
            try p.finish()
            guard AppClient.isAppRunning else { return print("Scriptable MacVM is not running") }
            let ids = [Bundle.main.bundleIdentifier ?? "com.cetuslab.macvm", "com.cetuslab.macvm"]
            let before = Set(NSWorkspace.shared.runningApplications.filter { ids.contains($0.bundleIdentifier ?? "") }.map(\.processIdentifier))
            let reply: AppReply
            do { reply = try app(AppRequest(cmd: .quit, force: force)) } catch let e as MacVMError where "\(e)".contains("no reply from the MacVM app") {
                throw MacVMError("the running Scriptable MacVM is an older version without `app quit`: quit it from its menu (Scriptable MacVM › Quit)")
            }
            print(reply.message ?? "quitting")
            // Done when the app has gone: its socket and its process.
            for _ in 0..<300 {
                let alive = before.contains { kill($0, 0) == 0 }
                if !AppClient.isAppRunning && !alive { return print("Scriptable MacVM has quit") }
                Thread.sleep(forTimeInterval: 0.2)
            }
            throw MacVMError("Scriptable MacVM did not quit within 60 s")
        default:
            throw MacVMError("app actions: open, quit [--force]")
        }
    }

    /// Launches MacVM.app (this binary's bundle) if its control socket is
    /// not up, and waits for it.
    static func ensureApp() throws {
        if AppClient.isAppRunning { return }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let appURL = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard appURL.pathExtension == "app" else {
            throw MacVMError("cannot find Scriptable MacVM.app next to \(exe.path); build it with src/scripts/build.sh")
        }
        log("launching \(appURL.lastPathComponent)…")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        if let home = ProcessInfo.processInfo.environment["MACVM_HOME"] {
            config.environment = ["MACVM_HOME": home]
        }
        let launched = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            errorBox.error = error
            launched.signal()
        }
        launched.wait()
        if let error = errorBox.error { throw MacVMError("cannot launch MacVM: \(error.localizedDescription)") }
        for _ in 0..<100 {
            if AppClient.isAppRunning { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw MacVMError("MacVM started but its control socket (\(Library.appSocketPath)) did not appear — "
                         + "is another MacVM using a different library?")
    }

    // MARK: VMs

    private static func list(_ p: inout ArgParser) throws {
        let json = p.flag("--json")
        try p.finish()
        let vms: [VMSummary]
        if AppClient.isAppRunning {
            vms = try app(AppRequest(cmd: .list)).vms ?? []
        } else {
            vms = Library.all().map { b in
                let s = try? b.loadSettings()
                let holder = BundleLock.holder(b)
                return VMSummary(name: b.name, path: b.url.path, installed: b.isInstalled,
                                 state: holder.map { "in use by \($0.purpose) (pid \($0.pid))" } ?? (b.isInstalled ? "stopped" : "not installed"),
                                 runningInApp: false, owner: holder.map { "\($0.purpose) pid \($0.pid)" },
                                 install: nil, ip: nil, lastError: nil,
                                 snapshots: SnapshotStore(bundle: b).list().map(\.name),
                                 cpus: s?.cpuCount, memoryBytes: s?.memoryBytes, disks: s?.diskSizes ?? [])
            }
        }
        if json { return printJSON(vms) }
        if vms.isEmpty { return print("no VMs in \(Library.root.path) — `macvm install NAME`") }
        for v in vms {
            let hw = v.cpus.map { "\($0) CPU, \(formatBytes(v.memoryBytes ?? 0)) RAM" } ?? ""
            let disks = v.disks.isEmpty ? "" : v.disks.map { formatBytes($0) }.joined(separator: "+") + " disk"
            print("\(v.name)\t\(v.state)\t\(hw)\t\(disks)\t\(v.snapshots.count) snapshot(s)")
        }
    }

    private static func install(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        var spec = InstallSpec()
        spec.ipsw = try p.value("--ipsw").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path }
        spec.cpus = try p.int("--cpus")
        spec.memoryGB = try p.int("--memory")
        spec.diskGB = try p.int("--disk")
        spec.force = p.flag("--force")
        let noWait = p.flag("--no-wait")
        let noApp = p.flag("--no-app")
        try p.finish()
        try Library.validate(name: name)

        if noApp { return try installHere(name: name, spec: spec) }

        try ensureApp()
        let reply = try app(AppRequest(cmd: .create, name: name, install: spec))
        print(reply.message ?? "install started")
        if noWait { return }
        var last = ""
        while true {
            Thread.sleep(forTimeInterval: 1)
            guard let vm = try app(AppRequest(cmd: .list)).vms?.first(where: { $0.name == name }),
                  let progress = vm.install else { continue }
            let line = "\(progress.phase)" + (progress.fraction.map { " \(Int($0 * 100))%" } ?? "")
                + (progress.detail.map { " — \($0)" } ?? "")
            if line != last {
                last = line
                writeStderr("\rmacvm: \(line)\u{1B}[K")
            }
            if progress.done {
                writeStderr("\n")
                if let error = progress.error { throw MacVMError("install failed: \(error)") }
                print("installed \(name); next: `macvm start \(name)` (Setup Assistant runs on first boot)")
                return
            }
        }
    }

    /// A Linux VM from a cloud image (qcow2 or raw); see LinuxGuest.
    private static func importImage(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let image = URL(fileURLWithPath: (try p.required("IMAGE") as NSString).expandingTildeInPath)
        var options = LinuxGuest.Options()
        if let os = try p.value("--os") {
            guard os == "linux" || os == "freebsd" else { throw MacVMError("--os must be linux or freebsd") }
            options.os = os
        }
        if let v = try p.int("--cpus") { options.cpus = v }
        if let v = try p.int("--memory") { options.memoryGB = UInt64(v) }
        if let v = try p.int("--disk") { options.diskGB = UInt64(v) }
        try p.finish()
        try Library.validate(name: name)
        try FileManager.default.createDirectory(at: Library.root, withIntermediateDirectories: true)
        options.network = PrivateNetworkConfig.load().newVMNetwork(dns: nil)
        let bundle = Library.bundle(name)
        var lastPercent = -1
        try LinuxGuest.importImage(image, into: bundle, options: options) { fraction in
            let percent = Int(fraction * 100)
            if percent != lastPercent {
                lastPercent = percent
                writeStderr("\rmacvm: importing \(percent)%\u{1B}[K")
            }
        }
        writeStderr("\n")
        try PrivateNetwork.ensureAddress(bundle)
        let s = try bundle.loadSettings()
        print("imported \(name): \(s.os ?? "linux"), \(s.cpuCount) CPU, \(formatBytes(s.memoryBytes)) RAM, \(formatBytes(s.diskBytes)) disk")
        print("start it with: macvm start \(name)   (cloud-init sets up the account and guest agent on first boot)")
    }

    /// Install in this process (no app).
    private static func installHere(name: String, spec: InstallSpec) throws {
        var options = InstallOptions()
        if let v = spec.cpus { options.cpus = v }
        if let v = spec.memoryGB { options.memoryGB = UInt64(v) }
        if let v = spec.diskGB { options.diskGB = UInt64(v) }
        options.ipsw = spec.ipsw.map { URL(fileURLWithPath: $0) }
        options.force = spec.force ?? false
        try FileManager.default.createDirectory(at: Library.root, withIntermediateDirectories: true)
        let task = InstallTask(bundle: Library.bundle(name), options: options)
        var lastLine = ""
        task.onUpdate = { phase in
            var line: String
            switch phase {
            case .preparing(let what): line = what
            case .downloading(let f, let detail): line = "download \(f.map { "\(Int($0 * 100))%" } ?? "") \(detail)"
            case .installing(let f): line = "install \(Int(f * 100))%"
            case .finished:
                writeStderr("\n")
                print("installed \(name) at \(task.bundle.url.path)")
                exit(0)
            case .failed(let message):
                writeStderr("\n")
                log("install failed: \(message)")
                exit(1)
            }
            if line != lastLine {
                lastLine = line
                writeStderr("\rmacvm: \(line)\u{1B}[K")
            }
        }
        DispatchQueue.main.async { task.start() }
        dispatchMain()
    }

    private static func start(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let recovery = p.flag("--recovery")
        let resume = try p.value("--resume")
        let debug = !p.flag("--no-debug")
        try p.finish()
        try ensureApp()
        print(try app(AppRequest(cmd: .start, name: name, snapshot: resume, recovery: recovery, debug: debug)).message ?? "started")
    }

    private static func clone(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let newName = try p.required("NEW")
        guard let snap = try p.value("--snapshot") else { throw MacVMError("a linked clone runs on a snapshot: pass --snapshot SNAP") }
        let hostname = try p.value("--hostname")
        let disposable = p.flag("--disposable")
        try p.finish()
        if disposable {
            // It lives in the app's memory: only the app can make one.
            guard AppClient.isAppRunning else {
                throw MacVMError("disposable clones exist only in Scriptable MacVM: open Scriptable MacVM first")
            }
            // An older app would quietly make a linked clone instead.
            guard DisposableRegistry.appSupportsInMemoryClones else {
                throw MacVMError("the running Scriptable MacVM is an older version: quit and reopen it to make disposable clones")
            }
            print(try app(AppRequest(cmd: .clone, name: name, snapshot: snap, newName: newName, hostname: hostname,
                                     disposable: true)).message ?? "cloned")
            return print("start it with: macvm start \(newName)   (it is gone when it stops or the app quits)")
        }
        // The app may be running the base VM: it owns the shared image files then.
        if AppClient.isAppRunning {
            print(try app(AppRequest(cmd: .clone, name: name, snapshot: snap, newName: newName, hostname: hostname)).message ?? "cloned")
        } else {
            let s = try VMOps.clone(Library.bundle(name), snapshot: snap, name: newName, hostname: hostname)
            print("linked clone \(newName) of \(name) at \"\(snap)\": MAC \(s.macAddress), new machine identifier")
        }
        print("start it with: macvm start \(newName)")
    }

    private static func networkForward(_ p: inout ArgParser) throws {
        let action = p.next() ?? "list"
        switch action {
        case "add":
            let target = try p.required("TARGET")
            let (guest, count) = try PortForwarder.parseRange(try p.required("GUESTPORTS"), what: "GUESTPORTS")
            var host = guest
            if let v = try p.value("--host-port") {
                let (h, n) = try PortForwarder.parseRange(v, what: "--host-port")
                guard n == 1 || n == count else { throw MacVMError("--host-port range must have as many ports as GUESTPORTS (\(count))") }
                host = h
            }
            let bind = try p.value("--bind")
            let udp = p.flag("--udp")
            let note = try p.value("--note")
            try p.finish()
            let f = PrivateNetworkConfig.Forward(vm: target, guestPort: guest, hostPort: host, count: count == 1 ? nil : count,
                                                 bind: bind, proto: udp ? "udp" : nil, note: note?.isEmpty == true ? nil : note)
            print(try PortForwarder.add(f) + (AppClient.isAppRunning ? "" : "; applies when the app or macvm run starts"))
        case "remove", "rm":
            guard let host = Int(try p.required("HOSTPORT")) else { throw MacVMError("HOSTPORT must be a number") }
            let udp = p.flag("--udp")
            try p.finish()
            print(try PortForwarder.remove(hostPort: host, udp: udp))
        case "list", "show":
            try p.finish()
            let list = PrivateNetworkConfig.load().forwards ?? []
            if list.isEmpty { return print("no port forwards") }
            print("PROTO\tHOST\tTARGET\tGUEST PORTS\tNOW AT\tNOTE")
            for f in list {
                print("\(f.protocolName)\t\(f.bindAddress):\(f.hostText)\t\(f.vm)\t\(f.guestText)\t\(PortForwarder.resolve(f.vm))\t\(f.note ?? "")")
            }
        default:
            throw MacVMError("network forward actions: add TARGET GUESTPORTS [--host-port N[-M]] [--bind ADDR] [--udp] [--note TEXT], remove HOSTPORT [--udp], list")
        }
    }

    private static func network(_ p: inout ArgParser) throws {
        let action = p.next() ?? "show"
        switch action {
        case "show", "leases":
            let json = p.flag("--json")
            try p.finish()
            if json {
                struct Report: Codable { var config: PrivateNetworkConfig; var allocations: [PrivateNetwork.Allocation] }
                return printJSON(Report(config: PrivateNetworkConfig.load(), allocations: PrivateNetwork.allocations()))
            }
            // The app knows which addresses its DHCP server has handed out.
            if AppClient.isAppRunning, let text = try? app(AppRequest(cmd: .networkShow)).message { return print(text) }
            print(NetworkReport.text())
        case "set":
            var c = PrivateNetworkConfig.load()
            if let v = try p.value("--subnet") { c = c.movedTo(subnet: v) }
            if let v = try p.value("--range") {
                let parts = v.split(separator: "-").map { String($0).trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { throw MacVMError("--range expects FIRST-LAST, e.g. 172.16.0.10-172.16.0.200") }
                c.rangeStart = parts[0]; c.rangeEnd = parts[1]
            }
            if let v = try p.int("--lease") { c.leaseSeconds = v }
            if let v = try p.value("--mode") {
                let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts[0] == "nat" || parts[0] == "bridged" else { throw MacVMError("--mode expects nat or bridged[:IFACE]") }
                c.mode = parts[0]
                c.bridgeInterface = parts[0] == "bridged" ? (parts.dropFirst().first ?? bridgeableInterfaces().first?.id) : c.bridgeInterface
            }
            if let v = try p.value("--dns") {
                c.dns = v == "auto" ? nil : v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            try p.finish()
            try c.validated()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .networkSet, networkConfig: c)).message ?? "saved")
            } else {
                try c.save()
                print("saved \(PrivateNetworkConfig.url.path); applies at the next VM start")
            }
        case "reserve":
            let mac = try p.required("MAC")
            let ip = try p.required("IP")
            let name = try p.value("--name")
            try p.finish()
            print(try PrivateNetwork.reserve(mac: mac, ip: ip, name: name))
        case "unreserve":
            let mac = try p.required("MAC")
            try p.finish()
            print(try PrivateNetwork.unreserve(mac: mac))
        case "forward", "forwards":
            try networkForward(&p)
        default:
            throw MacVMError("network actions: show [--json], set [--subnet CIDR] [--range FIRST-LAST] [--lease SECONDS] [--dns IP,IP|auto] [--mode nat|bridged[:IFACE]], reserve MAC IP [--name N], unreserve MAC")
        }
    }

    private static func renameVM(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let newName = try p.required("NEW")
        try p.finish()
        if AppClient.isAppRunning {
            print(try app(AppRequest(cmd: .rename, name: name, newName: newName)).message ?? "renamed")
        } else {
            try VMOps.renameVM(Library.bundle(name), to: newName)
            print("renamed \(name) to \(newName)")
        }
    }

    private static func deleteVM(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        try p.finish()
        if AppClient.isAppRunning {
            print(try app(AppRequest(cmd: .delete, name: name)).message ?? "deleted")
        } else {
            try VMOps.deleteVM(Library.bundle(name))
            print("deleted \(name)")
        }
    }

    private static func machines(_ p: inout ArgParser) throws {
        let json = p.flag("--json")
        try p.finish()
        let rows = MachineTable.rows(Library.all(), size: { $0.reduce(0) { $0 + allocatedBytes(under: $1) } },
                                     state: MachineTable.lockState)
        if json { return printJSON(rows) }
        for r in rows {
            print([r.name, r.type, r.cpus.map(String.init) ?? "—", r.disks.map(String.init) ?? "—",
                   r.storageBytes.map(formatBytes) ?? "—", r.state].joined(separator: "\t"))
        }
    }

    private static func cache(_ p: inout ArgParser) throws {
        let action = p.next() ?? "show"
        var config = DisposableCacheConfig.load()
        switch action {
        case "show":
            break
        case "set":
            if let t = try p.value("--total") { config.totalBytes = try parseSize(t) }
            if let v = try p.value("--per-vm") { config.perVMBytes = try parseSize(v) }
            if let r = try p.value("--ram-disks") {
                let v = try parseSize(r)
                guard v <= ExtraDisks.maxLimit else {
                    throw MacVMError("the RAM-disk limit can be at most half the host's memory (\(formatBytes(ExtraDisks.maxLimit)))")
                }
                config.ramDiskTotalBytes = v
            }
            if let m = try p.value("--min-free") { config.minFreeBytes = try parseSize(m) }
            try config.save()
        default:
            throw MacVMError("cache actions: show, set [--total SIZE] [--per-vm SIZE] [--ram-disks SIZE] [--min-free SIZE]")
        }
        let json = p.flag("--json")
        try p.finish()
        let shares = LazyCache.pool.shares()
        if json {
            struct Share: Codable { var owner: String; var pid: Int32; var bytes: Int }
            struct Out: Codable {
                var totalBytes: UInt64; var perVMBytes: UInt64; var usedBytes: Int; var shares: [Share]; var directory: String
                var ramDiskLimitBytes: UInt64; var ramDiskUsedBytes: Int; var ramDiskShares: [Share]
            }
            let rd = ExtraDisks.pool.shares()
            return printJSON(Out(totalBytes: config.totalBytes, perVMBytes: config.perVMBytes,
                                 usedBytes: shares.reduce(0) { $0 + $1.bytes },
                                 shares: shares.map { Share(owner: $0.owner, pid: $0.pid, bytes: $0.bytes) },
                                 directory: LazyCache.directory.path,
                                 ramDiskLimitBytes: ExtraDisks.limit, ramDiskUsedBytes: rd.reduce(0) { $0 + $1.bytes },
                                 ramDiskShares: rd.map { Share(owner: $0.owner, pid: $0.pid, bytes: $0.bytes) }))
        }
        print("RAM for disposable clones: \(formatBytes(config.totalBytes)) in all, \(formatBytes(config.perVMBytes)) per VM")
        print("in use: \(formatBytes(UInt64(shares.reduce(0) { $0 + $1.bytes })))"
              + (shares.isEmpty ? "" : " (" + shares.map { "\($0.owner) \(formatBytes(UInt64($0.bytes)))" }.joined(separator: ", ") + ")"))
        print("spill files: \(LazyCache.directory.path) (unlinked as soon as created)")
        let rd = ExtraDisks.pool.shares()
        print("file disks must leave \(formatBytes(ExtraDisks.minFree)) free on the host volume")
        print("RAM disks: \(formatBytes(UInt64(rd.reduce(0) { $0 + $1.bytes }))) of \(formatBytes(ExtraDisks.limit)) reserved"
              + (rd.isEmpty ? "" : " (" + rd.map { "\($0.owner) \(formatBytes(UInt64($0.bytes)))" }.joined(separator: ", ") + ")"))
    }

    /// "4G", "512M", "1GiB", "1048576" → bytes.
    static func parseSize(_ text: String) throws -> UInt64 {
        var t = text.trimmingCharacters(in: .whitespaces).uppercased()
        if t.hasSuffix("IB") { t.removeLast(2) } else if t.hasSuffix("B") { t.removeLast() }
        var shift: UInt64 = 0
        switch t.last {
        case "K": shift = 10
        case "M": shift = 20
        case "G": shift = 30
        case "T": shift = 40
        default: break
        }
        if shift > 0 { t.removeLast() }
        guard let n = Double(t), n >= 0 else { throw MacVMError("bad size \"\(text)\" (examples: 4G, 512M)") }
        return UInt64(n * Double(UInt64(1) << shift))
    }

    private static func debugMode(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let state = try p.required("on|off")
        try p.finish()
        guard state == "on" || state == "off" else { throw MacVMError("debug-mode expects on or off") }
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .debug, enabled: state == "on"))
        guard reply.ok else { throw MacVMError(reply.message ?? "debug-mode failed") }
        print(reply.message ?? "ok")
    }

    private static func pauseResume(_ command: String, _ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let discard = command == "suspend" && p.flag("--discard")
        try p.finish()
        let bundle = Library.bundle(name)
        if discard {
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .discardState, name: name)).message ?? "ok")
            } else {
                guard bundle.isSuspended else { throw MacVMError("\(name) is not suspended") }
                try VMOps.withLock(bundle, "settings") { try FileManager.default.removeItem(at: bundle.suspendedURL) }
                print("saved state of \(name) discarded")
            }
            return
        }
        // Resuming a suspended (stopped) VM is a start.
        if command == "resume", bundle.isSuspended, (try? ControlClient.request(bundle, ControlRequest(cmd: .ping))) == nil {
            print("\(name) is suspended: starting it resumes it — use `macvm start \(name)`")
            return
        }
        let cmd: ControlRequest.Command = command == "pause" ? .pause : command == "resume" ? .resume : .suspend
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: cmd))
        guard reply.ok else { throw MacVMError(reply.message ?? "\(command) failed") }
        print(reply.message ?? "ok")
    }

    private static func stop(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let force = p.flag("--force")
        try p.finish()
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .stop, force: force))
        guard reply.ok else { throw MacVMError(reply.message ?? "stop failed") }
        print(reply.message ?? "ok")
    }

    /// Kernel stackshot of the guest (every thread's kernel + user stack and
    /// wait info) taken by the agent without spawning anything — works while
    /// the guest is unresponsive.  Writes raw kcdata.
    private static func stackshot(_ p: inout ArgParser) throws {
        let out = try p.value("-o") ?? "stackshot.kcdata"
        let bundle = Library.bundle(try p.required("NAME"))
        try p.finish()
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .stackshot))
        guard reply.ok, let data = reply.data else { throw MacVMError(reply.message ?? "stackshot failed") }
        try data.write(to: URL(fileURLWithPath: out))
        print("stackshot \(data.count) bytes → \(out)")
    }

    /// IORegistry properties of every guest service of CLASS, read by the
    /// agent in-process (works while the guest is unresponsive).  XML plist.
    private static func ioreg(_ p: inout ArgParser) throws {
        let out = try p.value("-o")
        let bundle = Library.bundle(try p.required("NAME"))
        let className = try p.required("CLASS")
        try p.finish()
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .ioreg, name: className))
        guard reply.ok, let data = reply.data else { throw MacVMError(reply.message ?? "ioreg failed") }
        if let out {
            try data.write(to: URL(fileURLWithPath: out))
            print("ioreg \(className): \(data.count) bytes → \(out)")
        } else {
            writeStdout(data)
        }
    }

    private static func show(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        try p.finish()
        try ensureApp()
        print(try app(AppRequest(cmd: .show, name: name)).message ?? "ok")
    }

    private static func status(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let json = p.flag("--json")
        try p.finish()
        let settings = try bundle.loadSettings()
        let snapshots = SnapshotStore(bundle: bundle).list()
        var running: ControlStatus?
        var owner: String?
        if let holder = BundleLock.holder(bundle) {
            owner = "\(holder.purpose) pid \(holder.pid)"
            if holder.purpose == "run" {
                running = try ControlClient.request(bundle, ControlRequest(cmd: .status)).status
            }
        }
        if json {
            struct Out: Codable {
                var name: String; var installed: Bool; var owner: String?
                var running: ControlStatus?; var settings: VMSettings; var snapshots: [SnapshotMeta]
            }
            return printJSON(Out(name: bundle.name, installed: bundle.isInstalled, owner: owner,
                                 running: running, settings: settings, snapshots: snapshots))
        }
        print("name:      \(bundle.name)  (\(bundle.isDisposableClone ? "disposable clone, in Scriptable MacVM's memory" : bundle.url.path))")
        print("hardware:  \(settings.cpuCount) CPUs, \(formatBytes(settings.memoryBytes)) RAM, display "
              + "\(settings.displayWidth)x\(settings.displayHeight)")
        if let d = settings.disposable {
            print("disks:     " + settings.diskSizes.enumerated().map { "disk\($0.offset) \(formatBytes($0.element))" }
                  .joined(separator: ", ") + " — disposable clone of \(d.parent) › \(d.snapshot): changes are dropped when it stops")
        } else {
            print("disks:     " + settings.diskSizes.enumerated().map { "disk\($0.offset).qcow2 \(formatBytes($0.element))" }
                  .joined(separator: ", ") + " (\(formatBytes(bundle.diskAllocatedBytes ?? 0)) used)")
        }
        if let r = running {
            print("state:     \(r.state) for \(r.uptimeSeconds)s (pid \(r.pid))")
            print("ip:        \(r.ip ?? "not leased yet")")
            print("agent:     \(r.agent ?? "unreachable — \(r.agentError ?? "?")")")
            print("display:   \(r.display ?? "none (headless)")\(r.debugMode ? (r.humanControl == true ? " — debug mode (human has control)" : " — debug mode (view only)") : "")")
            print("live snap: \(r.liveSnapshots ? "available" : "unavailable (\(r.liveSnapshotProblem ?? ""))")")
            for s in r.shares { print("share:     \(s.name) → \(s.path)\(s.readOnly ? " (ro)" : "")") }
        } else {
            print("state:     \(owner ?? (bundle.isInstalled ? "stopped" : "not installed"))")
        }
        print("snapshots: \(snapshots.isEmpty ? "none" : snapshots.map { $0.name + ($0.live ? "*" : "") }.joined(separator: ", "))"
              + (snapshots.contains { $0.live } ? "   (* = live)" : ""))
    }

    private static func ip(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        try p.finish()
        let settings = try bundle.loadSettings()
        // The process running the VM knows its address; a VM on the private
        // network keeps a fixed one in vm.yaml.
        if BundleLock.holder(bundle)?.purpose == "run",
           let ip = try? ControlClient.request(bundle, ControlRequest(cmd: .status)).status?.ip {
            return print(ip)
        }
        guard let ip = settings.network?.ip ?? GuestIP.lookup(macAddress: settings.macAddress) else {
            throw MacVMError("no address for \(bundle.name) yet (it gets one at its first start)")
        }
        print(ip)
    }

    private static func set(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        var change = VMOps.HardwareChange()
        change.cpus = try p.int("--cpus")
        change.memoryGB = try p.int("--memory")
        if let d = try p.value("--display") {
            let parts = d.lowercased().split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2 else { throw MacVMError("--display expects WIDTHxHEIGHT, e.g. 1920x1200") }
            change.displayWidth = parts[0]
            change.displayHeight = parts[1]
        }
        let netSpec: String? = nil
        if try p.value("--network") != nil {
            throw MacVMError("NAT or Bridged is set for all VMs: macvm network set --mode nat|bridged[:IFACE]")
        }
        let dnsSpec = try p.value("--dns")
        let ipSpec = try p.value("--ip")
        try p.finish()
        if netSpec != nil || dnsSpec != nil || ipSpec != nil {
            var net = (try Library.bundle(name).loadSettings()).network ?? NetworkSettings()
            if let spec = netSpec {
                let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
                guard let mode = NetworkSettings.Mode(rawValue: parts[0]) else { throw MacVMError("--network expects nat or bridged[:IFACE]") }
                net.mode = mode
                net.bridgeInterface = mode == .bridged ? parts.dropFirst().first : nil
            }
            if let spec = dnsSpec {
                net.dns = spec == "auto" ? nil : spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            if let spec = ipSpec { net.ip = spec == "auto" ? nil : spec }
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .setNetwork, name: name, network: net)).message ?? "ok")
            } else {
                let s = try VMOps.setNetwork(Library.bundle(name), net)
                print("network: \((s.network ?? NetworkSettings()).mode.rawValue), DNS \(s.network?.dns?.joined(separator: ",") ?? "auto")")
            }
            if change.cpus == nil && change.memoryGB == nil && change.displayWidth == nil { return }
        }
        if AppClient.isAppRunning {
            print(try app(AppRequest(cmd: .set, name: name, hardware: change)).message ?? "ok")
        } else {
            let s = try VMOps.setHardware(Library.bundle(name), change)
            print("\(s.cpuCount) CPUs, \(formatBytes(s.memoryBytes)) RAM, display \(s.displayWidth)x\(s.displayHeight)")
        }
    }

    private static func disk(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let action = p.next() ?? "list"
        switch action {
        case "list", "ls":
            try p.finish()
            let bundle = Library.bundle(name)
            let settings = try bundle.loadSettings()
            // In the order the guest sees them (then a Linux guest's seed).
            for (i, size) in settings.diskSizes.enumerated() {
                if let d = settings.disposable {
                    print("disk\(i)\tdisposable\t\(formatBytes(size))\t\(d.parent) › \(d.snapshot) + cache\(i == 0 ? "\tboot" : "")")
                    continue
                }
                let url = bundle.storage(settings).diskURL(i)
                let used = settings.linked == nil ? (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0 : 0
                print("disk\(i)\tqcow2\t\(formatBytes(size))\t\(settings.linked == nil ? formatBytes(UInt64(used)) + " used" : "linked")\(i == 0 ? "\tboot" : "")")
            }
            for d in settings.nbdDisks ?? [] {
                // label, kind, size, where (not owned by macvm: never deleted by it)
                let ro = d.readOnly ? "\t(ro)" : ""
                if let u = URL(string: d.url), u.isFileURL {
                    let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? UInt64).map { formatBytes($0) } ?? "missing"
                    print("\(d.label ?? "-")\timage\t\(size)\t\(u.path)\(ro)")
                } else {
                    print("\(d.label ?? "-")\tnbd\t-\t\(d.url)\(ro)")
                }
            }
            for d in settings.extraDiskList {
                let place = d.kind == .ram ? "memory, emptied at stop"
                    : bundle.isDisposableClone ? "created at each start, deleted at stop" : bundle.extraDiskURL(d.label).path
                print("\(d.label)\t\(d.kind.rawValue)\t\(formatBytes(d.bytes))\t\(place)")
            }
        case "add-file", "add-ram":
            let size = try parseSize(try p.required("SIZE"))
            let label = try p.value("--name")
            try p.finish()
            let kind: ExtraDisk.Kind = action == "add-ram" ? .ram : .file
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .diskAddExtra, name: name, extraDisk: ExtraDisk(kind: kind, label: label ?? "", bytes: size))).message ?? "ok")
            } else {
                let (disk, note) = try ExtraDisks.add(Library.bundle(name), kind: kind, bytes: size, label: label)
                if let note { log(note) }
                print("added \(disk.kind.rawValue) disk \(disk.label) (\(formatBytes(disk.bytes))); in the guest from the next start"
                      + " (Linux: /dev/disk/by-id/virtio-\(disk.label))")
            }
        case "remove", "rm":
            let label = try p.required("LABEL")
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .diskRemoveExtra, name: name, extraDisk: ExtraDisk(kind: .file, label: label, bytes: 0))).message ?? "ok")
            } else {
                try ExtraDisks.remove(Library.bundle(name), label: label)
                print("removed disk \(label)")
            }
        case "attach":
            let readOnly = p.flag("--ro")
            let label = try p.value("--name")
            let spec = try p.required("PATH|URL")
            try p.finish()
            // Paths are resolved here, where they were typed.
            let url = try VMOps.normalizeAttachment(spec)
            if AppClient.isAppRunning {
                print(try appNewer(AppRequest(cmd: .diskAttach, name: name, attach: NBDDiskRecord(url: url, readOnly: readOnly, label: label)),
                                   "attach disks").message ?? "ok")
            } else {
                let rec = try VMOps.attachNBD(Library.bundle(name), url: url, readOnly: readOnly, label: label)
                let what = URL(string: rec.url).map { $0.isFileURL ? $0.path : rec.url } ?? rec.url
                print("attached \(what) as \(rec.label ?? "?")\(rec.readOnly ? " (read-only)" : ""); in the guest from the next start"
                      + " (Linux: /dev/disk/by-id/virtio-\(rec.label ?? "?"))")
            }
        case "detach":
            var spec = try p.required("LABEL|PATH|URL")
            try p.finish()
            if !spec.contains("://") && (spec.contains("/") || spec.hasPrefix("~") || spec.hasPrefix(".")) {
                // A path: absolute, symbolic links resolved if it still exists.
                let expanded = (spec as NSString).expandingTildeInPath
                let absolute = expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
                spec = ((try? ExternalImages.canonicalExisting(absolute)) ?? URL(fileURLWithPath: absolute).standardizedFileURL).absoluteString
            }
            if AppClient.isAppRunning {
                print(try appNewer(AppRequest(cmd: .diskDetach, name: name, detach: spec), "detach disks").message ?? "ok")
            } else {
                let rec = try VMOps.detachNBD(Library.bundle(name), url: spec)
                print("detached \(rec.label ?? URL(string: rec.url)?.path ?? rec.url)")
            }
        case "add":
            guard let gb = Int(try p.required("GB")), gb > 0 else { throw MacVMError("disk add expects a size in GB") }
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .addDisk, name: name, diskGB: gb)).message ?? "ok")
            } else {
                print("added disk\(try VMOps.addDisk(Library.bundle(name), gigabytes: gb)).qcow2")
            }
        case "compact":
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .compact, name: name)).message ?? "ok")
            } else {
                print(try VMOps.compact(Library.bundle(name)))
            }
        default:
            throw MacVMError("disk actions: list, add GB, add-file SIZE, add-ram SIZE, remove LABEL, compact, attach PATH|URL [--ro] [--name LABEL], detach LABEL|PATH|URL")
        }
    }

    private static func share(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let action = p.next() ?? "list"
        switch action {
        case "list", "ls":
            try p.finish()
            let shares = try Library.bundle(name).loadSettings().shares ?? []
            if shares.isEmpty { print("no shares (plus the built-in read-only \(SharedFolder.toolsShareName))") }
            for s in shares { print("\(s.name)\t\(s.path)\(s.readOnly ? "\t(ro)" : "")") }
        case "add":
            var spec = try p.required("N=PATH[:ro]")
            if p.flag("--ro"), !spec.hasSuffix(":ro") { spec += ":ro" }
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .shareAdd, name: name, share: spec)).message ?? "ok")
            } else {
                let s = try VMOps.addShare(Library.bundle(name), spec: spec)
                print("share \(s.name) → \(s.url.path); takes effect at the next boot")
            }
        case "remove", "rm":
            let shareName = try p.required("N")
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .shareRemove, name: name, share: shareName)).message ?? "ok")
            } else {
                try VMOps.removeShare(Library.bundle(name), name: shareName)
                print("removed \(shareName)")
            }
        default:
            throw MacVMError("share actions: list, add, remove")
        }
    }

    private static func run(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        // One macvm at a time: a `run` process is a second VM host with its
        // own window, Dock icon and network.  While the app runs, VMs belong
        // to it (macvm start NAME).
        if AppClient.isAppRunning && ProcessInfo.processInfo.environment["MACVM_ALLOW_RUN_WITH_APP"] != "1" {
            throw MacVMError("Scriptable MacVM is running: start the VM in the app with `macvm start \(name)` (macvm run is for when the app is not running)")
        }
        var options = CLIRunner.Options()
        options.headless = p.flag("--headless")
        options.recovery = p.flag("--recovery")
        options.debug = p.flag("--debug")
        options.restore = try p.value("--resume") ?? p.value("--restore")
        for spec in try p.values("--share") { options.extraShares.append(try SharedFolder.parse(spec)) }
        try p.finish()
        if options.restore != nil && options.recovery {
            throw MacVMError("--resume and --recovery cannot be combined")
        }
        CLIRunner(bundle: Library.bundle(name), options: options).run()
    }

    // MARK: Snapshots

    private static func snapshot(_ p: inout ArgParser) throws {
        let name = try p.required("NAME")
        let bundle = Library.bundle(name)
        let action = p.next() ?? "list"
        switch action {
        case "list", "ls":
            let json = p.flag("--json")
            try p.finish()
            let all = SnapshotStore(bundle: bundle).list()
            if json { return printJSON(all) }
            if all.isEmpty { return print("no snapshots") }
            let df = DateFormatter()
            df.dateStyle = .short
            df.timeStyle = .medium
            for s in all { print("\(s.name)\t\(df.string(from: s.created))\t\(s.live ? "live" : "disk")") }

        case "save":
            let snap = try p.required("SNAP")
            let live = p.flag("--live")
            let force = p.flag("--force")
            try p.finish()
            if live {
                // The process running the guest does it (app or `macvm run`).
                let reply = try ControlClient.request(bundle, ControlRequest(cmd: .snapshot, name: snap, force: force))
                guard reply.ok else { throw MacVMError(reply.message ?? "snapshot failed") }
                print(reply.message ?? "saved")
            } else if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .snapshotSave, name: name, snapshot: snap, live: false, force: force)).message ?? "saved")
            } else {
                try VMOps.saveSnapshot(bundle, name: snap, force: force)
                print("disk snapshot \"\(snap)\" saved")
            }

        case "restore":
            let snap = try p.required("SNAP")
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .snapshotRestore, name: name, snapshot: snap)).message ?? "restored")
            } else {
                let meta = try VMOps.restoreSnapshot(bundle, name: snap)
                print("restored \"\(snap)\"" + (meta.live ? "; `macvm start \(name) --resume \(snap)` continues its memory state" : ""))
            }

        case "rename", "mv":
            let snap = try p.required("SNAP")
            let newName = try p.required("NEW")
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .snapshotRename, name: name, snapshot: snap, newName: newName)).message ?? "renamed")
            } else {
                try VMOps.renameSnapshot(bundle, from: snap, to: newName)
                print("renamed \"\(snap)\" to \"\(newName)\"")
            }

        case "delete", "rm":
            let snap = try p.required("SNAP")
            try p.finish()
            if AppClient.isAppRunning {
                print(try app(AppRequest(cmd: .snapshotDelete, name: name, snapshot: snap)).message ?? "deleted")
            } else {
                try VMOps.deleteSnapshot(bundle, name: snap)
                print("deleted \"\(snap)\"")
            }

        default:
            throw MacVMError("snapshot actions: list, save, restore, rename, delete")
        }
    }

    // MARK: Guest

    private static func exec(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        var request = ExecRequest(argv: [])
        request.user = try p.value("--user")
        request.cwd = try p.value("--cwd")
        request.timeout = try p.double("--timeout")
        var env: [String: String] = [:]
        for kv in try p.values("--env") {
            guard let eq = kv.firstIndex(of: "=") else { throw MacVMError("--env expects K=V") }
            env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
        request.env = env.isEmpty ? nil : env
        if p.flag("--stdin") { request.stdin = FileHandle.standardInput.readDataToEndOfFile() }
        request.argv = p.rest()
        guard !request.argv.isEmpty else { throw MacVMError("usage: macvm exec NAME [opts] -- CMD [ARG…]") }
        exit(runInGuest(bundle, request))
    }

    private static func sh(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let user = try p.value("--user")
        let timeout = try p.double("--timeout")
        let script = p.rest().joined(separator: " ")
        guard !script.isEmpty else { throw MacVMError("usage: macvm sh NAME 'SCRIPT'") }
        exit(runInGuest(bundle, ExecRequest(argv: ["/bin/bash", "-c", script], user: user, timeout: timeout)))
    }

    private static func mount(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let hostPath = try p.required("HOSTPATH")
        let asName = try p.value("--as")
        let ro = p.flag("--ro")
        let persist = p.flag("--persist")
        try p.finish()
        let url = URL(fileURLWithPath: (hostPath as NSString).expandingTildeInPath).standardizedFileURL
        let spec = "\(asName ?? url.lastPathComponent)=\(url.path)\(ro ? ":ro" : "")"
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .mount, name: spec))
        guard reply.ok else { throw MacVMError(reply.message ?? "mount failed") }
        print(reply.message ?? "mounted")
        if persist { _ = try VMOps.addShare(bundle, spec: spec); print("also added to vm.yaml (every boot)") }
    }

    private static func unmount(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let share = try p.required("N")
        try p.finish()
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .unmount, name: share))
        guard reply.ok else { throw MacVMError(reply.message ?? "unmount failed") }
        print(reply.message ?? "unmounted")
    }

    private static func push(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let local = try p.required("LOCALFILE")
        let guest = try p.required("GUESTPATH")
        try p.finish()
        let data = try Data(contentsOf: URL(fileURLWithPath: (local as NSString).expandingTildeInPath))
        guard data.count <= 48 << 20 else {
            throw MacVMError("\(formatBytes(UInt64(data.count))) is too large for push; use `macvm mount` instead")
        }
        let script = "mkdir -p \"$(dirname \"$1\")\" && cat > \"$1\""
        let code = runInGuest(bundle, ExecRequest(argv: ["/bin/sh", "-c", script, "sh", guest], stdin: data))
        guard code == 0 else { exit(code) }
        print("pushed \(formatBytes(UInt64(data.count))) to \(guest)")
    }

    private static func pull(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let guest = try p.required("GUESTPATH")
        let local = try p.required("LOCALFILE")
        try p.finish()
        let url = URL(fileURLWithPath: (local as NSString).expandingTildeInPath)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let out = try? FileHandle(forWritingTo: url) else { throw MacVMError("cannot write \(url.path)") }
        let code = runInGuest(bundle, ExecRequest(argv: ["/bin/cat", guest]), stdout: out)
        try? out.close()
        guard code == 0 else { try? FileManager.default.removeItem(at: url); exit(code) }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        print("pulled \(formatBytes(UInt64(size))) to \(url.path)")
    }

    private static func console(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let follow = p.flag("--follow")
        let previous = p.flag("--previous")
        try p.finish()
        var url = previous ? URL(fileURLWithPath: bundle.consoleLogURL.path + ".1") : bundle.consoleLogURL
        if !FileManager.default.fileExists(atPath: url.path) {
            url = bundle.url.appendingPathComponent(url.lastPathComponent)      // written by an earlier version
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw MacVMError("no \(url.lastPathComponent) yet for \(bundle.name)")
        }
        writeStdout(handle.readDataToEndOfFile())
        guard follow else { return }
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            let more = handle.readDataToEndOfFile()
            if !more.isEmpty { writeStdout(more) }
        }
    }

    /// Streams a guest command's output; returns its exit status
    /// (125 when the command could not be run at all).
    static func runInGuest(_ bundle: VMBundle, _ request: ExecRequest,
                           stdout: FileHandle = .standardOutput) -> Int32 {
        do {
            let channel = try ControlClient.connect(bundle)
            try channel.send(ControlRequest(cmd: .exec, exec: request))
            while let frame = try channel.receive(Frame.self) {
                switch frame.kind {
                case .stdout: stdout.write(frame.data ?? Data())
                case .stderr: writeStderr(frame.data ?? Data())
                case .exit: return frame.code ?? 0
                case .error:
                    log(frame.message ?? "guest command failed")
                    return 125
                case .hello: continue
                }
            }
            log("connection closed before the command finished")
            return 125
        } catch {
            log("\(error)")
            return 125
        }
    }

    private static func screenshot(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let out = try p.value("-o") ?? p.value("--out")
        try p.finish()
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .screenshot))
        guard reply.ok, let png = reply.data else { throw MacVMError(reply.message ?? "screenshot failed") }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let path = out ?? "\(bundle.name)-\(stamp).png"
        try png.write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        print("\(reply.message ?? "") \(path)")
    }

    private static func input(_ kind: String, _ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        var action: InputAction
        func num(_ what: String) throws -> Double {
            guard let v = Double(try p.required(what)) else { throw MacVMError("\(what) must be a number") }
            return v
        }
        switch kind {
        case "key":
            let chords = p.rest().joined(separator: " ")
            guard !chords.isEmpty else { throw MacVMError("usage: macvm key NAME CHORD…") }
            action = InputAction(kind: .key, keys: chords)
        case "type":
            if p.flag("--account-password") || p.flag("--account-user") {
                let wantsPassword = !args0Contains("--account-user")
                try p.finish()
                guard let account = try bundle.loadSettings().guestAccount else {
                    throw MacVMError("\(bundle.name) has no guest account; `macvm account \(bundle.name) generate`")
                }
                action = InputAction(kind: .type, text: wantsPassword ? account.password : account.user)
                let reply = try ControlClient.request(bundle, ControlRequest(cmd: .input, input: action))
                guard reply.ok else { throw MacVMError(reply.message ?? "type failed") }
                print("typed the account \(wantsPassword ? "password" : "name")")
                return
            }
            let text = p.rest().joined(separator: " ")
            guard !text.isEmpty else { throw MacVMError("usage: macvm type NAME 'TEXT'") }
            action = InputAction(kind: .type, text: text)
        case "click":
            let right = p.flag("--right")
            let double = p.flag("--double")
            action = InputAction(kind: .click, x: try num("X"), y: try num("Y"),
                                 button: right ? "right" : "left", count: double ? 2 : 1)
            try p.finish()
        case "move":
            action = InputAction(kind: .move, x: try num("X"), y: try num("Y"))
            try p.finish()
        case "drag":
            action = InputAction(kind: .drag, x: try num("X1"), y: try num("Y1"), x2: try num("X2"), y2: try num("Y2"))
            try p.finish()
        default:                                    // scroll
            let at = try p.value("--at")
            let dx = try p.value("--dx").flatMap(Double.init)
            action = InputAction(kind: .scroll, dx: dx, dy: try num("DY"))
            if let at {
                let xy = at.split(separator: ",").compactMap { Double($0) }
                guard xy.count == 2 else { throw MacVMError("--at expects X,Y") }
                action.x = xy[0]
                action.y = xy[1]
            }
            try p.finish()
        }
        let reply = try ControlClient.request(bundle, ControlRequest(cmd: .input, input: action))
        guard reply.ok else { throw MacVMError(reply.message ?? "\(kind) failed") }
        print(reply.message ?? "ok")
    }

    // MARK: Fast automation

    private static func runScript(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let wantOCR = p.flag("--ocr")
        let shotPath = try p.value("--shot")
        let scale = try p.double("--scale")
        let text = p.rest().joined(separator: " ")
        let steps = try parseScript(text)
        var request = ControlRequest(cmd: .run)
        request.script = steps
        request.ocr = wantOCR
        request.shot = shotPath != nil
        request.scale = scale
        let reply = try ControlClient.request(bundle, request)
        for line in reply.log ?? [] { print(line) }
        guard reply.ok else { throw MacVMError(reply.message ?? "script failed") }
        if let shotPath, let png = reply.data {
            try png.write(to: URL(fileURLWithPath: (shotPath as NSString).expandingTildeInPath))
            print("screenshot \(reply.message ?? "") → \(shotPath)")
        }
        if let lines = reply.lines { printOCR(lines) }
    }

    private static func ocr(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        try p.finish()
        var request = ControlRequest(cmd: .run)
        request.script = []
        request.ocr = true
        let reply = try ControlClient.request(bundle, request)
        guard reply.ok else { throw MacVMError(reply.message ?? "ocr failed") }
        printOCR(reply.lines ?? [])
    }

    private static func printOCR(_ lines: [OCRLine]) {
        print("screen text:")
        for l in lines { print("  [\(l.x),\(l.y)] \(l.text)") }
    }

    /// Splits "click 1 2; type hello world; click \"Continue\"" into steps.
    static func parseScript(_ text: String) throws -> [ScriptStep] {
        var steps: [ScriptStep] = []
        for raw in splitOutsideQuotes(text, separator: ";") {
            let tokens = shellTokens(raw)
            guard let op = tokens.first?.lowercased() else { continue }
            let args = Array(tokens.dropFirst())
            func num(_ i: Int) throws -> Double {
                guard i < args.count, let v = Double(args[i]) else { throw MacVMError("\(op): expected a number in \"\(raw)\"") }
                return v
            }
            switch op {
            case "click?":
                guard let t = args.first else { throw MacVMError("click? needs a label") }
                steps.append(ScriptStep(op: .clickText, text: t, seconds: args.count > 1 ? try num(1) : 1.5, optional: true))
            case "unlock": steps.append(ScriptStep(op: .unlock))
            case "click":
                if let first = args.first, Double(first) == nil {
                    steps.append(ScriptStep(op: .clickText, text: first, index: args.count > 1 ? Int(args[1]) : nil))
                } else {
                    let right = args.contains("right"), double = args.contains("double")
                    steps.append(ScriptStep(op: .input, input: InputAction(kind: .click, x: try num(0), y: try num(1),
                                                                         button: right ? "right" : "left", count: double ? 2 : 1)))
                }
            case "key": steps.append(ScriptStep(op: .input, input: InputAction(kind: .key, keys: args.joined(separator: " "))))
            case "type":
                let body = raw.trimmingCharacters(in: .whitespaces).dropFirst(4).trimmingCharacters(in: .whitespaces)
                let unquoted = (body.count >= 2 && (body.first == "\"" || body.first == "'") && body.last == body.first)
                    ? String(body.dropFirst().dropLast()) : String(body)
                steps.append(ScriptStep(op: .input, input: InputAction(kind: .type, text: unquoted)))
            case "secret": steps.append(ScriptStep(op: .typeSecret, text: args.first ?? "password"))
            case "wait": steps.append(ScriptStep(op: .wait, seconds: try num(0)))
            case "settle": steps.append(ScriptStep(op: .settle, seconds: args.isEmpty ? nil : try num(0)))
            case "waittext":
                guard let t = args.first else { throw MacVMError("waittext needs a label") }
                steps.append(ScriptStep(op: .waitText, text: t, seconds: args.count > 1 ? try num(1) : nil))
            case "move": steps.append(ScriptStep(op: .input, input: InputAction(kind: .move, x: try num(0), y: try num(1))))
            case "drag": steps.append(ScriptStep(op: .input, input: InputAction(kind: .drag, x: try num(0), y: try num(1), x2: try num(2), y2: try num(3))))
            case "scroll": steps.append(ScriptStep(op: .input, input: InputAction(kind: .scroll, dy: try num(0))))
            default: throw MacVMError("unknown step \"\(op)\"")
            }
        }
        return steps
    }

    private static func splitOutsideQuotes(_ s: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for c in s {
            if let q = quote { if c == q { quote = nil }; current.append(c); continue }
            if c == "\"" || c == "'" { quote = c; current.append(c); continue }
            if c == separator { parts.append(current); current = ""; continue }
            current.append(c)
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func shellTokens(_ s: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var inToken = false
        for c in s {
            if let q = quote {
                if c == q { quote = nil } else { current.append(c) }
                continue
            }
            if c == "\"" || c == "'" { quote = c; inToken = true; continue }
            if c == " " || c == "\t" {
                if inToken { tokens.append(current); current = ""; inToken = false }
                continue
            }
            current.append(c)
            inToken = true
        }
        if inToken { tokens.append(current) }
        return tokens
    }

    private static func account(_ p: inout ArgParser) throws {
        let bundle = Library.bundle(try p.required("NAME"))
        let action = p.next() ?? "show"
        switch action {
        case "generate":
            let user = try p.value("--user") ?? "macvm"
            let fullName = try p.value("--full-name") ?? "MacVM"
            try p.finish()
            let s = try bundle.update { s in
                if s.guestAccount == nil {
                    s.guestAccount = GuestAccount(fullName: fullName, user: user, password: GuestAccount.generatePassword())
                }
            }
            print("guest account: \(s.guestAccount!.fullName) (\(s.guestAccount!.user)); password stored in \(bundle.settingsURL.path)")
        case "set":
            let user = try p.required("USER")
            let fullName = try p.value("--full-name")
            try p.finish()
            // The password comes from stdin, never the command line.
            guard let password = readLine(strippingNewline: true), !password.isEmpty else {
                throw MacVMError("give the password on stdin")
            }
            try bundle.update { s in
                s.guestAccount = GuestAccount(fullName: fullName ?? s.guestAccount?.fullName ?? user, user: user, password: password)
            }
            print("guest account set to \(user); password stored in \(bundle.settingsURL.path)")
        case "show":
            try p.finish()
            guard let a = try bundle.loadSettings().guestAccount else { return print("no guest account") }
            print("guest account: \(a.fullName) (\(a.user)); password stored in \(bundle.settingsURL.path)")
        default:
            throw MacVMError("account actions: generate, set USER (password on stdin), show")
        }
    }

    static func printJSON<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(value), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }
}

private final class ErrorBox: @unchecked Sendable {
    var error: Error?
}

/// Minimal argument parser: options may appear anywhere before "--".
struct ArgParser {
    private var args: [String]
    private var trailing: [String] = []

    init(_ args: [String]) {
        if let dash = args.firstIndex(of: "--") {
            self.args = Array(args[..<dash])
            self.trailing = Array(args[args.index(after: dash)...])
        } else {
            self.args = args
        }
    }

    /// Next positional argument (anything not starting with "-", or a
    /// negative number).
    mutating func next() -> String? {
        guard let i = args.firstIndex(where: { !$0.hasPrefix("-") || Double($0) != nil }) else { return nil }
        return args.remove(at: i)
    }

    mutating func required(_ what: String) throws -> String {
        guard let v = next() else { throw MacVMError("missing \(what)") }
        return v
    }

    mutating func flag(_ name: String) -> Bool {
        guard let i = args.firstIndex(of: name) else { return false }
        args.remove(at: i)
        return true
    }

    mutating func value(_ name: String) throws -> String? {
        guard let i = args.firstIndex(of: name) else { return nil }
        guard i + 1 < args.count else { throw MacVMError("\(name) needs a value") }
        let v = args[i + 1]
        args.removeSubrange(i...(i + 1))
        return v
    }

    mutating func values(_ name: String) throws -> [String] {
        var out: [String] = []
        while let v = try value(name) { out.append(v) }
        return out
    }

    mutating func int(_ name: String) throws -> Int? {
        guard let v = try value(name) else { return nil }
        guard let n = Int(v), n > 0 else { throw MacVMError("\(name) expects a positive number") }
        return n
    }

    mutating func double(_ name: String) throws -> Double? {
        guard let v = try value(name) else { return nil }
        guard let n = Double(v), n > 0 else { throw MacVMError("\(name) expects a positive number") }
        return n
    }

    /// Everything after "--", or every remaining argument if there was none.
    mutating func rest() -> [String] {
        defer { args = []; trailing = [] }
        return trailing.isEmpty ? args : args + trailing
    }

    func finish() throws {
        if let extra = args.first { throw MacVMError("unexpected argument \"\(extra)\"") }
        if !trailing.isEmpty { throw MacVMError("unexpected arguments after --") }
    }
}

/// Raw CLI arguments contain `flag` (used where the parser already consumed it).
private func args0Contains(_ flag: String) -> Bool {
    CommandLine.arguments.contains(flag)
}
