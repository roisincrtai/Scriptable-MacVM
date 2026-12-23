import Foundation
import MacVMWire
import Virtualization

/// One running guest.  Used by both the app and the CLI.
///
/// Threading: create and call on the main queue.  The ControlServer it
/// publishes runs its own threads and hops onto the main queue to touch
/// the VM; nothing here ever waits for those threads.
final class VMSession: NSObject, VZVirtualMachineDelegate {
    let bundle: VMBundle
    let settings: VMSettings
    /// Shares currently presented to the guest (boot shares + live mounts).
    private(set) var shares: [SharedFolder]
    let vm: VZVirtualMachine
    private var hardwareProviders: [AnyObject] = []
    /// nil when live snapshots work with this configuration.
    let liveSnapshotProblem: String?
    let startedAt = Date()

    /// Called on the main queue whenever the VM state changes.
    var onStateChange: (() -> Void)?
    /// Called on the main queue for every action taken through the control
    /// socket (text, isError) — the app shows these in the VM's Activity log.
    var onActivity: ((String, Bool) -> Void)?
    /// The view showing this guest, set by whoever creates it (app display
    /// window or `macvm run` window).  Screenshots and input need it.
    weak var displayView: GuestDisplayView? {
        didSet { displayView?.locked = inputLocked }
    }
    /// Debug mode: automation drives the guest.  Until the human takes
    /// control, the display ignores their keyboard and mouse and the app's
    /// controls are view-only.
    var debugMode = false {
        didSet {
            if !debugMode { humanControl = false }
            displayView?.locked = inputLocked
            onStateChange?()
        }
    }
    /// The human took control during debug mode: their keyboard and mouse
    /// reach the guest and the controls unlock, while debug mode — and the
    /// automation in it — carries on.  Automation's `debug on` takes control back.
    var humanControl = false {
        didSet {
            displayView?.locked = inputLocked
            onStateChange?()
        }
    }
    /// The human's input is blocked: debug mode, and they haven't taken control.
    var inputLocked: Bool { debugMode && !humanControl }
    /// Asks the owner to show a display window (app: opens one).  nil when
    /// the owner can't (headless `macvm run`).
    var requestDisplay: (() -> Void)?
    /// Called once on the main queue when the guest has stopped.
    var onStop: ((Error?) -> Void)?

    private(set) var snapshotInProgress = false
    /// This session restores a suspended VM (call `resumeSuspended`).
    let resumingSuspended: Bool
    private var lock: BundleLock?
    /// The qcow2 disks and their NBD server; closed when the guest stops.
    private(set) var disks: DiskSet?
    private var server: ControlServer?
    private var stateObservation: NSKeyValueObservation?
    private var stopRequested = false
    private var stopped = false

