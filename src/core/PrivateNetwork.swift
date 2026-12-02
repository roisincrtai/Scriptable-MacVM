import Darwin
import Foundation
import MacVMYAML
import Virtualization
import vmnet

/// Settings of the private NAT network, in <library>/config/network.yaml (the app,
/// the CLI and scripts all read and write this file).
struct PrivateNetworkConfig: Codable, Equatable {
    /// The network, as CIDR (/16 … /28).
    var subnet = "172.16.0.0/24"
    /// Addresses DHCP gives to VMs that have none yet (inclusive); default
    /// .10 to the last but five.
    var rangeStart: String?
    var rangeEnd: String?
    /// DHCP lease time, seconds.
    var leaseSeconds = 86_400
    /// DNS servers handed out (default: the host's address, .1, where
    /// vmnet's DNS proxy answers).
    var dns: [String]?
    /// Fixed MAC → address pairs for devices that are not VMs here (a VM's
    /// own address lives in its vm.yaml).
    var reservations: [Reservation]?
    /// How every VM attaches: "nat" (this private network, one DHCP server
    /// and NAT for all) or "bridged" (all on a host interface's network).
    var mode = "nat"
    /// Host interface for bridged mode (BSD name, e.g. en0).
    var bridgeInterface: String?
    /// Host ports relayed to VM ports (NAT port forwarding, PortForwarder).
    var forwards: [Forward]?

    /// Network settings for a new VM, keeping `dns`.
    func newVMNetwork(dns: [String]?) -> NetworkSettings? {
        dns.map { NetworkSettings(dns: $0) }
    }

    struct Reservation: Codable, Equatable {
        var mac: String
        var ip: String
        var name: String?
    }

    static var url: URL { _ = Library.root; return Library.configDirectory.appendingPathComponent("network.yaml") }

    /// The settings with every address spelled out (range, DNS).
    static func load() -> PrivateNetworkConfig {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let c = try? YAMLDecoder().decode(PrivateNetworkConfig.self, from: text) else {
            let fresh = PrivateNetworkConfig().resolved()
            if !FileManager.default.fileExists(atPath: url.path) { try? fresh.save() }   // spell out the defaults
            return fresh
        }
        return c.resolved()
    }

    /// The host's address: the subnet's second address (.1), which is also
    /// the DHCP server, the router and the DNS server.
    var hostAddress: String? { (try? parsedSubnet()).map { PrivateNetwork.text($0.0 + 1) } }

    /// The same settings on another subnet: a range and DNS that were the
    /// old subnet's defaults move with it.
    func movedTo(subnet new: String) -> PrivateNetworkConfig {
        let old = resolved()
        var c = self
        c.subnet = new
        let fresh = PrivateNetworkConfig(subnet: new).resolved()
        let oldDefault = PrivateNetworkConfig(subnet: old.subnet).resolved()
        if c.rangeStart == oldDefault.rangeStart { c.rangeStart = fresh.rangeStart }
        if c.rangeEnd == oldDefault.rangeEnd { c.rangeEnd = fresh.rangeEnd }
        if c.dns == oldDefault.dns { c.dns = fresh.dns }
        return c
    }

    /// Fills in the range and DNS with the actual addresses they mean.
    func resolved() -> PrivateNetworkConfig {
        var c = self
        if let r = try? c.range() {
            c.rangeStart = PrivateNetwork.text(r.lowerBound)
            c.rangeEnd = PrivateNetwork.text(r.upperBound)
        }
        if c.dns == nil || c.dns!.isEmpty, let host = hostAddress { c.dns = [host] }
        return c
    }

    func save() throws {
        try validated()
        let c = resolved()
        try FileManager.default.createDirectory(at: Library.configDirectory, withIntermediateDirectories: true)
        let enc = YAMLEncoder()
        enc.headerComment = "MacVM private NAT network. Applies when no VM on it is running."
        try enc.encode(c).write(to: Self.url, atomically: true, encoding: .utf8)
    }

