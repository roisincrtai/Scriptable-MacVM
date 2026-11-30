import Darwin
import Foundation
import MacVMWire
import Virtualization

// Per-VM control socket (VMBundle.controlSocketPath), served by whichever
// process runs the VM (MacVM.app or `macvm run`).  Drives a running guest
// without any UI:
//
//   {"cmd":"status"}                                -> ControlReply.status
//   {"cmd":"ping"}                                  -> agent hello
//   {"cmd":"stop","force":false}
//   {"cmd":"snapshot","name":"x","force":false}     (live snapshot)
//   {"cmd":"screenshot"}                            -> ControlReply.data (PNG)
//   {"cmd":"input","input":{...InputAction}}        keyboard / mouse
//   {"cmd":"debug","enabled":true}                  debug mode: human input locked
//   {"cmd":"mount","name":"N=/host/path[:ro]"}      live host folder → /Volumes/My Shared Files/N
//   {"cmd":"unmount","name":"N"}
//   {"cmd":"run","script":[ScriptStep…],"ocr":true,"shot":true,"scale":0.5}
//                                                   many actions in one round trip; returns
//                                                   a log, the screen's text and/or a screenshot
//   {"cmd":"exec","exec":{...ExecRequest}}          -> agent Frames relayed verbatim
//
// One request per connection, newline-delimited JSON (MacVMWire.LineChannel).
// Every action is reported through VMSession.onActivity, so the app's
// Activity log shows what automation did.

struct ControlRequest: Codable {
    enum Command: String, Codable { case status, ping, stop, snapshot, screenshot, input, exec, debug, mount, unmount, run, stackshot, ioreg, pause, resume, suspend }
    var cmd: Command
    var exec: ExecRequest?
    var input: InputAction?
    var name: String?
    var force: Bool?
    var enabled: Bool?
    var script: [ScriptStep]?
    var ocr: Bool?
    var shot: Bool?
    var scale: Double?
}

struct ControlStatus: Codable {
    var name: String
    var bundle: String
    var state: String
    var pid: Int32
    var uptimeSeconds: Int
    var ip: String?
    var agent: String?
    var agentError: String?
    var display: String?
    var debugMode: Bool
    /// In debug mode, the human has taken control (nil from older servers).
    var humanControl: Bool?
    var liveSnapshots: Bool
    var liveSnapshotProblem: String?
    var snapshotInProgress: Bool
    var shares: [ShareRecord]
    var cpus: Int
    var memoryBytes: UInt64
}

struct ControlReply: Codable {
    var ok: Bool
    var message: String?
    var status: ControlStatus?
    var data: Data?
    var lines: [OCRLine]?
    var log: [String]?
}

final class ControlServer {
    private weak var session: VMSession?
    private var server: UnixServer?

    init(session: VMSession) {
        self.session = session
    }

