import Combine
import AppKit
import SwiftUI
import Virtualization

/// Sidebar root "Hardware": the host and the defaults for new VMs.
struct HardwareView: View {
    @EnvironmentObject private var library: LibraryModel
    @State private var cpus = AppDefaults.cpus
    @State private var memoryGB = AppDefaults.memoryGB
    @State private var diskGB = AppDefaults.diskGB
    @State private var display = AppDefaults.display
    @State private var cache = DisposableCacheConfig.load()
    @State private var cacheUsed = 0
    @State private var ramDisksUsed = 0
    private let cacheTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    private var maxCPUs: Int { min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, ProcessInfo.processInfo.processorCount) }
    private var maxMemoryGB: Int {
        Int(min(VZVirtualMachineConfiguration.maximumAllowedMemorySize, ProcessInfo.processInfo.physicalMemory) >> 30)
    }

    var body: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Chip", value: hostChip())
                LabeledContent("CPU cores", value: "\(ProcessInfo.processInfo.processorCount)")
                LabeledContent("Memory", value: formatBytes(ProcessInfo.processInfo.physicalMemory))
                LabeledContent("macOS", value: ProcessInfo.processInfo.operatingSystemVersionString)
                LabeledContent("VMs running", value: "\(library.runningCount) of \(library.controllers.count)")
            }
            Section {
                LabeledContent("Folder") {
                    HStack {
                        Text(Library.root.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([Library.root]) }
                    }
                }
                LabeledContent("Disk space used", value: formatBytes(library.controllers.compactMap { $0.bundle.diskAllocatedBytes }.reduce(0, +)))
            } header: {
                Text("Virtual machine library")
            }
            Section {
                Stepper("CPUs: \(cpus)", value: $cpus, in: 2...max(2, maxCPUs))
                    .onChange(of: cpus) { AppDefaults.cpus = cpus }
                Stepper("Memory: \(memoryGB) GB", value: $memoryGB, in: 4...max(4, maxMemoryGB))
                    .onChange(of: memoryGB) { AppDefaults.memoryGB = memoryGB }
                Stepper("Disk: \(diskGB) GB", value: $diskGB, in: 40...2000, step: 10)
                    .onChange(of: diskGB) { AppDefaults.diskGB = diskGB }
                Picker("Display", selection: $display) {
                    ForEach(AppDefaults.displayPresets, id: \.self) { Text($0.replacingOccurrences(of: "x", with: " × ") + " px").tag($0) }
                }
                .onChange(of: display) { AppDefaults.display = display }
            } header: {
                Text("New virtual machines")
            }
            Section {
                Stepper("All disposable clones: \(cacheGB(cache.totalBytes)) GB", value: Binding(
                    get: { Int(cache.totalBytes >> 30) },
                    set: { cache.totalBytes = UInt64(max(0, $0)) << 30; saveCache() }), in: 0...max(1, maxMemoryGB))
                Stepper("Each disposable clone: at most \(cacheGB(cache.perVMBytes)) GB", value: Binding(
                    get: { Int(cache.perVMBytes >> 30) },
                    set: { cache.perVMBytes = UInt64(max(0, $0)) << 30; saveCache() }), in: 0...max(1, maxMemoryGB))
                LabeledContent("In use now", value: formatBytes(UInt64(cacheUsed)))
            } header: {
                Text("RAM for disposable clones")
            } footer: {
                Text("A disposable clone keeps the guest's writes in RAM up to its share; beyond that, in a temporary file "
                     + "in \(LazyCache.directory.lastPathComponent)/ that is deleted when it stops. A clone started when the "
                     + "total is used up gets no RAM and uses only the file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Stepper("All RAM disks: \(cacheGB(cache.ramDiskTotalBytes ?? ExtraDisks.defaultLimit)) GB", value: Binding(
                    get: { Int((cache.ramDiskTotalBytes ?? ExtraDisks.defaultLimit) >> 30) },
                    set: { cache.ramDiskTotalBytes = UInt64(max(0, $0)) << 30; saveCache() }),
                    in: 0...max(1, Int(ExtraDisks.maxLimit >> 30)))
                LabeledContent("Reserved now", value: formatBytes(UInt64(ramDisksUsed)))
                Stepper("File disks leave free on the host: \(cacheGB(cache.minFreeBytes ?? ExtraDisks.defaultMinFree)) GB", value: Binding(
                    get: { Int((cache.minFreeBytes ?? ExtraDisks.defaultMinFree) >> 30) },
                    set: { cache.minFreeBytes = UInt64(max(0, $0)) << 30; saveCache() }), in: 0...2000, step: 5)
            } header: {
                Text("Extra disks")
            } footer: {
                Text("A VM reserves the full size of its RAM disks when it starts and is refused if that does not fit "
                     + "(at most half the host's memory); memory is used as the guest writes and freed when it stops. "
                     + "A file disk is refused if, once full, it could leave less than this free on the host volume.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Hardware")
        .onAppear { cacheUsed = LazyCache.pool.used(); ramDisksUsed = ExtraDisks.pool.used() }
        .onReceive(cacheTimer) { _ in cacheUsed = LazyCache.pool.used(); ramDisksUsed = ExtraDisks.pool.used() }
    }

    private func cacheGB(_ bytes: UInt64) -> String {
        bytes % (1 << 30) == 0 ? "\(bytes >> 30)" : String(format: "%.2f", Double(bytes) / Double(1 << 30))
    }

    private func saveCache() {
        try? cache.save()
        cache = DisposableCacheConfig.load()
    }

    private func hostChip() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }
}

