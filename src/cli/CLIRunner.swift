import AppKit
import Foundation
import Virtualization

/// `macvm run`: boots a guest in this process, in a window (or headless).
/// The per-VM control socket is up either way, so `macvm exec/status/stop/
/// snapshot/screenshot/…` work against it.
final class CLIRunner: NSObject {
    struct Options {
        var headless = false
        var recovery = false
        var debug = false
        var restore: String?
        var extraShares: [SharedFolder] = []
    }

    private let bundle: VMBundle
    private let options: Options
    private var session: VMSession?
    private var display: GuestDisplayWindow?
    private var signalSources: [DispatchSourceSignal] = []

    init(bundle: VMBundle, options: Options) {
        self.bundle = bundle
        self.options = options
    }

    func run() -> Never {
        LogFiles.setProcessLog(Library.logsDirectory.appendingPathComponent("run.log"))
        DispatchQueue.main.async { self.boot() }
        if options.headless {
            dispatchMain()
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.run()
        exit(0)
    }

    private func boot() {
        PrivateNetwork.frameworkNATFallback = true
        let session: VMSession
        do {
            session = try VMSession(bundle: bundle, extraShares: options.extraShares,
                                    restoringSnapshot: options.restore)
        } catch {
            log("\(error)")
            exit(1)
        }
        self.session = session
        session.debugMode = options.debug
        session.onActivity = { text, isError in log((isError ? "error: " : "") + text) }
        session.onStateChange = { [weak self] in
            guard let self, let session = self.session else { return }
            self.display?.setDebug(session.debugMode, humanControl: session.humanControl, name: self.bundle.name)
        }
        session.disks?.onError = { log("disk: \($0)") }
        session.onStop = { error in
            if let error {
                log("guest stopped with error: \(error)")
                exit(1)
            }
            log("guest stopped")
            exit(0)
        }

        // SIGINT (Ctrl-C): ask the guest to shut down; again to power off.
        // SIGTERM / SIGHUP (kill, closed terminal, test harnesses): power the
        // guest off at once through the framework and exit cleanly, so the
        // framework's VM process ends normally instead of being killed with
        // this one (no crash report on the host).  To the guest it is still
        // a sudden power loss.  SIGKILL cannot be caught: never use it on
        // `macvm run` -- use `kill -TERM` or `macvm stop --force`.
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                guard let session = self?.session else { exit(0) }
                if sig == SIGINT {
                    log(session.stop() + " (again to power off)")
                } else {
                    log(session.stop(force: true))
                    // If the framework never reports the stop, leave anyway.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
                }
            }
            source.resume()
            signalSources.append(source)
        }

        if !options.headless { makeWindow(session) }
        // Forwards go to the private network: only its owner applies them.
        if PrivateNetwork.shared.isActive { PortForwarder.shared.start() }

        let started: (Error?) -> Void = { error in
            if let error {
                log("start failed: \(explainStartError(error, bundle: self.bundle))")
                exit(1)
            }
            self.printHints(session)
        }
        if let snap = options.restore {
            log("resuming live snapshot \"\(snap)\"…")
            session.resumeLiveSnapshot(snap, completion: started)
        } else {
            session.start(recovery: options.recovery, completion: started)
        }
    }

    private func printHints(_ session: VMSession) {
        let name = bundle.name
        log("\(name) \(options.recovery ? "started in macOS Recovery" : "running")"
            + (options.headless ? " (headless)" : "") + (options.debug ? " in debug mode" : ""))
        log("control socket: \(bundle.controlSocketPath)")
        for share in session.shares {
            log("share \(share.name) → guest:\(share.guestPath)\(share.readOnly ? " (ro)" : "")")
        }
        log("try: macvm exec \(name) -- sw_vers      macvm screenshot \(name)")
        log("Ctrl-C asks the guest to shut down; twice powers it off")
    }

    private func makeWindow(_ session: VMSession) {
        let s = session.settings
        let window = GuestDisplayWindow(vm: session.vm,
                                        title: "macvm — \(bundle.name)" + (options.recovery ? " (Recovery)" : ""),
                                        pixelWidth: s.displayWidth, pixelHeight: s.displayHeight)
        window.onTakeControl = { [weak self] in self?.session?.humanControl = true }
        window.onReleaseControl = { [weak self] in self?.session?.humanControl = false }
        window.shouldClose = { [weak self] in
            if let session = self?.session { log(session.stop()) }
            return false
        }
        session.displayView = window.view
        window.setDebug(session.debugMode, humanControl: session.humanControl, name: bundle.name)
        window.show(activate: false)        // started from a shell: never take focus
        display = window
    }
}
