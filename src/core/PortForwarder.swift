import Foundation
import Network

/// NAT port forwarding: host ports relay to ports of a VM on the private
/// network, so the host (or, bound to all interfaces, other machines) reaches
/// services in the guests (SMB, NFS, iSCSI, ...).  A forward covers one port
/// or a range (host start…start+count-1 → guest start…start+count-1).  The
/// forwards live in network.yaml (`forwards:`); the process that runs VMs
/// (the app, or `macvm run`) applies them and follows changes to the file.
final class PortForwarder {
    static let shared = PortForwarder()
    static let maxRange = 1000

    private let queue = DispatchQueue(label: "macvm.portforward")
    /// One listener per host port: key "proto/bind:port".
    private var listeners: [String: (forward: PrivateNetworkConfig.Forward, listener: NWListener)] = [:]
    private var states: [String: String] = [:]
    private var lastModified: Date?
    private var timer: DispatchSourceTimer?

    private init() {}

    /// Applies the forwards now and whenever network.yaml changes.
    func start() {
        guard timer == nil else { return }
        queue.async { self.reconcile(force: true) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.reconcile(force: false) }
        t.resume()
        timer = t
    }

    /// The state of a forward: "listening", "3 of 10 listening", "failed: …",
    /// or "not running here" in a process that does not apply forwards.
    func state(of f: PrivateNetworkConfig.Forward) -> String {
        queue.sync {
            let keys = f.singles.map(\.key)
            let present = keys.filter { listeners[$0] != nil }
            if present.isEmpty { return keys.compactMap { states[$0] }.first ?? "not running here" }
            let listening = keys.filter { states[$0] == "listening" }.count
            if listening == keys.count { return "listening" }
            if let failure = keys.compactMap({ states[$0] }).first(where: { $0.hasPrefix("failed") }) {
                return keys.count == 1 ? failure : "\(listening) of \(keys.count) listening; \(failure)"
            }
            return keys.count == 1 ? "starting" : "\(listening) of \(keys.count) listening"
        }
    }

    /// Adds a forward to network.yaml, replacing forwards whose host ports
    /// (same protocol) it overlaps.
    @discardableResult
    static func add(_ f: PrivateNetworkConfig.Forward) throws -> String {
        var c = PrivateNetworkConfig.load()
        var list = (c.forwards ?? []).filter { !($0.isUDP == f.isUDP && $0.hostRange.overlaps(f.hostRange)) }
        list.append(f)
        c.forwards = list
        try c.save()
        return "forward \(f.summary)"
    }

    /// Removes the forward whose host range contains `hostPort`.
    @discardableResult
    static func remove(hostPort: Int, udp: Bool) throws -> String {
        var c = PrivateNetworkConfig.load()
        let before = c.forwards ?? []
        guard let gone = before.first(where: { $0.isUDP == udp && $0.hostRange.contains(hostPort) }) else {
            throw MacVMError("no \(udp ? "udp" : "tcp") forward on host port \(hostPort)")
        }
        let after = before.filter { $0 != gone }
        c.forwards = after.isEmpty ? nil : after
        try c.save()
        return "removed forward \(gone.summary)"
    }