/// Sidebar root "Network": the NAT network, DHCP leases, bridging and the
/// DNS default for new VMs.
struct NetworkView: View {
    @EnvironmentObject private var library: LibraryModel
    @State private var subnet = ""
    @State private var rangeStart = ""
    @State private var rangeEnd = ""
    @State private var lease = 86_400
    @State private var dhcpDNS = ""
    @State private var message: String?
    @State private var messageIsError = false
    @State private var rows: [PrivateNetwork.Allocation] = []
    @State private var loaded = PrivateNetworkConfig.load()
    @State private var newMAC = ""
    @State private var newIP = ""
    @State private var newName = ""
    @State private var dnsText = AppDefaults.dns.joined(separator: ", ")
    @State private var dnsError: String?
    @State private var fwVM = ""
    @State private var fwGuest = ""
    @State private var fwHost = ""
    @State private var fwAll = false
    @State private var fwUDP = false
    @State private var fwTick = 0
    @State private var fwSelection = Set<String>()
    @State private var fwNote = ""
    private let bridges = bridgeableInterfaces()
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                Picker("Mode", selection: Binding(get: { loaded.mode }, set: { mode in
                    var c = PrivateNetworkConfig.load()
                    c.mode = mode
                    if mode == "bridged" && c.bridgeInterface == nil { c.bridgeInterface = bridges.first?.id }
                    act { try library.applyNetwork(c) }
                    loaded = PrivateNetworkConfig.load()
                })) {
                    Text("NAT").tag("nat")
                    Text("Bridged").tag("bridged")
                }
                .pickerStyle(.segmented)
                if loaded.mode == "bridged" {
                    Picker("Interface", selection: Binding(get: { loaded.bridgeInterface ?? bridges.first?.id ?? "" }, set: { id in
                        var c = PrivateNetworkConfig.load()
                        c.bridgeInterface = id
                        act { try library.applyNetwork(c) }
                        loaded = PrivateNetworkConfig.load()
                    })) {
                        ForEach(bridges, id: \.id) { Text("\($0.name) (\($0.id))").tag($0.id) }
                    }
                }
            } header: {
                Text("Network")
            }
            if loaded.mode == "nat" {
            Section {
                TextField("Subnet", text: $subnet)
                LabeledContent("Host address", value: "\(loaded.hostAddress ?? "—")  (DHCP server, router, DNS)")
            } header: {
                Text("Private NAT network")
            }
            Section {
                TextField("Range start", text: $rangeStart)
                TextField("Range end", text: $rangeEnd)
                Stepper("Lease time: \(formatLease(lease))", value: $lease, in: 300...604_800, step: lease < 3600 ? 300 : 3600)
                TextField("DNS servers", text: $dhcpDNS)
                HStack {
                    if let message {
                        Text(message).font(.caption).foregroundStyle(messageIsError ? .red : .secondary)
                    }
                    Spacer()
                    Button("Revert") { load() }
                    Button("Apply") { apply() }.keyboardShortcut(.defaultAction)
                }
            } header: {
                Text("DHCP server")
            }
            Section {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("Name").bold(); Text("MAC").bold(); Text("Address").bold(); Text("Kind").bold(); Text("Status").bold(); Text("")
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(rows) { row in
                        GridRow {
                            Text(row.name.isEmpty ? "—" : row.name)
                            Text(row.mac).font(.system(.body, design: .monospaced))
                            Text(row.ip ?? "—").font(.system(.body, design: .monospaced))
                            Text(row.kind).foregroundStyle(.secondary)
                            Text(status(row)).foregroundStyle(.secondary)
                            if row.kind == "reservation" {
                                Button {
                                    act { try PrivateNetwork.unreserve(mac: row.mac) }
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Remove this reservation")
                            } else if row.kind == "dynamic" {
                                Button("Reserve") { newMAC = row.mac; newIP = row.ip ?? "" }
                                    .buttonStyle(.borderless)
                            } else {
                                Text("")
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
                if rows.isEmpty { Text("No VMs").foregroundStyle(.secondary) }
                HStack {
                    TextField("MAC", text: $newMAC, prompt: Text("aa:bb:cc:dd:ee:ff")).frame(maxWidth: 170)
                    TextField("Address", text: $newIP, prompt: Text(loaded.rangeStart ?? "")).frame(maxWidth: 130)
                    TextField("Name", text: $newName).frame(maxWidth: 140)
                    Button("Add Reservation") {
                        act { try PrivateNetwork.reserve(mac: newMAC.trimmingCharacters(in: .whitespaces),
                                                          ip: newIP.trimmingCharacters(in: .whitespaces),
                                                          name: newName.isEmpty ? nil : newName) }
                        newMAC = ""; newIP = ""; newName = ""
                    }
                    .disabled(newMAC.isEmpty || newIP.isEmpty)
                }
            } header: {
                Text("Addresses and reservations")
            }
            Section {
                let forwards = loaded.forwards ?? []
                if forwards.isEmpty {
                    Text("No port forwards. A forward relays ports of this Mac to ports of a VM, so services in the guests (SMB, NFS, iSCSI, SSH, ...) can be reached from the host. The target is a VM name or a host name, looked up at each connection, so a changed address is followed.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Table(forwards, selection: $fwSelection) {
                        TableColumn("Note") { f in Text(f.note ?? "") }.width(min: 60, ideal: 90)
                        TableColumn("Protocol") { f in Text(f.protocolName.uppercased()) }.width(min: 50, ideal: 60)
                        TableColumn("Host ports") { f in Text(f.hostText).font(.system(.body, design: .monospaced)) }.width(min: 110, ideal: 120)
                        TableColumn("Target") { f in Text(f.vm) }.width(min: 80, ideal: 110)
                        TableColumn("Guest ports") { f in Text(f.guestText).font(.system(.body, design: .monospaced)) }.width(min: 110, ideal: 120)
                        TableColumn("Reachable from") { f in Text(f.bindAddress == "0.0.0.0" ? "all machines" : "this Mac") }.width(min: 80, ideal: 100)
                        TableColumn("State") { f in
                            Text(fwTick >= 0 ? PortForwarder.shared.state(of: f) : "").foregroundStyle(.secondary)
                                .help("Now at \(PortForwarder.resolve(f.vm))")
                        }
                    }
                    .frame(height: CGFloat(min(forwards.count, 6)) * 24 + 32)
                    HStack {
                        Spacer()
                        Button("Remove") {
                            for f in forwards where fwSelection.contains(f.key) {
                                act { try PortForwarder.remove(hostPort: f.hostPort, udp: f.isUDP) }
                            }
                            fwSelection = []
                            loaded = PrivateNetworkConfig.load()
                        }
                        .disabled(fwSelection.isEmpty)
                    }
                }
                HStack {
                    TextField("Target", text: $fwVM, prompt: Text("VM name or host name"))
                    Menu("VMs") {
                        ForEach(library.controllers.map(\.name).sorted(), id: \.self) { name in Button(name) { fwVM = name } }
                    }
                    .fixedSize()
                }
                Picker("Protocol", selection: $fwUDP) { Text("TCP").tag(false); Text("UDP").tag(true) }
                    .pickerStyle(.segmented)
                TextField("Guest ports", text: $fwGuest, prompt: Text("445 or 5000-5010"))
                TextField("Host ports", text: $fwHost, prompt: Text(fwGuest.isEmpty ? "same as the guest ports" : fwGuest))
                TextField("Note", text: $fwNote, prompt: Text("ssh, smb, iscsi, ..."))
                Toggle("Reachable from other machines", isOn: $fwAll)
                    .help("Off: only this Mac can connect (127.0.0.1). On: every interface (0.0.0.0).")
                HStack {
                    Spacer()
                    Button("Add Forward") {
                        act {
                            let (guest, count) = try PortForwarder.parseRange(fwGuest, what: "guest ports")
                            var host = guest
                            if !fwHost.trimmingCharacters(in: .whitespaces).isEmpty {
                                let (h, n) = try PortForwarder.parseRange(fwHost, what: "host ports")
                                guard n == 1 || n == count else { throw MacVMError("host ports must be as many as guest ports (\(count))") }
                                host = h
                            }
                            return try PortForwarder.add(.init(vm: fwVM.trimmingCharacters(in: .whitespaces), guestPort: guest, hostPort: host,
                                                               count: count == 1 ? nil : count,
                                                               bind: fwAll ? "0.0.0.0" : nil, proto: fwUDP ? "udp" : nil,
                                                               note: fwNote.trimmingCharacters(in: .whitespaces).isEmpty ? nil : fwNote.trimmingCharacters(in: .whitespaces)))
                        }
                        loaded = PrivateNetworkConfig.load()
                        fwGuest = ""; fwHost = ""; fwNote = ""
                    }
                    .disabled(fwVM.trimmingCharacters(in: .whitespaces).isEmpty || fwGuest.isEmpty)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(messageIsError ? .red : .secondary)
                }
            } header: {
                Text("Port forwarding")
            }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Network")
        .onAppear { load() }
        .onReceive(timer) { _ in
            rows = PrivateNetwork.allocations()
            fwTick += 1
            // Forwards added elsewhere (CLI, scripts) show up without reopening the page.
            let fresh = PrivateNetworkConfig.load().forwards
            if fresh != loaded.forwards { loaded.forwards = fresh }
        }
    }

    private func load() {
        PrivateNetwork.ensureAllAddresses()
        let c = PrivateNetworkConfig.load()
        loaded = c
        subnet = c.subnet
        rangeStart = c.rangeStart ?? ""
        rangeEnd = c.rangeEnd ?? ""
        lease = c.leaseSeconds
        dhcpDNS = (c.dns ?? []).joined(separator: ", ")
        rows = PrivateNetwork.allocations()
        message = nil
    }

    private func apply() {
        // Start from the saved settings so what this form does not show
        // (mode, reservations, port forwards) is kept.
        var c = PrivateNetworkConfig.load()
        c.subnet = loaded.subnet
        c.rangeStart = rangeStart.isEmpty ? nil : rangeStart.trimmingCharacters(in: .whitespaces)
        c.rangeEnd = rangeEnd.isEmpty ? nil : rangeEnd.trimmingCharacters(in: .whitespaces)
        c.leaseSeconds = lease
        let servers = dhcpDNS.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        c.dns = servers.isEmpty ? nil : servers
        let newSubnet = subnet.trimmingCharacters(in: .whitespaces)
        if newSubnet != loaded.subnet { c = c.movedTo(subnet: newSubnet) }
        do {
            message = try library.applyNetwork(c)
            messageIsError = false
            PrivateNetwork.ensureAllAddresses()
            let fresh = PrivateNetworkConfig.load()
            loaded = fresh
            subnet = fresh.subnet; rangeStart = fresh.rangeStart ?? ""; rangeEnd = fresh.rangeEnd ?? ""
            dhcpDNS = (fresh.dns ?? []).joined(separator: ", ")
            rows = PrivateNetwork.allocations()
        } catch {
            message = "\(error)"
            messageIsError = true
        }
    }

    private func status(_ row: PrivateNetwork.Allocation) -> String {
        if row.kind == "bridged" { return "not on this network" }
        if let t = row.leased { return "leased " + t.formatted(date: .omitted, time: .standard) }
        return "not leased yet"
    }

    private func act(_ body: () throws -> String) {
        do { message = try body(); messageIsError = false } catch { message = "\(error)"; messageIsError = true }
        rows = PrivateNetwork.allocations()
    }

    private func formatLease(_ s: Int) -> String {
        s % 86_400 == 0 ? "\(s / 86_400) d" : s % 3600 == 0 ? "\(s / 3600) h" : "\(s / 60) min"
    }

    private func saveDNS() {
        let servers = dnsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let bad = servers.first(where: { !VMOps.isIPAddress($0) }) {
            dnsError = "\(bad) is not an IP address"
            return
        }
        dnsError = nil
        AppDefaults.dns = servers
    }
}
