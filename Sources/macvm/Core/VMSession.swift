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
        didSet { displayView?.locked = debugMode }
    }
    /// Debug mode: automation is in control, so the display ignores the
    /// human's keyboard and mouse and the app's controls are view-only.
    var debugMode = false {
        didSet {
            displayView?.locked = debugMode
            onStateChange?()
        }
    }
    /// Asks the owner to show a display window (app: opens one).  nil when
    /// the owner can't (headless `macvm run`).
    var requestDisplay: (() -> Void)?
    /// Called once on the main queue when the guest has stopped.
    var onStop: ((Error?) -> Void)?

    private(set) var snapshotInProgress = false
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
        let shares = effectiveShares(bundle: bundle, settings: settings,
                                     extra: restoringSnapshot == nil ? extraShares : [])
        let config = try makeConfiguration(bundle: bundle, settings: settings, shares: shares,
                                           storage: try disks.storageDevices())
        var problem: String?
        do { try config.validateSaveRestoreSupport() } catch { problem = "\(error)" }

        self.bundle = bundle
        self.settings = settings
        self.shares = shares
        self.lock = lock
        self.disks = disks
        self.liveSnapshotProblem = problem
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
            DispatchQueue.main.async { completion(error) }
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
        lock = nil          // other processes may use the bundle now
        onStateChange?()
        onStop?(error)
    }

    // MARK: Live snapshot

    func saveLiveSnapshot(_ name: String, force: Bool, completion: @escaping (Result<String, Error>) -> Void) {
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

    func connectToAgent(completion: @escaping (Result<VZVirtioSocketConnection, Error>) -> Void) {
        guard vm.state == .running else {
            return completion(.failure(MacVMError("guest is not running (\(stateName))")))
        }
        guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
            return completion(.failure(MacVMError("no vsock device")))
        }
        device.connect(toPort: guestAgentPort) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let connection):
                    completion(.success(connection))
                case .failure(let error):
                    completion(.failure(MacVMError("guest agent not reachable (\(error.localizedDescription)); "
                        + "install it in the guest: sudo \"\(SharedFolder(name: SharedFolder.toolsShareName, url: self.bundle.guestToolsURL, readOnly: true).guestPath)/install-agent.sh\"")))
                }
            }
        }
    }
}
