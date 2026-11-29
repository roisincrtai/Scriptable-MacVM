import AppKit
import Foundation
import MacVMWire
import Virtualization

struct ActivityEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let isError: Bool
}

/// UI-facing state and actions for one VM.  Main-thread only.  The UI, the
/// app control socket and the VM's own control socket all act through this
/// object, so whatever automation does is visible in the window.
final class VMController: NSObject, ObservableObject, Identifiable {
    let bundle: VMBundle
    var id: String { bundle.url.path }
    var name: String { bundle.name }

    @Published private(set) var settings: VMSettings?
    @Published private(set) var installed = false
    @Published private(set) var snapshots: [SnapshotMeta] = []
    /// Set when another process (`macvm run`, CLI) owns the VM.
    @Published private(set) var externalOwner: String?
    @Published private(set) var stateName = "stopped"
    @Published private(set) var installPhase: InstallTask.Phase?
    @Published private(set) var ip: String?
    @Published private(set) var agentStatus: String?
    @Published private(set) var agentReachable = false
    @Published private(set) var snapshotInProgress = false
    @Published private(set) var activity: [ActivityEntry] = []
    @Published private(set) var displayOpen = false
    /// Debug mode: automation in control; guest display and controls are view-only.
    @Published private(set) var debugMode = false
    @Published var lastError: String?

    private(set) var session: VMSession?
    private var installTask: InstallTask?
    private var display: GuestDisplayWindow?
    private var installDisplay: GuestDisplayWindow?

    init(bundle: VMBundle) {
        self.bundle = bundle
        super.init()
        reload()
    }

    // MARK: Derived state

    var isRunningHere: Bool { session != nil }
    var isInstalling: Bool { installTask != nil }
    var isBusyElsewhere: Bool { externalOwner != nil && session == nil && installTask == nil }
    var canStart: Bool { installed && session == nil && installTask == nil && externalOwner == nil }
    var canEditHardware: Bool { canStart }
    var liveSnapshotProblem: String? { session?.liveSnapshotProblem }
    var cliPath: String { Bundle.main.executablePath ?? "macvm" }

    var statusLine: String {
        if let installPhase, installTask != nil || !installed {
            switch installPhase {
            case .preparing(let what): return what
            case .downloading(let f, _): return "downloading" + (f.map { " \(Int($0 * 100))%" } ?? "")
            case .installing(let f): return "installing \(Int(f * 100))%"
            case .finished: return "installed"
            case .failed(let msg): return "install failed: \(msg)"
            }
        }
        if let externalOwner { return "in use by \(externalOwner)" }
        if !installed { return "not installed" }
        if snapshotInProgress { return "taking snapshot…" }
        return stateName
    }

    func note(_ text: String, error: Bool = false) {
        activity.append(ActivityEntry(text: text, isError: error))
        if activity.count > 300 { activity.removeFirst(activity.count - 300) }
        if error { lastError = text }
    }

    // MARK: Refresh

    func reload() {
        settings = try? bundle.loadSettings()
        installed = bundle.isInstalled
        snapshots = SnapshotStore(bundle: bundle).list()
        if session == nil && installTask == nil {
            externalOwner = BundleLock.holder(bundle).map { "\($0.purpose) (pid \($0.pid))" }
        } else {
            externalOwner = nil
        }
        stateName = session?.stateName ?? "stopped"
        snapshotInProgress = session?.snapshotInProgress ?? false
        let debug = session?.debugMode ?? false
        if debug != debugMode {
            debugMode = debug
            note(debug ? "debug mode on — automation in control, view only" : "debug mode off — controls unlocked")
        }
        display?.setLocked(debug, message: "Debug mode: automation is controlling \(name). View only.")
    }

    /// Periodic poll: the IP lease and external owners change without events.
    func poll() {
        reload()
        ip = (session != nil) ? settings.flatMap { GuestIP.lookup(macAddress: $0.macAddress) } : nil
    }

    func summary() -> VMSummary {
        var progress: InstallProgress?
        if let phase = installPhase {
            switch phase {
            case .preparing(let what): progress = InstallProgress(phase: "preparing", detail: what, done: false)
            case .downloading(let f, let d): progress = InstallProgress(phase: "downloading", fraction: f, detail: d, done: false)
            case .installing(let f): progress = InstallProgress(phase: "installing", fraction: f, done: false)
            case .finished: progress = InstallProgress(phase: "finished", fraction: 1, done: true)
            case .failed(let m): progress = InstallProgress(phase: "failed", done: true, error: m)
            }
        }
        return VMSummary(name: name, path: bundle.url.path, installed: installed, state: statusLine,
                         runningInApp: isRunningHere, owner: externalOwner, install: progress, ip: ip,
                         lastError: lastError, snapshots: snapshots.map(\.name),
                         cpus: settings?.cpuCount, memoryBytes: settings?.memoryBytes,
                         disks: settings?.diskSizes ?? [])
    }

    // MARK: Install