    /// (subnet, prefix) in host byte order.
    func parsedSubnet() throws -> (UInt32, Int) {
        let parts = subnet.split(separator: "/")
        guard parts.count == 2, let ip = PrivateNetwork.parse(String(parts[0])), let p = Int(parts[1]), (16...28).contains(p) else {
            throw MacVMError("subnet must be IPv4 CIDR with a /16…/28 prefix (got \"\(subnet)\")")
        }
        let m: UInt32 = ~UInt32(0) << (32 - p)
        guard ip & m == ip else { throw MacVMError("\(subnet): host bits set; did you mean \(PrivateNetwork.text(ip & m))/\(p)?") }
        // RFC 1918 private ranges only: 10/8, 172.16/12, 192.168/16.
        func inside(_ base: String, _ bits: Int) -> Bool {
            let b = PrivateNetwork.parse(base)!, bm: UInt32 = ~UInt32(0) << (32 - bits)
            return p >= bits && ip & bm == b
        }
        guard inside("10.0.0.0", 8) || inside("172.16.0.0", 12) || inside("192.168.0.0", 16) else {
            throw MacVMError("\(subnet) is not a private range: use 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16")
        }
        return (ip, p)
    }

    /// The DHCP range, inclusive, in host byte order.
    func range() throws -> ClosedRange<UInt32> {
        let (net, p) = try parsedSubnet()
        let last = net | ~(~UInt32(0) << (32 - p))
        let lo = try rangeStart.map { try addr($0) } ?? net + min(10, (last - net) / 2)
        let hi = try rangeEnd.map { try addr($0) } ?? max(lo, last - 5)
        guard lo > net + 1, hi < last, lo <= hi else {
            throw MacVMError("DHCP range must lie inside \(subnet), after the host address (.1) and before broadcast")
        }
        return lo...hi
    }

    static func isMAC(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 6 && parts.allSatisfy { (1...2).contains($0.count) && UInt8($0, radix: 16) != nil }
    }

    private func addr(_ text: String) throws -> UInt32 {
        let (net, p) = try parsedSubnet()
        guard let ip = PrivateNetwork.parse(text), ip & (~UInt32(0) << (32 - p)) == net else {
            throw MacVMError("\(text) is not in \(subnet)")
        }
        return ip
    }

    func validated() throws {
        _ = try range()
        guard mode == "nat" || mode == "bridged" else { throw MacVMError("mode must be nat or bridged") }
        let (net, p) = try parsedSubnet()
        let m: UInt32 = ~UInt32(0) << (32 - p)
        var seenMAC = Set<String>(), seenIP = Set<String>()
        for r in reservations ?? [] {
            guard Self.isMAC(r.mac) else { throw MacVMError("\(r.mac) is not a MAC address") }
            guard let ip = PrivateNetwork.parse(r.ip), ip & m == net, ip > net + 1, ip < net | ~m else {
                throw MacVMError("reservation \(r.ip) is not a usable address in \(subnet)")
            }
            guard seenMAC.insert(GuestIP.normalizeMAC(r.mac)).inserted else { throw MacVMError("\(r.mac) is reserved twice") }
            guard seenIP.insert(r.ip).inserted else { throw MacVMError("\(r.ip) is reserved twice") }
        }
        guard (60...(7 * 86_400)).contains(leaseSeconds) else { throw MacVMError("lease time must be 60 s … 7 days") }
        for d in dns ?? [] where PrivateNetwork.parse(d) == nil { throw MacVMError("\(d) is not an IPv4 address") }
        var used: [ClosedRange<Int>] = [], usedUDP: [ClosedRange<Int>] = []
        for f in forwards ?? [] {
            guard !f.vm.trimmingCharacters(in: .whitespaces).isEmpty else { throw MacVMError("a forward needs a VM or host name") }
            guard (1...PortForwarder.maxRange).contains(f.ports) else { throw MacVMError("a forward covers 1 … \(PortForwarder.maxRange) ports") }
            guard f.hostRange.lowerBound >= 1, f.hostRange.upperBound <= 65535,
                  f.guestRange.lowerBound >= 1, f.guestRange.upperBound <= 65535 else { throw MacVMError("forward ports must be 1 … 65535") }
            guard f.proto == nil || f.proto == "tcp" || f.proto == "udp" else { throw MacVMError("forward protocol must be tcp or udp") }
            guard PrivateNetwork.parse(f.bindAddress) != nil else { throw MacVMError("forward bind address \(f.bindAddress) is not an IPv4 address") }
            if let clash = (f.isUDP ? usedUDP : used).first(where: { $0.overlaps(f.hostRange) }) {
                throw MacVMError("host ports \(f.protocolName) \(f.hostText) overlap \(PrivateNetworkConfig.Forward.text(clash))")
            }
            if f.isUDP { usedUDP.append(f.hostRange) } else { used.append(f.hostRange) }
        }
    }
}