    func start() {
        guard let path = session?.bundle.controlSocketPath else { return }
        let server = UnixServer(path: path) { [weak self] fd in self?.serve(fd) }
        do {
            try server.start()
            self.server = server
        } catch {
            log("control socket: \(error)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // MARK: Requests (each on its own thread)

    private func serve(_ fd: Int32) {
        let client = LineChannel(fd: fd)
        do {
            guard let request = try client.receive(ControlRequest.self) else { return }
            switch request.cmd {
            case .status:
                try client.send(ControlReply(ok: true, status: status()))
            case .stackshot, .ioreg:
                let isReg = request.cmd == .ioreg
                _ = onMain { $0.note(isReg ? "ioreg \(request.name ?? "")" : "stackshot") }
                switch agentData(isReg ? AgentRequest(op: .ioreg, message: request.name) : AgentRequest(op: .stackshot)) {
                case .success(let data): try client.send(ControlReply(ok: true, message: "\(data.count) bytes", data: data))
                case .failure(let error): try client.send(ControlReply(ok: false, message: "\(error)"))
                }
            case .ping:
                switch agentHello() {
                case .success(let hello): try client.send(ControlReply(ok: true, message: hello))
                case .failure(let error): try client.send(ControlReply(ok: false, message: "\(error)"))
                }
            case .stop:
                // A power-button request can sit behind a dialog in the guest;
                // when the agent is there, a plain `shutdown` is the reliable way.
                if request.force != true, agentShutdown() {
                    _ = onMain { s in s.note("stop: guest agent is shutting the guest down") }
                    try client.send(ControlReply(ok: true, message: "guest is shutting down"))
                    break
                }
                let message = onMain { s -> String in
                    let m = s.stop(force: request.force ?? false)
                    s.note("stop\(request.force == true ? " --force" : ""): \(m)")
                    return m
                } ?? "no session"
                try client.send(ControlReply(ok: true, message: message))
            case .pause, .resume:
                let pause = request.cmd == .pause
                let error: Error?? = onMainAsync(timeout: 60) { s, done in
                    let finish: (Error?) -> Void = { e in
                        s.note(e.map { "\(pause ? "pause" : "resume") failed: \($0)" } ?? (pause ? "paused" : "resumed"), error: e != nil)
                        done(e)
                    }
                    if pause { s.pause(completion: finish) } else { s.resume(completion: finish) }
                }
                switch error {
                case .some(.none): try client.send(ControlReply(ok: true, message: pause ? "paused" : "resumed"))
                case .some(.some(let e)): try client.send(ControlReply(ok: false, message: "\(e)"))
                case .none: try client.send(ControlReply(ok: false, message: "timed out"))
                }
            case .suspend:
                let result: Result<String, Error>? = onMainAsync(timeout: 600) { s, done in
                    s.note("suspending…")
                    s.suspend { r in done(r) }
                }
                switch result {
                case .success(let m): try client.send(ControlReply(ok: true, message: m))
                case .failure(let e): try client.send(ControlReply(ok: false, message: "\(e)"))
                case .none: try client.send(ControlReply(ok: false, message: "timed out"))
                }
            case .snapshot:
                try client.send(liveSnapshot(name: request.name ?? "", force: request.force ?? false))
            case .screenshot:
                try client.send(screenshot())
            case .mount, .unmount:
                let spec = request.name ?? ""
                let result: Result<String, Error> = onMain { s -> Result<String, Error> in
                    do {
                        if request.cmd == .mount {
                            let share = try SharedFolder.parse(spec)
                            try s.mount(share)
                            let m = "mounted \(share.url.path) at \(share.guestPath)\(share.readOnly ? " (read-only)" : "")"
                            s.note(m)
                            return .success(m)
                        }
                        try s.unmount(spec)
                        s.note("unmounted \(spec)")
                        return .success("unmounted \(spec)")
                    } catch {
                        s.note("\(request.cmd.rawValue) failed: \(error)", error: true)
                        return .failure(error)
                    }
                } ?? .failure(MacVMError("no session"))
                switch result {
                case .success(let m): try client.send(ControlReply(ok: true, message: m))
                case .failure(let e): try client.send(ControlReply(ok: false, message: "\(e)"))
                }
            case .run:
                try client.send(runScript(request))
            case .debug:
                let on = request.enabled ?? true
                let message: String = onMain { s -> String in
                    s.debugMode = on
                    if on { s.humanControl = false }     // automation takes control back
                    let m = on ? "debug mode on: display and controls are view-only" : "debug mode off: human control restored"
                    s.note(m)
                    return m
                } ?? "no session"
                try client.send(ControlReply(ok: true, message: message))
            case .input:
                guard let input = request.input else {
                    return try client.send(ControlReply(ok: false, message: "input request without action"))
                }
                try client.send(perform(input))
            case .exec:
                guard let exec = request.exec else {
                    return try client.send(Frame(kind: .error, message: "exec request without payload"))
                }
                relayExec(exec, to: client)
            }
        } catch {
            try? client.send(ControlReply(ok: false, message: "\(error)"))
        }
    }

    /// Runs `body` on the main queue and waits for its result.
    private func onMain<T>(_ body: @escaping (VMSession) -> T) -> T? {
        var result: T?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            if let session = self.session { result = body(session) }
            done.signal()
        }
        done.wait()
        return result
    }

    /// Runs an asynchronous `body` on the main queue and waits for it to
    /// call back (or `timeout` seconds).
    private func onMainAsync<T>(timeout: Double, _ body: @escaping (VMSession, @escaping (T) -> Void) -> Void) -> T? {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let session = self.session else { done.signal(); return }
            body(session) { value in
                box.set(value)
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + timeout)
        return box.get()
    }

    private func status() -> ControlStatus? {
        let base: ControlStatus? = onMain { s in
            var display: String?
            if let view = s.displayView, let window = view.window {
                let scale = window.backingScaleFactor
                display = "\(Int(view.bounds.width * scale))x\(Int(view.bounds.height * scale)) px"
            }
            return ControlStatus(name: s.bundle.name, bundle: s.bundle.url.path, state: s.stateName,
                                 pid: getpid(), uptimeSeconds: Int(Date().timeIntervalSince(s.startedAt)),
                                 ip: s.guestIP, agent: nil, agentError: nil, display: display,
                                 debugMode: s.debugMode,
                                 humanControl: s.humanControl,
                                 liveSnapshots: s.liveSnapshotProblem == nil,
                                 liveSnapshotProblem: s.liveSnapshotProblem,
                                 snapshotInProgress: s.snapshotInProgress,
                                 shares: s.shares.map(\.record),
                                 cpus: s.settings.cpuCount, memoryBytes: s.settings.memoryBytes)
        }
        guard var status = base else { return nil }
        switch agentHello() {
        case .success(let hello): status.agent = hello
        case .failure(let error): status.agentError = "\(error)"
        }
        return status
    }

    private func liveSnapshot(name: String, force: Bool) -> ControlReply {
        onMainAsync(timeout: 3600) { (s, reply: @escaping (ControlReply) -> Void) in
            s.note("live snapshot \"\(name)\"…")
            s.saveLiveSnapshot(name, force: force) { result in
                switch result {
                case .success(let message):
                    s.note(message)
                    reply(ControlReply(ok: true, message: message))
                case .failure(let error):
                    s.note("snapshot failed: \(error)", error: true)
                    reply(ControlReply(ok: false, message: "\(error)"))
                }
            }
        } ?? ControlReply(ok: false, message: "no session or timed out")
    }

    // MARK: Display

    /// Waits up to 5 s for a visible display view, asking the owner once to
    /// open one.
    private func waitForDisplay() -> Bool {
        let deadline = Date().addingTimeInterval(5)
        var asked = false
        while Date() < deadline {
            let ready: Bool = onMain { s in
                if s.displayView?.window?.isVisible == true { return true }
                if !asked { s.requestDisplay?() }
                return false
            } ?? false
            if ready { return true }
            asked = true
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    private func screenshot() -> ControlReply {
        guard waitForDisplay() else {
            return ControlReply(ok: false, message: "no display (headless run?) — use MacVM.app or `macvm run` without --headless")
        }
        let result: Result<Data, Error>? = onMainAsync(timeout: 15) { s, reply in
            guard let view = s.displayView else { return reply(.failure(MacVMError("display closed"))) }
            GuestDisplay.screenshot(of: view, completion: reply)
        }
        switch result {
        case .success(let png):
            let size = NSBitmapImageRep(data: png).map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? "?"
            _ = onMain { $0.note("screenshot \(size)") }
            return ControlReply(ok: true, message: size, data: png)
        case .failure(let error):
            return ControlReply(ok: false, message: "\(error)")
        case nil:
            return ControlReply(ok: false, message: "screenshot timed out")
        }
    }

    private func perform(_ input: InputAction) -> ControlReply {
        guard waitForDisplay() else {
            return ControlReply(ok: false, message: "no display (headless run?) — keyboard and mouse go through the display window")
        }
        let result: Result<String, Error>? = onMain { s in
            guard let view = s.displayView else { return .failure(MacVMError("display closed")) }
            do {
                let message = try GuestDisplay.perform(input, on: view)
                s.note(message)
                return .success(message)
            } catch {
                s.note("\(input.kind.rawValue) failed: \(error)", error: true)
                return .failure(error)
            }
        }
        switch result {
        case .success(let message): return ControlReply(ok: true, message: message)
        case .failure(let error): return ControlReply(ok: false, message: "\(error)")
        case nil: return ControlReply(ok: false, message: "no session")
        }
    }

    // MARK: Scripts

    private func runScript(_ request: ControlRequest) -> ControlReply {
        guard waitForDisplay() else {
            return ControlReply(ok: false, message: "no display (headless run?)")
        }
        let viewProvider: () -> GuestDisplayView? = { [weak self] in self?.session?.displayView }
        var log: [String] = []
        func fail(_ message: String) -> ControlReply {
            _ = onMain { $0.note("script failed: \(message)", error: true) }
            return ControlReply(ok: false, message: message, log: log)
        }
        func act(_ input: InputAction) -> String? {
            let r: Result<String, Error>? = onMain { s in
                guard let view = s.displayView else { return .failure(MacVMError("display closed")) }
                do {
                    let m = try GuestDisplay.perform(input, on: view)
                    s.note(m)
                    return .success(m)
                } catch { return .failure(error) }
            }
            switch r {
            case .success(let m): log.append(m); return nil
            case .failure(let e): return "\(e)"
            case nil: return "no session"
            }
        }
        for step in request.script ?? [] {
            switch step.op {
            case .input:
                guard let input = step.input else { return fail("input step without an action") }
                if let error = act(input) { return fail(error) }
            case .wait:
                Thread.sleep(forTimeInterval: min(max(step.seconds ?? 0.5, 0), 600))
            case .settle:
                let waited = settle(timeout: step.seconds ?? 15, view: viewProvider)
                log.append(String(format: "settled after %.1fs", waited))
            case .clickText, .waitText:
                guard let text = step.text, !text.isEmpty else { return fail("\(step.op.rawValue) needs text") }
                let deadline = Date().addingTimeInterval(step.seconds ?? 15)
                var lastLines: [OCRLine] = []
                var found: OCRLine?
                while found == nil {
                    if let image = Automation.capture(viewProvider) {
                        lastLines = Automation.recognize(image)
                        found = Automation.find(text, in: lastLines, index: step.index ?? 0)
                    }
                    if found == nil {
                        if Date() > deadline {
                            if step.optional == true { break }
                            let seen = lastLines.prefix(12).map(\.text).joined(separator: " | ")
                            return fail("\"\(text)\" not found on screen (it shows: \(seen))")
                        }
                        Thread.sleep(forTimeInterval: 0.4)
                    }
                }
                guard let match = found else { log.append("\"\(text)\" not on screen; skipped"); continue }
                if step.op == .clickText {
                    if let error = act(InputAction(kind: .click, x: Double(match.x), y: Double(match.y))) { return fail(error) }
                    log[log.count - 1] = "clicked \"\(match.text)\" at \(match.x),\(match.y)"
                } else {
                    log.append("found \"\(match.text)\" at \(match.x),\(match.y)")
                }
            case .typeSecret:
                let which = step.text ?? "password"
                let account: GuestAccount?? = onMain { s in try? s.bundle.loadSettings().guestAccount }
                guard let acct = account ?? nil else { return fail("no guest account in vm.yaml") }
                if let error = act(InputAction(kind: .type, text: which == "user" ? acct.user : acct.password)) { return fail(error) }
                log[log.count - 1] = "typed the account \(which == "user" ? "name" : "password")"
            case .unlock:
                // A key press wakes a sleeping display; Shift alone types nothing.
                if let error = act(InputAction(kind: .key, keys: "shift")) { return fail(error) }
                log.removeLast()
                Thread.sleep(forTimeInterval: 1.5)
                var field: OCRLine?
                if let image = Automation.capture(viewProvider) {
                    field = Automation.find("Enter Password", in: Automation.recognize(image))
                }
                guard let field else { log.append("not locked"); continue }
                let account: GuestAccount?? = onMain { s in try? s.bundle.loadSettings().guestAccount }
                guard let acct = account ?? nil else { return fail("locked, and no guest account in vm.yaml") }
                for input in [InputAction(kind: .click, x: Double(field.x), y: Double(field.y)),
                              InputAction(kind: .type, text: acct.password),
                              InputAction(kind: .key, keys: "return")] {
                    if let error = act(input) { return fail(error) }
                    log.removeLast()
                    Thread.sleep(forTimeInterval: 0.4)
                }
                Thread.sleep(forTimeInterval: 2.5)
                log.append("unlocked")
            }
        }
        var reply = ControlReply(ok: true, log: log)
        if request.ocr == true || request.shot == true {
            guard let image = Automation.capture(viewProvider) else { return fail("screen capture failed") }
            if request.ocr == true { reply.lines = Automation.recognize(image) }
            if request.shot == true { reply.data = image.png(scale: request.scale ?? 1) }
            reply.message = "\(image.width)x\(image.height)"
        }
        return reply
    }

    /// Waits until consecutive captures stop changing; returns seconds waited.
    private func settle(timeout: Double, view: @escaping () -> GuestDisplayView?) -> Double {
        let start = Date()
        var previous: [UInt8] = []
        var stableCount = 0
        Thread.sleep(forTimeInterval: 0.25)
        while Date().timeIntervalSince(start) < timeout {
            guard let image = Automation.capture(view) else { break }
            let fp = Automation.fingerprint(image)
            if !previous.isEmpty && Automation.difference(previous, fp) < 0.002 {
                stableCount += 1
                if stableCount >= 3 { break }
            } else {
                stableCount = 0
            }
            previous = fp
            Thread.sleep(forTimeInterval: 0.2)
        }
        return Date().timeIntervalSince(start)
    }

    // MARK: Guest agent

    private func openAgent() -> Result<(VZVirtioSocketConnection, LineChannel), Error> {
        let result: Result<VZVirtioSocketConnection, Error>? = onMainAsync(timeout: 15) { s, reply in
            s.connectToAgent(completion: reply)
        }
        switch result {
        case .success(let connection):
            return .success((connection, LineChannel(fd: connection.fileDescriptor, ownsDescriptor: false)))
        case .failure(let error):
            return .failure(error)
        case nil:
            return .failure(MacVMError("timed out connecting to the guest agent"))
        }
    }

    /// Asks the guest agent to run `shutdown -h now`; false when there is no agent.
    private func agentShutdown() -> Bool {
        guard case .success(let (connection, channel)) = openAgent() else { return false }
        defer { connection.close() }
        do {
            try channel.send(AgentRequest(op: .exec, exec: ExecRequest(argv: ["/sbin/shutdown", "-h", "now"], timeout: 20)))
            // The hello frame proves the agent took the request; the guest
            // may go down before the command's exit frame arrives.
            return try channel.receive(Frame.self) != nil
        } catch {
            return false
        }
    }

    private func agentHello() -> Result<String, Error> {
        switch openAgent() {
        case .failure(let error):
            return .failure(error)
        case .success(let (connection, channel)):
            defer { connection.close() }
            do {
                try channel.send(AgentRequest(op: .ping))
                guard let frame = try channel.receive(Frame.self) else {
                    return .failure(MacVMError("agent closed the connection"))
                }
                return .success(frame.message ?? "agent")
            } catch {
                return .failure(error)
            }
        }
    }

    /// Sends a data-returning request (stackshot, ioreg) to the agent and
    /// collects its stdout frames.
    private func agentData(_ request: AgentRequest) -> Result<Data, Error> {
        switch openAgent() {
        case .failure(let error):
            return .failure(error)
        case .success(let (connection, channel)):
            defer { connection.close() }
            do {
                try channel.send(request)
                var data = Data()
                while let frame = try channel.receive(Frame.self) {
                    switch frame.kind {
                    case .stdout: data.append(frame.data ?? Data())
                    case .exit: return .success(data)
                    case .error: return .failure(MacVMError(frame.message ?? "\(request.op.rawValue) failed"))
                    default: continue
                    }
                }
                return .failure(MacVMError("agent closed the connection"))
            } catch {
                return .failure(error)
            }
        }
    }

    private func relayExec(_ exec: ExecRequest, to client: LineChannel) {
        let shown = (exec.user.map { "[\($0)] " } ?? "") + exec.argv.joined(separator: " ")
        _ = onMain { $0.note("exec \(shown)") }

        let connection: VZVirtioSocketConnection
        let guest: LineChannel
        switch openAgent() {
        case .failure(let error):
            _ = onMain { $0.note("exec failed: \(error)", error: true) }
            try? client.send(Frame(kind: .error, message: "\(error)"))
            return
        case .success(let pair):
            (connection, guest) = pair
        }

        // If the client goes away (Ctrl-C), shut the guest side so the agent
        // kills the command.  The relay clears `active` before closing the
        // connection and waits for the watcher before returning, so neither
        // thread can touch a descriptor number that has been reused.
        let relay = RelayState()
        let clientFD = client.fd
        let watcherDone = DispatchSemaphore(value: 0)
        defer {
            relay.deactivate()
            connection.close()
            shutdown(clientFD, SHUT_RD)
            watcherDone.wait()
        }
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while recv(clientFD, &byte, 1, 0) > 0 {}
            relay.ifActive { guest.shutdownBoth() }
            watcherDone.signal()
        }

        var outcome: String?
        var failed = true
        do {
            try guest.send(AgentRequest(op: .exec, exec: exec))
            relayLoop: while let line = try guest.receiveRaw() {
                try client.sendRaw(line)
                guard let frame = try? JSONDecoder().decode(Frame.self, from: line) else { continue }
                switch frame.kind {
                case .exit:
                    outcome = "→ exit \(frame.code ?? 0)"
                    failed = (frame.code ?? 0) != 0
                    break relayLoop
                case .error:
                    outcome = "→ \(frame.message ?? "error")"
                    break relayLoop
                default:
                    continue
                }
            }
            if outcome == nil {
                outcome = "→ guest agent closed the connection"
                try client.send(Frame(kind: .error, message: "guest agent closed the connection"))
            }
        } catch {
            outcome = "→ \(error)"
            try? client.send(Frame(kind: .error, message: "\(error)"))
        }
        let line = "  \(shown) \(outcome ?? "")"
        let isError = failed
        _ = onMain { $0.note(line, error: isError) }
    }
}

/// Thread-safe slot for a value produced on another queue.
private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

/// Lock-guarded "relay still owns the guest connection" flag shared with
/// the client-disconnect watcher thread.
private final class RelayState: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    func deactivate() {
        lock.lock(); active = false; lock.unlock()
    }

    func ifActive(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        if active { body() }
    }
}

// MARK: - Client side (CLI)

enum ControlClient {
    static func connect(_ bundle: VMBundle) throws -> LineChannel {
        let path = bundle.controlSocketPath
        guard FileManager.default.fileExists(atPath: path) else {
            throw MacVMError("\(bundle.name) is not running (no control socket) — `macvm start \(bundle.name)`")
        }
        do {
            return LineChannel(fd: try unixConnect(path))
        } catch {
            throw MacVMError("cannot reach \(bundle.name)'s control socket (\(error)) — is it running?")
        }
    }

    static func request(_ bundle: VMBundle, _ request: ControlRequest) throws -> ControlReply {
        let channel = try connect(bundle)
        try channel.send(request)
        guard let reply = try channel.receive(ControlReply.self) else {
            throw MacVMError("no reply from \(bundle.name)")
        }
        return reply
    }
}