    /// - Parameter restoringSnapshot: replace the disk with this live
    ///   snapshot's before building the VM; then call `resumeLiveSnapshot`.
    init(bundle: VMBundle, extraShares: [SharedFolder] = [], restoringSnapshot: String? = nil) throws {
        guard bundle.isInstalled else {
            throw MacVMError("\(bundle.name) has no installed guest — run install first")
        }
        let lock = try BundleLock.acquire(bundle, purpose: "run")
        if let d = try bundle.loadSettings().disposable {
            // Every run starts from the snapshot: disks (the cache starts
            // empty) and NVRAM.  Nothing was saved to resume from.
            guard restoringSnapshot == nil else { throw MacVMError("\(bundle.name) is a disposable clone: it has no snapshots") }
            try? FileManager.default.removeItem(at: bundle.suspendedURL)
            try VMOps.resetDisposableNVRAM(bundle, d)
        }
        // Starting from a live snapshot replaces the disk: a suspended state
        // saved on top of the old disk no longer applies.
        if restoringSnapshot != nil, bundle.isSuspended {
            try? FileManager.default.removeItem(at: bundle.suspendedURL)
        }
        let resumingSuspended = restoringSnapshot == nil && bundle.isSuspended
        if let name = restoringSnapshot {
            let store = SnapshotStore(bundle: bundle)
            guard try store.meta(name).live else {
                throw MacVMError("snapshot \"\(name)\" has no saved machine state; restore it with `snapshot restore` and start normally")
            }
            let disks = try store.openDisks()
            try store.restore(name, disks: disks)
        }
        let settings = try bundle.loadSettings()
        let disks = try DiskSet(bundle: bundle, settings: settings)
        GuestTools.prepare(bundle)
        // A live snapshot must come back with exactly the hardware it was
        // saved with, so ignore per-run extra shares when resuming one.
        // A suspended VM resumes with the shares it was saved with.
        var settingsForShares = settings
        if resumingSuspended, let data = try? Data(contentsOf: bundle.suspendedSharesURL),
           let saved = try? JSONDecoder().decode([ShareRecord].self, from: data) {
            settingsForShares.shares = saved
        }
        let shares = effectiveShares(bundle: bundle, settings: settingsForShares,
                                     extra: (restoringSnapshot == nil && !resumingSuspended) ? extraShares : [])
        let config = try makeConfiguration(bundle: bundle, settings: settings, shares: shares,
                                           storage: try disks.storageDevices())
        let manifest = bundle.url.appendingPathComponent("Hardware.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            guard #available(macOS 27, *) else { throw MacVMError("Custom hardware requires macOS 27") }
            hardwareProviders = try HardwarePlugin.install(manifest, on: config)
        }
        var problem: String?
        do { try config.validateSaveRestoreSupport() } catch { problem = "\(error)" }
        if settings.disposable != nil { problem = "a disposable clone keeps no state" }
        else if settings.ramDiskBytes > 0 { problem = "its RAM disks are emptied at every stop" }

        self.bundle = bundle
        self.settings = settings
        self.shares = shares
        self.lock = lock
        self.disks = disks
        self.liveSnapshotProblem = problem
        self.resumingSuspended = resumingSuspended
        self.vm = VZVirtualMachine(configuration: config)
        super.init()
        vm.delegate = self
        stateObservation = vm.observe(\.state, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.onStateChange?() }
        }
        let server = ControlServer(session: self)
        server.start()
        self.server = server
    }

    deinit {
        server?.stop()
    }

    var stateName: String {
        switch vm.state {
        case .stopped: return "stopped"
        case .running: return "running"
        case .paused: return "paused"
        case .error: return "error"
        case .starting: return "starting"
        case .pausing: return "pausing"
        case .resuming: return "resuming"
        case .stopping: return "stopping"
        case .saving: return "saving"
        case .restoring: return "restoring"
        @unknown default: return "unknown"
        }
    }

    var guestIP: String? { GuestIP.lookup(macAddress: settings.macAddress) }

    func note(_ text: String, error: Bool = false) {
        onActivity?(text, error)
    }

    // MARK: Start / stop

    func start(recovery: Bool, completion: @escaping (Error?) -> Void) {
        let options = VZMacOSVirtualMachineStartOptions()
        options.startUpFromMacOSRecovery = recovery
        vm.start(options: options) { error in
            DispatchQueue.main.async {
                if error == nil { self.nameDisposableGuest() }
                completion(error)
            }
        }
    }

    /// A disposable clone's guest comes back with its snapshot's computer
    /// name at every boot: set its own once the agent answers.
    private func nameDisposableGuest(attempt: Int = 0) {
        guard settings.disposable != nil, let host = settings.pendingHostname, !stopped, attempt < 120 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.stopped, self.vm.state == .running else { return }
            self.applyHostname(host) { [weak self] error in
                if error == nil { self?.note("guest computer name set to \(host)") }
                else { self?.nameDisposableGuest(attempt: attempt + 1) }
            }
        }
    }

    func resumeLiveSnapshot(_ name: String, completion: @escaping (Error?) -> Void) {
        if let liveSnapshotProblem {
            return completion(MacVMError("cannot resume a live snapshot with this configuration: \(liveSnapshotProblem)"))
        }
        let state = SnapshotStore(bundle: bundle).stateURL(name)
        vm.restoreMachineStateFrom(url: state) { error in
            DispatchQueue.main.async {
                if let error { return completion(error) }
                self.vm.resume { result in
                    DispatchQueue.main.async {
                        if case .failure(let error) = result { return completion(error) }
                        completion(nil)
                    }
                }
            }
        }
    }

    // MARK: Pause / suspend

    func pause(completion: @escaping (Error?) -> Void) {
        guard vm.canPause else { return completion(MacVMError("cannot pause in state \(stateName)")) }
        vm.pause { result in
            DispatchQueue.main.async {
                if case .failure(let e) = result { completion(e) } else { completion(nil) }
            }
        }
    }

    func resume(completion: @escaping (Error?) -> Void) {
        guard vm.canResume else { return completion(MacVMError("cannot resume in state \(stateName)")) }
        vm.resume { result in
            DispatchQueue.main.async {
                if case .failure(let e) = result { completion(e) } else { completion(nil) }
            }
        }
    }

    /// Saves the guest's memory and device state to the VM folder and stops
    /// it; the next start resumes exactly where it was.
    func suspend(completion: @escaping (Result<String, Error>) -> Void) {
        if settings.disposable != nil {
            return completion(.failure(MacVMError("\(bundle.name) is a disposable clone: its changes are dropped when it stops, so it cannot be suspended")))
        }
        if let liveSnapshotProblem {
            return completion(.failure(MacVMError("cannot suspend with this configuration: \(liveSnapshotProblem)")))
        }
        guard vm.state == .running || vm.state == .paused else {
            return completion(.failure(MacVMError("guest is not running (\(stateName))")))
        }
        let fm = FileManager.default
        let scratch = bundle.url.appendingPathComponent("suspended.partial")
        try? fm.removeItem(at: scratch)
        do { try fm.createDirectory(at: scratch, withIntermediateDirectories: true) } catch { return completion(.failure(error)) }
        let save = {
            self.vm.saveMachineStateTo(url: scratch.appendingPathComponent("State.vzvmsave")) { saveError in
                DispatchQueue.main.async {
                    if let saveError {
                        try? fm.removeItem(at: scratch)
                        self.vm.resume { _ in }
                        return completion(.failure(MacVMError("saving machine state failed: \(saveError)")))
                    }
                    do {
                        let records = self.shares.filter { $0.name != SharedFolder.toolsShareName }.map(\.record)
                        try JSONEncoder().encode(records).write(to: scratch.appendingPathComponent("shares.json"))
                        try? fm.removeItem(at: self.bundle.suspendedURL)
                        try fm.moveItem(at: scratch, to: self.bundle.suspendedURL)
                    } catch {
                        try? fm.removeItem(at: scratch)
                        self.vm.resume { _ in }
                        return completion(.failure(error))
                    }
                    self.vm.stop { _ in
                        DispatchQueue.main.async {
                            self.finish(nil)
                            completion(.success("suspended — the next start resumes where it left off"))
                        }
                    }
                }
            }
        }
        if vm.state == .paused {
            save()
        } else {
            vm.pause { result in
                DispatchQueue.main.async {
                    if case .failure(let e) = result {
                        try? fm.removeItem(at: scratch)
                        return completion(.failure(MacVMError("pause failed: \(e)")))
                    }
                    save()
                }
            }
        }
    }

    /// Restores the saved state of a suspended VM and runs it.
    func resumeSuspended(completion: @escaping (Error?) -> Void) {
        vm.restoreMachineStateFrom(url: bundle.suspendedStateURL) { error in
            DispatchQueue.main.async {
                if let error { return completion(MacVMError("restoring the suspended state failed: \(error)")) }
                self.vm.resume { result in
                    DispatchQueue.main.async {
                        if case .failure(let error) = result { return completion(error) }
                        try? FileManager.default.removeItem(at: self.bundle.suspendedURL)
                        completion(nil)
                    }
                }
            }
        }
    }

    // MARK: Commands in the guest

    /// Runs argv as root in the guest through the agent; returns the exit
    /// code and combined output.
    func runInGuest(_ argv: [String], timeout: Double = 30,
                    completion: @escaping (Result<(Int32, String), Error>) -> Void) {
        connectToAgent { result in
            switch result {
            case .failure(let e): completion(.failure(e))
            case .success(let connection):
                DispatchQueue.global().async {
                    let channel = LineChannel(fd: connection.fileDescriptor, ownsDescriptor: false)
                    var output = ""
                    var outcome: Result<(Int32, String), Error> = .failure(MacVMError("guest agent closed the connection"))
                    do {
                        try channel.send(AgentRequest(op: .exec, exec: ExecRequest(argv: argv, timeout: timeout)))
                        while let frame = try? channel.receive(Frame.self) {
                            if frame.kind == .stdout || frame.kind == .stderr {
                                if let d = frame.data, let t = String(data: d, encoding: .utf8) { output += t }
                            } else if frame.kind == .exit {
                                outcome = .success((Int32(frame.code ?? 0), output)); break
                            } else if frame.kind == .error {
                                outcome = .failure(MacVMError(frame.message ?? "error")); break
                            }
                        }
                    } catch { outcome = .failure(error) }
                    connection.close()
                    DispatchQueue.main.async { completion(outcome) }
                }
            }
        }
    }

    /// Sets the guest's DNS servers on every network service (nil or empty:
    /// back to what DHCP provides).
    /// Sets the guest's computer, local host and host names.
    func applyHostname(_ name: String, completion: @escaping (Error?) -> Void) {
        guard VMOps.isHostname(name) else { return completion(MacVMError("invalid computer name \"\(name)\"")) }
        let script = settings.usesGenericPlatform ? LinuxGuest.hostnameScript(name, os: settings.os)
            : "scutil --set ComputerName \(name) && scutil --set LocalHostName \(name) && scutil --set HostName \(name)"
        runInGuest(["/bin/sh", "-c", script]) { result in
            switch result {
            case .failure(let e): completion(e)
            case .success(let (code, out)):
                completion(code == 0 ? nil : MacVMError("setting the computer name failed (\(code)): \(out)"))
            }
        }
    }

    func applyDNS(_ servers: [String]?, completion: @escaping (Error?) -> Void) {
        let list = (servers ?? []).isEmpty ? "Empty" : servers!.joined(separator: " ")
        let script = settings.usesGenericPlatform ? LinuxGuest.dnsScript(servers, os: settings.os)
            : "networksetup -listallnetworkservices | tail -n +2 | sed 's/^\\*//' | "
            + "while IFS= read -r s; do networksetup -setdnsservers \"$s\" \(list); done"
        runInGuest(["/bin/sh", "-c", script]) { result in
            switch result {
            case .failure(let e): completion(e)
            case .success(let (code, out)):
                completion(code == 0 ? nil : MacVMError("setting DNS failed (\(code)): \(out)"))
            }
        }
    }

    /// First call asks the guest to shut down; a second call (or a guest
    /// that can't be asked) powers it off.  Returns what happened.
    @discardableResult
    func stop(force: Bool = false) -> String {
        if !force && !stopRequested && vm.canRequestStop {
            stopRequested = true
            do {
                try vm.requestStop()
                return "asked the guest to shut down"
            } catch {
                log("graceful stop failed (\(error)); powering off")
            }
        }
        guard vm.canStop else { return "guest cannot be stopped in state \(stateName)" }
        vm.stop { error in
            DispatchQueue.main.async {
                if let error {
                    log("power-off failed: \(error)")
                } else {
                    self.finish(nil)
                }
            }
        }
        return "powering off"
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        finish(nil)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        finish(error)
    }

    private func finish(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        server?.stop()
        server = nil
        disks?.close()
        disks = nil
        ConsoleRelay.finish(for: bundle)
        lock = nil          // other processes may use the bundle now
        // A disposable clone is gone with its run.
        if bundle.isDisposableClone {
            DisposableRegistry.shared.remove(bundle.name)
            note("disposable clone \(bundle.name) is gone")
        }
        onStateChange?()
        onStop?(error)
    }

    // MARK: Live snapshot

    func saveLiveSnapshot(_ name: String, force: Bool, completion: @escaping (Result<String, Error>) -> Void) {
        if settings.disposable != nil {
            return completion(.failure(MacVMError("\(bundle.name) is a disposable clone: it keeps no state, so it has no snapshots")))
        }
        if let liveSnapshotProblem {
            return completion(.failure(MacVMError("live snapshots unavailable: \(liveSnapshotProblem)")))
        }
        guard !snapshotInProgress else {
            return completion(.failure(MacVMError("a snapshot is already in progress")))
        }
        guard vm.state == .running, vm.canPause else {
            return completion(.failure(MacVMError("guest is not running (\(stateName))")))
        }
        let store = SnapshotStore(bundle: bundle)
        let scratch: URL
        guard let disks else { return completion(.failure(MacVMError("disks are not open"))) }
        do { scratch = try store.begin(name, force: force, disks: disks.images) } catch { return completion(.failure(error)) }
        snapshotInProgress = true
        onStateChange?()

        let done: (Result<String, Error>) -> Void = { result in
            self.snapshotInProgress = false
            self.onStateChange?()
            completion(result)
        }

        vm.pause { pauseResult in
            DispatchQueue.main.async {
                if case .failure(let error) = pauseResult {
                    store.abort(scratch: scratch)
                    return done(.failure(MacVMError("pause failed: \(error)")))
                }
                self.vm.saveMachineStateTo(url: scratch.appendingPathComponent("State.vzvmsave")) { saveError in
                    DispatchQueue.main.async {
                        var outcome: Result<String, Error>
                        if let saveError {
                            store.abort(scratch: scratch)
                            outcome = .failure(MacVMError("saving machine state failed: \(saveError)"))
                        } else {
                            do {
                                try store.commit(name, scratch: scratch, live: true,
                                                 shares: self.shares.filter { $0.name != SharedFolder.toolsShareName }.map(\.record),
                                                 disks: disks.images)
                                outcome = .success("live snapshot \"\(name)\" saved")
                            } catch {
                                store.abort(scratch: scratch)
                                outcome = .failure(error)
                            }
                        }
                        self.vm.resume { resumeResult in
                            DispatchQueue.main.async {
                                if case .failure(let error) = resumeResult {
                                    outcome = .failure(MacVMError("snapshot step finished but resume failed: \(error)"))
                                }
                                done(outcome)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Guest agent

    /// Opens a vsock connection to the guest agent.  The connection object
    /// owns the descriptor: keep it alive while using it, then close() it.
    // MARK: Live mounts

    /// Adds (or replaces) a host folder in the running guest, visible at
    /// "/Volumes/My Shared Files/<name>".  Not persisted unless the caller
    /// also adds it to vm.yaml.
    func mount(_ share: SharedFolder) throws {
        guard share.name != SharedFolder.toolsShareName else { throw MacVMError("\(share.name) is reserved") }
        var next = shares.filter { $0.name != share.name }
        next.append(share)
        try applyShares(next)
    }

    func unmount(_ name: String) throws {
        guard name != SharedFolder.toolsShareName else { throw MacVMError("\(name) is reserved") }
        guard shares.contains(where: { $0.name == name }) else { throw MacVMError("no share named \(name)") }
        try applyShares(shares.filter { $0.name != name })
    }

    private func applyShares(_ next: [SharedFolder]) throws {
        guard let device = vm.directorySharingDevices.first as? VZVirtioFileSystemDevice else {
            throw MacVMError("this VM has no shared-folder device")
        }
        var dirs: [String: VZSharedDirectory] = [:]
        for share in next { dirs[share.name] = VZSharedDirectory(url: share.url, readOnly: share.readOnly) }
        device.share = VZMultipleDirectoryShare(directories: dirs)
        shares = next
    }

    func connectToAgent(completion: @escaping (Result<AgentLink, Error>) -> Void) {
        guard vm.state == .running else {
            return completion(.failure(MacVMError("guest is not running (\(stateName))")))
        }
        // FreeBSD has no stock vsock: its agent listens on TCP on the private
        // network and accepts only the host (see src/guest-agent/freebsd).
        if settings.os == "freebsd" {
            guard let ip = guestIP else {
                return completion(.failure(MacVMError("the guest has no address yet")))
            }
            DispatchQueue.global().async {
                let result = AgentLink.connectTCP(host: ip, port: UInt16(guestAgentPort), timeout: 5)
                DispatchQueue.main.async { completion(result) }
            }
            return
        }
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            return completion(.failure(MacVMError("no vsock device")))
        }
        device.connect(toPort: guestAgentPort) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let connection):
                    completion(.success(AgentLink(vsock: connection)))
                case .failure(let error):
                    completion(.failure(MacVMError("guest agent not reachable (\(error.localizedDescription)); "
                        + "install it in the guest: sudo \"\(SharedFolder(name: SharedFolder.toolsShareName, url: self.bundle.guestToolsURL, readOnly: true).guestPath)/install-agent.sh\"")))
                }
            }
        }
    }
}