/// macvm's private NAT network.  One vmnet network per process (the app
/// runs every VM, so they all share it and reach each other), on the subnet
/// in network.yaml (default 172.16.0.0/24, within the private 172.16.0.0/12).  vmnet routes it to the
/// outside through NAT on the host; nothing outside can reach in.  vmnet's
/// DHCP is off: macvm's own DHCP server on the host side hands each VM a
/// fixed address, kept in its vm.yaml (`network.ip`), so a VM always comes
/// back at the same address.
final class PrivateNetwork {
    static let shared = PrivateNetwork()
    /// When the private network cannot be created, run on the framework's
    /// own NAT instead of failing (`macvm run`).
    static var frameworkNATFallback = false

    struct Lease: Identifiable {
        var id: String { mac }
        let mac: String
        let ip: String
        let name: String
        let granted: Date?
    }

    private(set) var config = PrivateNetworkConfig.load()
    var subnet: UInt32 { lock.lock(); defer { lock.unlock() }; return (try? config.parsedSubnet().0) ?? Self.parse("172.16.0.0")! }
    var prefix: Int { lock.lock(); defer { lock.unlock() }; return (try? config.parsedSubnet().1) ?? 24 }
    var mask: UInt32 { ~UInt32(0) << (32 - prefix) }
    /// The host's address on the network, .1: DHCP server, router, DNS.
    var gateway: UInt32 { subnet + 1 }
    var cidr: String { "\(Self.text(subnet))/\(prefix)" }
    var gatewayText: String { Self.text(gateway) }
    /// The network exists (a VM on it has started in this process).
    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return network != nil }
    var leaseSeconds: Int { lock.lock(); defer { lock.unlock() }; return config.leaseSeconds }
    var dhcpDNS: [String]? { lock.lock(); defer { lock.unlock() }; return config.dns }

    private let lock = NSRecursiveLock()
    private var network: OpaquePointer?
    /// Normalised MAC → (address, VM name, extra DNS servers).
    private var table: [String: (ip: UInt32, name: String, dns: [String])] = [:]
    private var granted: [String: Date] = [:]
    private var server: DHCPServer?

    private init() {}

    /// Saves new settings.  They apply at once when no VM uses the network
    /// in this process (`canReset`), otherwise when the last one stops and
    /// the network is created again.  Returns what happened.
    func apply(_ new: PrivateNetworkConfig, canReset: Bool) throws -> String {
        try new.save()
        lock.lock(); defer { lock.unlock() }
        if network == nil || canReset {
            reset()
            config = new
            return "private network: \(new.subnet), DHCP \(Self.text(try new.range().lowerBound))–\(Self.text(try new.range().upperBound))"
        }
        return "saved; applies when the VMs on the private network have stopped"
    }

    /// Drops the network and DHCP server (no VM may be using them).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        server?.stop()
        server = nil
        if let network { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(network)).release() }
        network = nil
        table = [:]
        granted = [:]
        config = PrivateNetworkConfig.load()
    }

    /// The attachment for a VM on the private network.  Gives the VM its
    /// fixed address first (saved in its vm.yaml).
    func attachment(bundle: VMBundle, settings: VMSettings) throws -> VZNetworkDeviceAttachment {
        guard #available(macOS 26, *) else { return VZNATNetworkDeviceAttachment() }
        lock.lock(); defer { lock.unlock() }
        if network == nil {
            config = PrivateNetworkConfig.load()
            try config.validated()
            var status: vmnet_return_t = .VMNET_SUCCESS
            guard let vconfig = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else {
                throw MacVMError("private network: configuration failed (vmnet \(status.rawValue))")
            }
            var sub = in_addr(s_addr: (subnet + 1).bigEndian), msk = in_addr(s_addr: mask.bigEndian)
            status = vmnet_network_configuration_set_ipv4_subnet(vconfig, &sub, &msk)
            guard status == .VMNET_SUCCESS else { throw MacVMError("private network: subnet \(cidr) refused (vmnet \(status.rawValue))") }
            vmnet_network_configuration_disable_dhcp(vconfig)
            guard let net = vmnet_network_create(vconfig, &status) else {
                throw MacVMError("private network: creation failed (vmnet \(status.rawValue))")
            }
            network = net
            let server = DHCPServer(network: self)
            server.start()
            self.server = server
            log("private network \(cidr), DHCP by macvm")
        }
        try register(bundle: bundle, settings: settings)
        return VZVmnetNetworkDeviceAttachment(network: network!)
    }

    /// Fixes the VM's address (lowest free one in the DHCP range if it has none) and
    /// adds it to the DHCP table.
    @discardableResult
    func register(bundle: VMBundle, settings: VMSettings) throws -> String {
        lock.lock(); defer { lock.unlock() }
        let mac = GuestIP.normalizeMAC(settings.macAddress)
        let ip = try Self.ensureAddress(bundle, config: config, alsoUsed: Set(table.filter { $0.key != mac }.map(\.value.ip)))
        table[mac] = (ip, bundle.name, settings.network?.dns ?? [])
        return Self.text(ip)
    }

    /// The VM's address on the private network, giving it the lowest free
    /// one in the DHCP range (saved in its vm.yaml) when it has none that
    /// fits the current subnet.
    @discardableResult
    static func ensureAddress(_ bundle: VMBundle, config: PrivateNetworkConfig = .load(),
                              alsoUsed: Set<UInt32> = []) throws -> UInt32 {
        let settings = try bundle.loadSettings()
        let (net, p) = try config.parsedSubnet()
        let m: UInt32 = ~UInt32(0) << (32 - p)
        if let ip = settings.network?.ip.flatMap(parse), ip & m == net, ip > net + 1, ip < net | ~m { return ip }
        let used = Set(Library.all().compactMap { b -> UInt32? in
            guard b.url != bundle.url, let s = try? b.loadSettings() else { return nil }
            return s.network?.ip.flatMap(parse)
        }).union(alsoUsed).union((config.reservations ?? []).compactMap { parse($0.ip) })
        guard let free = try config.range().first(where: { !used.contains($0) }) else {
            throw MacVMError("the private network's DHCP range is full")
        }
        try bundle.update { s in
            var n = s.network ?? NetworkSettings()
            n.ip = text(free)
            s.network = n
        }
        return free
    }

    /// Gives every NAT VM in the library an address (so every VM shows the
    /// address it will use).
    static func ensureAllAddresses() {
        let config = PrivateNetworkConfig.load()
        for b in Library.all() {
            guard let s = try? b.loadSettings(), s.installed == true else { continue }
            _ = try? ensureAddress(b, config: config)
        }
    }

    func inSubnet(_ ip: UInt32) -> Bool {
        ip & mask == subnet && ip != subnet && ip != subnet + 1 && ip != (subnet | ~mask)
    }


    /// Address handed to `mac`, if this process's DHCP server knows it.
    func address(for mac: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return table[GuestIP.normalizeMAC(mac)].map { Self.text($0.ip) }
    }

    var leases: [Lease] {
        lock.lock(); defer { lock.unlock() }
        return table.map { Lease(mac: $0.key, ip: Self.text($0.value.ip), name: $0.value.name, granted: granted[$0.key]) }
            .sorted { $0.ip.localizedStandardCompare($1.ip) == .orderedAscending }
    }

    /// Leases for MACs that are neither VMs nor reserved (this process).
    private var dynamic: [String: UInt32] = [:]

    /// The address for `mac`: a running VM's, a reservation, a VM's from
    /// its vm.yaml, or a dynamic one from the range.
    fileprivate func lookup(_ mac: String) -> (ip: UInt32, dns: [String])? {
        lock.lock(); defer { lock.unlock() }
        if let e = table[mac] { return (e.ip, e.dns) }
        // Read fresh: the CLI may have changed reservations meanwhile.
        let reservations = PrivateNetworkConfig.load().reservations ?? []
        if let r = reservations.first(where: { GuestIP.normalizeMAC($0.mac) == mac }), let ip = Self.parse(r.ip) {
            dynamic.removeValue(forKey: mac)
            return (ip, [])
        }
        let vmAddresses = Self.vmAddresses()
        if let ip = vmAddresses[mac] { return (ip, []) }
        if let ip = dynamic[mac] { return (ip, []) }
        let used = Set(vmAddresses.values).union(table.values.map(\.ip)).union(dynamic.values)
            .union(reservations.compactMap { Self.parse($0.ip) })
        guard let free = (try? config.range())?.first(where: { !used.contains($0) }) else { return nil }
        dynamic[mac] = free
        return (free, [])
    }

    /// Normalised MAC → address of every NAT VM in the library.
    private static func vmAddresses() -> [String: UInt32] {
        var out: [String: UInt32] = [:]
        for b in Library.all() {
            guard let s = try? b.loadSettings(), let ip = s.network?.ip.flatMap(parse) else { continue }
            out[GuestIP.normalizeMAC(s.macAddress)] = ip
        }
        return out
    }

    var dynamicLeases: [(mac: String, ip: String)] {
        lock.lock(); defer { lock.unlock() }
        return dynamic.map { ($0.key, Self.text($0.value)) }
    }

    func grantedAt(_ mac: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return granted[GuestIP.normalizeMAC(mac)]
    }

    fileprivate func noteGranted(_ mac: String) {
        lock.lock(); defer { lock.unlock() }
        granted[mac] = Date()
    }

    /// One row of the address table: every VM in the library and its
    /// private-network address (from its vm.yaml), plus whether this
    /// process's DHCP server has handed it out.
    struct Allocation: Codable, Identifiable {
        var id: String { kind + "|" + mac }
        let name: String
        let mac: String
        let ip: String?
        /// "vm" (address in its vm.yaml), "bridged" (a VM not on this
        /// network), "reservation" (network.yaml) or "dynamic".
        let kind: String
        let leased: Date?
    }

    static func allocations() -> [Allocation] {
        let net = PrivateNetwork.shared
        var rows: [Allocation] = Library.all().compactMap { b in
            guard let s = try? b.loadSettings() else { return nil }
            return Allocation(name: b.name, mac: s.macAddress, ip: s.network?.ip,
                              kind: "vm", leased: net.grantedAt(s.macAddress))
        }
        for r in PrivateNetworkConfig.load().reservations ?? [] {
            rows.append(Allocation(name: r.name ?? "", mac: r.mac, ip: r.ip, kind: "reservation", leased: net.grantedAt(r.mac)))
        }
        for d in net.dynamicLeases {
            rows.append(Allocation(name: "", mac: d.mac, ip: d.ip, kind: "dynamic", leased: net.grantedAt(d.mac)))
        }
        return rows
    }

    /// Reserves `ip` for `mac`.  A VM's MAC sets that VM's address instead.
    static func reserve(mac: String, ip: String, name: String?) throws -> String {
        guard PrivateNetworkConfig.isMAC(mac) else { throw MacVMError("\(mac) is not a MAC address") }
        let norm = GuestIP.normalizeMAC(mac)
        if let vm = Library.all().first(where: { (try? $0.loadSettings()).map { GuestIP.normalizeMAC($0.macAddress) == norm } ?? false }) {
            var n = (try vm.loadSettings()).network ?? NetworkSettings()
            n.ip = ip
            _ = try VMOps.setNetwork(vm, n)
            return "\(mac) is \(vm.name): its address is now \(ip)"
        }
        if let other = allocations().first(where: { $0.ip == ip && GuestIP.normalizeMAC($0.mac) != norm && $0.kind != "dynamic" }) {
            throw MacVMError("\(ip) is already \(other.name.isEmpty ? other.mac : other.name)'s address")
        }
        var c = PrivateNetworkConfig.load()
        var list = (c.reservations ?? []).filter { GuestIP.normalizeMAC($0.mac) != norm }
        list.append(.init(mac: mac.lowercased(), ip: ip, name: name))
        c.reservations = list.sorted { (parse($0.ip) ?? 0) < (parse($1.ip) ?? 0) }
        try c.save()
        shared.reloadReservations()
        return "reserved \(ip) for \(mac)"
    }

    static func unreserve(mac: String) throws -> String {
        let norm = GuestIP.normalizeMAC(mac)
        var c = PrivateNetworkConfig.load()
        let before = c.reservations?.count ?? 0
        c.reservations = (c.reservations ?? []).filter { GuestIP.normalizeMAC($0.mac) != norm }
        guard c.reservations!.count < before else { throw MacVMError("no reservation for \(mac)") }
        if c.reservations!.isEmpty { c.reservations = nil }
        try c.save()
        shared.reloadReservations()
        return "removed the reservation for \(mac)"
    }

    /// Reservations change while the network runs: pick them up.
    func reloadReservations() {
        lock.lock(); defer { lock.unlock() }
        config.reservations = PrivateNetworkConfig.load().reservations
        for r in config.reservations ?? [] { dynamic.removeValue(forKey: GuestIP.normalizeMAC(r.mac)) }
    }

    static func parse(_ text: String) -> UInt32? {
        var a = in_addr()
        return inet_pton(AF_INET, text, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
    }

    static func text(_ ip: UInt32) -> String {
        "\(ip >> 24).\((ip >> 16) & 255).\((ip >> 8) & 255).\(ip & 255)"
    }
}