    func install(options: InstallOptions) {
        guard installTask == nil else { return }
        let task = InstallTask(bundle: bundle, options: options)
        var lastLogged = ""
        task.onUpdate = { [weak self] phase in
            guard let self else { return }
            self.installPhase = phase
            let line: String
            switch phase {
            case .preparing(let what): line = what
            case .downloading(let f, _): line = "downloading restore image" + (f.map { " \(Int($0 * 10) * 10)%" } ?? "")
            case .installing(let f): line = "installing \(Int(f * 10) * 10)%"
            case .finished: line = "macOS installed"
            case .failed(let m): line = "install failed: \(m)"
            }
            if case .installing = phase, self.installDisplay == nil, let vm = task.installingVM {
                self.showInstallDisplay(vm, settings: task.installingSettings)
            }
            if line != lastLogged {
                lastLogged = line
                if case .failed = phase { self.note(line, error: true) } else { self.note(line) }
            }
            if phase.isDone {
                self.installTask = nil
                self.installDisplay?.close()
                self.installDisplay = nil
                self.reload()
            }
        }
        installTask = task
        installPhase = .preparing("starting")
        note("install started (\(options.cpus) CPUs, \(options.memoryGB) GB RAM, \(options.diskGB) GB disk0.qcow2)")
        task.start()
    }

    func cancelInstall() {
        installTask?.cancel()
    }

    // MARK: Run

    /// - Parameter debug: start in debug mode (automation in control: the
    ///   display and controls are view-only).  The CLI starts VMs this way.
    func start(recovery: Bool = false, resumingSnapshot: String? = nil, debug: Bool = false,
               completion: ((Error?) -> Void)? = nil) {
        guard session == nil else {
            completion?(MacVMError("\(name) is already running"))
            return
        }
        lastError = nil
        do {
            let session = try VMSession(bundle: bundle, restoringSnapshot: resumingSnapshot)
            session.onStateChange = { [weak self] in self?.reload() }
            session.onActivity = { [weak self] text, isError in self?.note(text, error: isError) }
            session.requestDisplay = { [weak self] in self?.showDisplay() }
            session.disks?.onError = { [weak self] message in
                DispatchQueue.main.async { self?.note(message, error: true) }
            }
            session.onStop = { [weak self] error in
                guard let self else { return }
                self.session = nil
                self.agentReachable = false
                self.agentStatus = nil
                self.display?.close()
                self.display = nil
                self.displayOpen = false
                self.debugMode = false
                if let error { self.note("guest stopped with error: \(error)", error: true) } else { self.note("guest stopped") }
                self.reload()
            }
            session.debugMode = debug
            self.session = session
            showDisplay(activate: !debug)
            let done: (Error?) -> Void = { [weak self] error in
                guard let self else { return }
                if let error {
                    self.note("start failed: \(error)", error: true)
                    self.display?.close()
                    self.display = nil
                    self.session = nil
                } else {
                    self.note(resumingSnapshot.map { "resumed live snapshot \"\($0)\"" }
                              ?? (recovery ? "started in macOS Recovery" : "started"))
                }
                self.reload()
                completion?(error)
            }
            if let snap = resumingSnapshot {
                session.resumeLiveSnapshot(snap, completion: done)
            } else {
                session.start(recovery: recovery, completion: done)
            }
            reload()
        } catch {
            note("\(error)", error: true)
            reload()
            completion?(error)
        }
    }

    @discardableResult
    func stop(force: Bool = false) -> String {
        guard let session else { return "\(name) is not running" }
        let message = session.stop(force: force)
        note(message)
        return message
    }

    // MARK: Display windows (AppKit, so automation can open them any time)

    /// Shows the running guest.  `activate: false` brings the window to the
    /// front without taking keyboard focus (automation-started VMs).
    func showDisplay(activate: Bool = true) {
        guard let session else { return }
        if let display {
            display.show(activate: activate)
            return
        }
        let s = session.settings
        let window = GuestDisplayWindow(vm: session.vm, title: name, pixelWidth: s.displayWidth, pixelHeight: s.displayHeight)
        window.onTakeControl = { [weak self] in
            self?.session?.debugMode = false
        }
        window.onClose = { [weak self] in
            // Closing the display leaves the guest running; Show Display reopens it.
            self?.display = nil
            self?.displayOpen = false
        }
        display = window
        session.displayView = window.view
        window.setLocked(session.debugMode, message: "Debug mode: automation is controlling \(name). View only.")
        displayOpen = true
        window.show(activate: activate)
    }

    /// The installer has no interactive UI; its display is always view-only.
    private func showInstallDisplay(_ vm: VZVirtualMachine, settings: VMSettings?) {
        let window = GuestDisplayWindow(vm: vm, title: "\(name) — installing macOS",
                                        pixelWidth: settings?.displayWidth ?? 1920,
                                        pixelHeight: settings?.displayHeight ?? 1200)
        window.setLocked(true, message: "Installing macOS. View only.", allowTakeControl: false)
        window.shouldClose = { false }              // stays up until the install ends
        installDisplay = window
        window.show(activate: false)
    }

    /// Debug mode on/off for the running guest (automation or the human's
    /// confirmed Take Control).
    func setDebugMode(_ on: Bool) {
        session?.debugMode = on
        reload()
    }