    /// "N" or "N-M" → (first, count).
    static func parseRange(_ text: String, what: String) throws -> (Int, Int) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-", maxSplits: 1)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first.flatMap({ Int($0) }) else { throw MacVMError("\(what) must be a port or a range like 5000-5010") }
        let last = parts.count == 2 ? Int(parts[1]) : first
        guard let last, last >= first else { throw MacVMError("\(what): bad range \(text)") }
        return (first, last - first + 1)
    }

    private func reconcile(force: Bool) {
        let url = PrivateNetworkConfig.url
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if !force, mtime == lastModified { return }
        lastModified = mtime
        let wanted = (PrivateNetworkConfig.load().forwards ?? []).flatMap(\.singles)
        var wantedKeys = Set<String>()
        for f in wanted {
            let key = f.key
            wantedKeys.insert(key)
            if let have = listeners[key], have.forward == f { continue }
            listeners[key]?.listener.cancel()
            listeners[key] = nil
            do {
                listeners[key] = (f, try listen(f, key: key))
            } catch {
                states[key] = "failed: \(error)"
                log("port forward \(key) → \(f.vm):\(f.guestPort): \(error)")
            }
        }
        for key in Array(listeners.keys) where !wantedKeys.contains(key) {
            listeners[key]?.listener.cancel()
            listeners[key] = nil
        }
        for key in Array(states.keys) where !wantedKeys.contains(key) { states[key] = nil }
    }

    private func listen(_ f: PrivateNetworkConfig.Forward, key: String) throws -> NWListener {
        guard let port = NWEndpoint.Port(rawValue: UInt16(f.hostPort)) else { throw MacVMError("bad host port \(f.hostPort)") }
        let params: NWParameters = f.isUDP ? .udp : .tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        if f.bindAddress == "0.0.0.0" {
            listener = try NWListener(using: params, on: port)
        } else {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(f.bindAddress), port: port)
            listener = try NWListener(using: params)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.states[key] = "listening"
            case .failed(let e): self.states[key] = "failed: \(e)"; log("port forward \(key): \(e)")
            case .cancelled: if self.states[key] == "listening" { self.states[key] = "stopped" }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] inbound in self?.relay(inbound, to: f) }
        listener.start(queue: queue)
        return listener
    }

    private func relay(_ inbound: NWConnection, to f: PrivateNetworkConfig.Forward) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(f.guestPort)) else {
            inbound.cancel()
            return
        }
        // Resolved at every connection: a VM's current address, or a host name.
        let outbound = NWConnection(host: NWEndpoint.Host(Self.resolve(f.vm)), port: port, using: f.isUDP ? .udp : .tcp)
        let done = { inbound.cancel(); outbound.cancel() }
        for c in [inbound, outbound] {
            c.stateUpdateHandler = { state in
                if case .failed = state { done() }
                if case .cancelled = state { done() }
            }
        }
        inbound.start(queue: queue)
        outbound.start(queue: queue)
        if f.isUDP {
            pumpMessages(inbound, outbound)
            pumpMessages(outbound, inbound)
        } else {
            pumpStream(inbound, outbound)
            pumpStream(outbound, inbound)
        }
    }

    private func pumpStream(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            if error != nil { from.cancel(); to.cancel(); return }
            let next = { if !isComplete { self?.pumpStream(from, to) } }
            if let data, !data.isEmpty {
                to.send(content: data, isComplete: false, completion: .contentProcessed { e in
                    if e != nil { from.cancel(); to.cancel(); return }
                    if isComplete { to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
                    next()
                })
            } else if isComplete {
                // Half-close: pass the end of stream on.
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
            } else {
                next()
            }
        }
    }

    private func pumpMessages(_ from: NWConnection, _ to: NWConnection) {
        from.receiveMessage { [weak self] data, _, _, error in
            if error != nil { from.cancel(); to.cancel(); return }
            if let data, !data.isEmpty { to.send(content: data, completion: .idempotent) }
            self?.pumpMessages(from, to)
        }
    }

    /// Where a forward's target is now: a macvm VM's current address (its
    /// vm.yaml), otherwise the name itself as a host name (DNS or mDNS,
    /// e.g. guest.local) resolved when connecting.
    static func resolve(_ target: String) -> String { address(of: target) ?? target }

    /// The VM's fixed address on the private network (its vm.yaml).
    static func address(of vm: String) -> String? {
        guard let bundle = Library.all().first(where: { $0.name == vm }),
              let s = try? bundle.loadSettings() else { return nil }
        return s.network?.ip
    }
}

extension PrivateNetworkConfig {
    /// Host ports relayed to a VM's ports: hostPort…hostPort+count-1 →
    /// guestPort…guestPort+count-1.
    struct Forward: Codable, Equatable, Identifiable {
        /// Target: a macvm VM's name or a host name; its address is looked
        /// up at each connection, so a changed address is followed.
        var vm: String
        var guestPort: Int
        var hostPort: Int
        /// Number of consecutive ports (nil = 1).
        var count: Int?
        /// Host address to listen on: 127.0.0.1 (default, this Mac only) or
        /// 0.0.0.0 (every interface: other machines can connect too).
        var bind: String?
        /// "tcp" (default) or "udp".
        var proto: String?
        /// Free text describing the forward ("ssh", "smb", ...).
        var note: String?

        var ports: Int { max(count ?? 1, 1) }
        var hostRange: ClosedRange<Int> { hostPort...(hostPort + ports - 1) }
        var guestRange: ClosedRange<Int> { guestPort...(guestPort + ports - 1) }
        var bindAddress: String { bind ?? "127.0.0.1" }
        var isUDP: Bool { proto == "udp" }
        var protocolName: String { isUDP ? "udp" : "tcp" }
        var key: String { "\(protocolName)/\(bindAddress):\(hostPort)" }
        var id: String { key }
        static func text(_ r: ClosedRange<Int>) -> String { r.count == 1 ? "\(r.lowerBound)" : "\(r.lowerBound)-\(r.upperBound)" }
        var hostText: String { Self.text(hostRange) }
        var guestText: String { Self.text(guestRange) }
        var summary: String {
            "\(protocolName) \(bindAddress):\(hostText) \u{2192} \(vm):\(guestText)" + (note.map { " (\($0))" } ?? "")
        }
        /// One single-port forward per port of the range.
        var singles: [Forward] {
            (0..<ports).map { i in
                Forward(vm: vm, guestPort: guestPort + i, hostPort: hostPort + i, count: nil, bind: bind, proto: proto, note: nil)
            }
        }
    }
}