/// DHCP (RFC 2131) for the private network: answers DISCOVER, REQUEST and
/// INFORM from VMs in the table on the host-side interface that holds the
/// gateway address.  Every VM always gets its fixed address.
private final class DHCPServer {
    private unowned let network: PrivateNetwork
    private var fd: Int32 = -1
    private var boundInterface: String?
    private let thread: Thread
    private var stopped = false
    private let stateLock = NSLock()

    init(network: PrivateNetwork) {
        self.network = network
        var me: DHCPServer?
        thread = Thread { me?.run() }
        thread.name = "macvm DHCP"
        me = self
    }

    func start() { thread.start() }

    /// Ends the server thread (within a second) and closes its socket.
    func stop() {
        stateLock.lock(); stopped = true; stateLock.unlock()
    }

    private var isStopped: Bool { stateLock.lock(); defer { stateLock.unlock() }; return stopped }

    /// The host-side interface with an address in the subnet, and that
    /// address (vmnet creates it when the first VM's interface starts, and
    /// may recreate it).
    private func gatewayInterface() -> (name: String, address: UInt32)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                if addr == network.gateway { return (String(cString: cur.pointee.ifa_name), addr) }
            }
            p = cur.pointee.ifa_next
        }
        return nil
    }

    private func bind(to interface: String) -> Bool {
        if fd >= 0 { close(fd); fd = -1 }
        let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard s >= 0 else { return false }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        var index = if_nametoindex(interface)
        setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(67).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
        guard ok else {
            log("DHCP: cannot listen on \(interface):67: \(String(cString: strerror(errno)))")
            close(s)
            return false
        }
        fd = s
        boundInterface = interface
        log("DHCP: serving \(network.cidr) on \(interface) as \(network.gatewayText)")
        return true
    }

    private func run() {
        var buf = [UInt8](repeating: 0, count: 1500)
        defer { if fd >= 0 { close(fd); fd = -1 } }
        while !isStopped {
            let found = gatewayInterface()
            if found?.name == nil || found?.name != boundInterface {
                if fd >= 0 { close(fd); fd = -1; boundInterface = nil }
                guard let found, bind(to: found.name) else { Thread.sleep(forTimeInterval: 0.25); continue }
            }
            let n = recv(fd, &buf, buf.count, 0)
            guard n >= 240 else { continue }
            handle(Array(buf[0..<n]))
        }
    }

    private func handle(_ p: [UInt8]) {
        guard p[0] == 1, p[1] == 1, p[2] == 6, p[236] == 99, p[237] == 130, p[238] == 83, p[239] == 99 else { return }
        let mac = (28..<34).map { String(p[$0], radix: 16) }.joined(separator: ":")
        var type: UInt8 = 0
        var requested: UInt32?
        var i = 240
        while i < p.count, p[i] != 255 {
            if p[i] == 0 { i += 1; continue }
            guard i + 1 < p.count else { break }
            let code = p[i], len = Int(p[i + 1])
            guard i + 2 + len <= p.count else { break }
            let v = Array(p[(i + 2)..<(i + 2 + len)])
            if code == 53, len == 1 { type = v[0] }
            if code == 50, len == 4 { requested = UInt32(v[0]) << 24 | UInt32(v[1]) << 16 | UInt32(v[2]) << 8 | UInt32(v[3]) }
            i += 2 + len
        }
        guard let entry = network.lookup(mac) else { return }      // not one of ours
        let ciaddr = UInt32(p[12]) << 24 | UInt32(p[13]) << 16 | UInt32(p[14]) << 8 | UInt32(p[15])
        switch type {
        case 1:                                                    // DISCOVER → OFFER
            reply(to: p, type: 2, yiaddr: entry.ip, dns: entry.dns)
        case 3:                                                    // REQUEST → ACK / NAK
            let asked = requested ?? ciaddr
            if asked == entry.ip || asked == 0 {
                reply(to: p, type: 5, yiaddr: entry.ip, dns: entry.dns)
                network.noteGranted(mac)
            } else {
                reply(to: p, type: 6, yiaddr: 0, dns: [])
            }
        case 8:                                                    // INFORM → ACK, no address
            reply(to: p, type: 5, yiaddr: 0, dns: entry.dns)
        default:
            break
        }
    }

    private func reply(to req: [UInt8], type: UInt8, yiaddr: UInt32, dns: [String]) {
        var r = [UInt8](repeating: 0, count: 240)
        r[0] = 2; r[1] = 1; r[2] = 6
        r[4..<8] = req[4..<8]                                      // xid
        r[10..<12] = req[10..<12]                                  // flags
        func put(_ v: UInt32, at o: Int) { r[o] = UInt8(v >> 24); r[o + 1] = UInt8((v >> 16) & 255); r[o + 2] = UInt8((v >> 8) & 255); r[o + 3] = UInt8(v & 255) }
        put(yiaddr, at: 16)
        put(network.gateway, at: 20)
        r[28..<44] = req[28..<44]                                  // chaddr
        r[236] = 99; r[237] = 130; r[238] = 83; r[239] = 99
        func opt(_ code: UInt8, _ bytes: [UInt8]) { r.append(code); r.append(UInt8(bytes.count)); r.append(contentsOf: bytes) }
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        opt(53, [type])
        opt(54, be(network.gateway))
        if type != 6 {
            if yiaddr != 0 { opt(51, be(UInt32(network.leaseSeconds))) }
            opt(1, be(network.mask))
            opt(3, be(network.gateway))
            let defaults = network.dhcpDNS?.compactMap(PrivateNetwork.parse) ?? [network.gateway]
            let servers = (dns.compactMap(PrivateNetwork.parse) + defaults).prefix(4)
            opt(6, servers.flatMap(be))
        }
        r.append(255)
        while r.count < 300 { r.append(0) }
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(68).bigEndian
        to.sin_addr.s_addr = INADDR_BROADCAST
        _ = r.withUnsafeBytes { raw in
            withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// Text report of the private network: settings and the address table.
enum NetworkReport {
    static func text() -> String {
        PrivateNetwork.ensureAllAddresses()
        let c = PrivateNetworkConfig.load()
        let range = (try? c.range()).map { "\(PrivateNetwork.text($0.lowerBound)) – \(PrivateNetwork.text($0.upperBound))" } ?? "invalid"
        var lines = [
            "private NAT network",
            "  subnet:    \(c.subnet)",
            "  host:      \(c.hostAddress ?? "?")   (DHCP server, router, DNS)",
            "  DHCP:      \(range), lease \(c.leaseSeconds) s",
            "  DNS:       \((c.dns ?? []).joined(separator: ", "))",
            "  mode:      \(c.mode == "bridged" ? "bridged to \(c.bridgeInterface ?? bridgeableInterfaces().first?.id ?? "?")" : "NAT")",
            "  settings:  \(PrivateNetworkConfig.url.path)",
        ]
        let forwards = c.forwards ?? []
        if !forwards.isEmpty {
            lines.append("  forwards:")
            for f in forwards {
                lines.append("    \(f.summary)  (now \(PortForwarder.resolve(f.vm)))")
            }
        }
        lines += [
            "",
            "NAME\tMAC\tADDRESS\tKIND\tSTATUS",
        ]
        let df = DateFormatter(); df.dateStyle = .none; df.timeStyle = .medium
        for a in PrivateNetwork.allocations() {
            let status = a.kind == "bridged" ? "—" : (a.leased.map { "leased \(df.string(from: $0))" } ?? "not leased")
            lines.append("\(a.name.isEmpty ? "—" : a.name)\t\(a.mac)\t\(a.ip ?? "—")\t\(a.kind)\t\(status)")
        }
        return lines.joined(separator: "\n")
    }
}