    // MARK: Guest agent

    func checkAgent() {
        guard let session else { return }
        agentStatus = "checking…"
        session.connectToAgent { [weak self] result in
            switch result {
            case .failure:
                self?.agentReachable = false
                self?.agentStatus = "not reachable — install it in the guest (see below)"
            case .success(let connection):
                DispatchQueue.global().async {
                    let channel = LineChannel(fd: connection.fileDescriptor, ownsDescriptor: false)
                    var text = "no reply"
                    var ok = false
                    if (try? channel.send(AgentRequest(op: .ping))) != nil,
                       let frame = try? channel.receive(Frame.self) {
                        text = frame.message ?? "agent"
                        ok = true
                    }
                    connection.close()
                    DispatchQueue.main.async {
                        self?.agentReachable = ok
                        self?.agentStatus = text
                    }
                }
            }
        }
    }

    // MARK: Snapshots

    func saveSnapshot(name snap: String, live: Bool, force: Bool = false,
                      completion: ((Result<String, Error>) -> Void)? = nil) {
        lastError = nil
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            switch result {
            case .success(let m): self?.note(m)
            case .failure(let e): self?.note("snapshot failed: \(e)", error: true)
            }
            self?.reload()
            completion?(result)
        }
        if let session {
            guard live else {
                return finish(.failure(MacVMError("\(name) is running: take a live snapshot, or stop it first")))
            }
            note("live snapshot \"\(snap)\"…")
            session.saveLiveSnapshot(snap, force: force, completion: finish)
            return
        }
        if live { return finish(.failure(MacVMError("\(name) is not running: live snapshots need a running guest"))) }
        note("disk snapshot \"\(snap)\"…")
        do {
            try VMOps.saveSnapshot(bundle, name: snap, force: force)
            finish(.success("disk snapshot \"\(snap)\" saved"))
        } catch {
            finish(.failure(error))
        }
    }

    func restoreSnapshot(_ snap: String) throws -> String {
        guard session == nil else { throw MacVMError("stop \(name) first (or Resume a live snapshot from stopped)") }
        do {
            let meta = try VMOps.restoreSnapshot(bundle, name: snap)
            let message = "restored \"\(snap)\"" + (meta.live ? " (live: Resume continues from its memory state)" : "")
            note(message)
            reload()
            return message
        } catch {
            note("restore failed: \(error)", error: true)
            throw error
        }
    }

    func deleteSnapshot(_ snap: String) throws {
        do {
            try VMOps.deleteSnapshot(bundle, name: snap, disks: session?.disks?.images)
            note("deleted snapshot \"\(snap)\"")
        } catch {
            note("delete failed: \(error)", error: true)
            throw error
        }
        reload()
    }

    // MARK: Settings

    func setHardware(_ change: VMOps.HardwareChange) throws -> String {
        guard session == nil else { throw MacVMError("stop \(name) first") }
        let s = try VMOps.setHardware(bundle, change)
        let message = "\(s.cpuCount) CPUs, \(formatBytes(s.memoryBytes)) RAM, display \(s.displayWidth)x\(s.displayHeight)"
        note("settings: " + message)
        reload()
        return message
    }

    func addDisk(gigabytes: Int) throws -> Int {
        guard session == nil else { throw MacVMError("stop \(name) first") }
        let index = try VMOps.addDisk(bundle, gigabytes: gigabytes)
        note("added disk\(index).qcow2 (\(gigabytes) GB)")
        reload()
        return index
    }

    func addShare(spec: String) throws -> String {
        let share = try VMOps.addShare(bundle, spec: spec)
        let message = "share \(share.name) → \(share.url.path)\(share.readOnly ? " (ro)" : "")"
            + (session != nil ? "; applies at next boot" : "")
        note(message)
        reload()
        return message
    }

    func addShare(url: URL, readOnly: Bool) {
        var name = url.lastPathComponent.replacingOccurrences(of: "=", with: "-")
        let existing = Set((settings?.shares ?? []).map(\.name))
        var n = 2
        while existing.contains(name) || name == SharedFolder.toolsShareName {
            name = "\(url.lastPathComponent)-\(n)"
            n += 1
        }
        do { _ = try addShare(spec: "\(name)=\(url.path)\(readOnly ? ":ro" : "")") } catch { note("\(error)", error: true) }
    }

    func removeShare(_ shareName: String) throws {
        try VMOps.removeShare(bundle, name: shareName)
        note("removed share \(shareName)")
        reload()
    }

    func setShareReadOnly(_ shareName: String, _ readOnly: Bool) {
        guard let share = settings?.shares?.first(where: { $0.name == shareName }) else { return }
        do { _ = try addShare(spec: "\(share.name)=\(share.path)\(readOnly ? ":ro" : "")") } catch { note("\(error)", error: true) }
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([bundle.url])
    }

    func moveToTrash() -> Bool {
        guard session == nil, installTask == nil, externalOwner == nil else { return false }
        do {
            try FileManager.default.trashItem(at: bundle.url, resultingItemURL: nil)
            return true
        } catch {
            note("\(error)", error: true)
            return false
        }
    }
}
