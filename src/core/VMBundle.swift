import Foundation
import MacVMYAML
import Virtualization

struct MacVMError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// Everything about one VM, stored as `vm.yaml` in the VM folder.
struct VMSettings: Codable {
    /// Guest OS family; nil means macOS (the default).
    var os: String?
    /// Set when the macOS install finished.
    var installed: Bool?
    var cpuCount: Int
    var memoryBytes: UInt64
    /// Size of disk0 (the boot disk).
    var diskBytes: UInt64
    /// Sizes of any additional disks: disk1.qcow2, disk2.qcow2, …
    var extraDiskBytes: [UInt64]?
    /// Attached disks macvm does not own: raw image files on the host and
    /// disks of external NBD servers (nbd://HOST[:PORT]/EXPORT or
    /// nbd+unix:///EXPORT?socket=PATH), attached after the qcow2 disks.
    var nbdDisks: [NBDDiskRecord]?
    /// File and RAM disks macvm makes for this VM (ExtraDisks.swift),
    /// attached after the NBD disks, in this order.
    var extraDisks: [ExtraDisk]?
    /// Fixed MAC so the guest keeps its DHCP lease.
    var macAddress: String
    var displayWidth: Int = 1920
    var displayHeight: Int = 1200
    /// Host folders shared into the guest on every boot.
    var shares: [ShareRecord]?
    /// VZMacHardwareModel.dataRepresentation (base64 in YAML).
    var hardwareModel: Data?
    /// VZMacMachineIdentifier.dataRepresentation (base64 in YAML).
    var machineIdentifier: Data?
    /// Snapshots, oldest first (disk contents are qcow2 internal snapshots).
    var snapshots: [SnapshotMeta]?
    /// Local admin account inside the guest, generated for automation
    /// (sudo, Recovery, approvals).  Test VM only: stored in plain text.
    var guestAccount: GuestAccount?
    /// Network attachment and DNS; nil means NAT with the DNS DHCP gives.
    var network: NetworkSettings?
    /// Computer name to set in the guest once its agent answers (a clone
    /// gets its own); cleared when applied.
    var pendingHostname: String?
    /// Set for a linked clone: it has no disk files of its own.
    var linked: LinkedClone?
    /// Set for a disposable clone: it runs on a snapshot and keeps no
    /// changes (see DisposableClone).
    var disposable: DisposableClone?

    /// Virtual sizes of disk0, disk1, …
    var diskSizes: [UInt64] { [diskBytes] + (extraDiskBytes ?? []) }

    init(cpuCount: Int, memoryBytes: UInt64, diskBytes: UInt64, macAddress: String,
         displayWidth: Int = 1920, displayHeight: Int = 1200, shares: [ShareRecord]? = nil) {
        self.cpuCount = cpuCount
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.macAddress = macAddress
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.shares = shares
    }
}

/// A linked clone runs on a snapshot of another VM: its disks are heads
/// inside the base VM's disk<N>.qcow2 files, sharing every cluster it has
/// not changed.  Its folder holds vm.yaml, nvram.bin and its snapshots'
/// side files only.
struct LinkedClone: Codable, Equatable {
    /// The VM it was cloned from: its parent in the VM tree.
    var parent: String
    /// The parent's snapshot it started from.
    var snapshot: String
    /// The VM folder (a sibling) whose disk files hold its data — the root
    /// of the tree; clones of clones share it.
    var storage: String
    /// Its head's name in those files.
    var head: String
}

struct NetworkSettings: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        /// macvm's private network (PrivateNetwork): own subnet and DHCP,
        /// NAT to the outside, unreachable from outside.
        case nat
        /// Directly on a host interface's network.  Needs the
        /// com.apple.vm.networking entitlement, which Apple grants on request.
        case bridged
    }
    var mode: Mode = .nat
    /// BSD name of the host interface for bridged mode (e.g. en0).
    var bridgeInterface: String?
    /// DNS servers set in the guest; nil keeps what DHCP provides.
    var dns: [String]?
    /// The VM's fixed address on the private NAT network (assigned at its
    /// first start).
    var ip: String?
}

struct GuestAccount: Codable {
    var fullName: String
    var user: String
    var password: String

    /// 20 random letters and digits: typeable on any keyboard layout.
    static func generatePassword() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<20).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] })
    }
}

/// A disk macvm attaches but does not own: a raw image file on the host
/// (`file://` URL) or a disk of an external NBD server.  `label` is the
/// guest's serial number for it (nil for disks attached before labels).
struct NBDDiskRecord: Codable, Hashable {
    var url: String
    var readOnly: Bool
    var label: String?
}

struct ShareRecord: Codable, Hashable {
    var name: String
    var path: String
    var readOnly: Bool
}

struct SnapshotMeta: Codable {
    var name: String
    var created: Date
    /// true = includes saved memory/device state (snapshots/<name>/State.vzvmsave).
    var live: Bool
    /// Hardware at snapshot time; restored with the snapshot.
    var cpuCount: Int?
    var memoryBytes: UInt64?
    var displayWidth: Int?
    var displayHeight: Int?
    var shares: [ShareRecord]
    /// Disks that existed (and so carry this qcow2 snapshot).
    var diskCount: Int?
}

/// One VM is one folder, ~/Documents/macvm/<name>/:
///
///     vm.yaml             all settings (VMSettings), hardware identity, snapshot list
///     disk0.qcow2 …       disks (macvm's qcow2 engine; snapshots live inside them)
///     nvram.bin           NVRAM — a binary file the framework opens and writes itself
///     snapshots/<snap>/   nvram.bin (and State.vzvmsave for live snapshots)
///     guest-tools/        regenerated each boot; shared read-only as "macvm-tools"
///     .lock, control.sock, nbd.sock   runtime only
///
/// A disposable clone exists only in the app's memory (DisposableRegistry):
/// its settings are there, and `url` is its runtime folder
/// <library>/lazy_cache/<name>/ (NVRAM copy, sockets, lock, guest tools),
/// which exists only while it runs.
struct VMBundle {
    let url: URL
    /// An in-memory disposable clone.
    var isDisposableClone = false

    var settingsURL: URL      { url.appendingPathComponent("vm.yaml") }
    var auxStorageURL: URL    { url.appendingPathComponent("nvram.bin") }
    func diskURL(_ index: Int) -> URL { url.appendingPathComponent("disk\(index).qcow2") }
    var guestToolsURL: URL    { url.appendingPathComponent("guest-tools") }
    var controlSocketURL: URL { url.appendingPathComponent("control.sock") }
    /// Where the control socket really lives (falls back to /tmp for long paths).
    var controlSocketPath: String { socketPath(for: controlSocketURL) }
    var nbdSocketURL: URL     { url.appendingPathComponent("nbd.sock") }
    /// Saved machine state of a suspended VM (resumed by the next start).
    var suspendedURL: URL     { url.appendingPathComponent("suspended") }
    var suspendedStateURL: URL { suspendedURL.appendingPathComponent("State.vzvmsave") }
    var suspendedSharesURL: URL { suspendedURL.appendingPathComponent("shares.json") }
    var isSuspended: Bool { FileManager.default.fileExists(atPath: suspendedStateURL.path) }
    var nbdSocketPath: String { socketPath(for: nbdSocketURL) }
    var name: String          { url.lastPathComponent }

    var exists: Bool {
        if isDisposableClone { return DisposableRegistry.shared.settings(name) != nil }
        return FileManager.default.fileExists(atPath: settingsURL.path)
            || FileManager.default.fileExists(atPath: url.appendingPathComponent(Legacy.settings).path)
    }

    var isInstalled: Bool { (try? loadSettings())?.installed == true }

    /// The library this VM is in.
    var libraryRoot: URL {
        if isDisposableClone {
            // <home>/lazy_cache/<name> belongs to the library's vms/; a
            // lazy_cache inside any other folder of VMs belongs to that folder.
            let cache = url.deletingLastPathComponent().standardizedFileURL
            if cache == Library.lazyCache(in: Library.root).standardizedFileURL { return Library.root }
            return cache.deletingLastPathComponent()
        }
        return url.deletingLastPathComponent()
    }

    /// Another VM of the same library (a folder, or a disposable clone).
    func sibling(_ name: String) -> VMBundle {
        Library.bundle(named: name, in: libraryRoot)
    }

    /// Everything this VM has on disk (for host space shown in tables).
    var footprintURLs: [URL] { [url] }

    /// The folder whose disk<N>.qcow2 hold this VM's disks.
    func storage(_ settings: VMSettings) -> VMBundle {
        (settings.linked?.storage ?? settings.disposable?.storage).map { sibling($0) } ?? self
    }

    /// This VM's disks, through the process-wide DiskRegistry (a linked
    /// clone and its base share their image files).
    func openDisks(_ settings: VMSettings) throws -> [QCOW2Disk] {
        if let d = settings.disposable {
            throw MacVMError("\(name) is a disposable clone of \(d.parent) › \(d.snapshot): it has no disks of its own and keeps no changes")
        }
        let store = storage(settings)
        return try settings.diskSizes.indices.map { i in
            let url = store.diskURL(i)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MacVMError("missing disk \(url.lastPathComponent) in \(store.url.path)")
            }
            return QCOW2Disk(image: try DiskRegistry.image(url), head: settings.linked?.head)
        }
    }

    func createDirectory() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func loadSettings() throws -> VMSettings {
        if isDisposableClone {
            guard let s = DisposableRegistry.shared.settings(name) else {
                throw MacVMError("no disposable clone named \(name) (they live only while Scriptable MacVM runs)")
            }
            return s
        }
        try migrateIfNeeded()
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            throw MacVMError("no VM at \(url.path) — run `macvm install` first")
        }
        let text = try String(contentsOf: settingsURL, encoding: .utf8)
        do {
            return try YAMLDecoder().decode(VMSettings.self, from: text)
        } catch {
            throw MacVMError("\(settingsURL.path): \(error)")
        }
    }

    func save(_ settings: VMSettings) throws {
        if isDisposableClone { return try DisposableRegistry.shared.update(name, settings) }
        let enc = YAMLEncoder()
        enc.headerComment = "MacVM virtual machine \"\(name)\". Edit only while the VM is stopped."
        try enc.encode(settings).write(to: settingsURL, atomically: true, encoding: .utf8)
    }

    /// Load, change, save.
    @discardableResult
    func update(_ change: (inout VMSettings) throws -> Void) throws -> VMSettings {
        var s = try loadSettings()
        try change(&s)
        try save(s)
        return s
    }

    func loadHardwareModel(_ settings: VMSettings) throws -> VZMacHardwareModel {
        guard let data = settings.hardwareModel, let model = VZMacHardwareModel(dataRepresentation: data) else {
            throw MacVMError("vm.yaml has no valid hardwareModel")
        }
        guard model.isSupported else { throw MacVMError("this host cannot run the guest's hardware model") }
        return model
    }

    func loadMachineIdentifier(_ settings: VMSettings) throws -> VZMacMachineIdentifier {
        guard let data = settings.machineIdentifier, let id = VZMacMachineIdentifier(dataRepresentation: data) else {
            throw MacVMError("vm.yaml has no valid machineIdentifier")
        }
        return id
    }

    /// Creates (replacing) the qcow2 disks described by `settings`.
    func createDisks(_ settings: VMSettings) throws {
        for (i, bytes) in settings.diskSizes.enumerated() {
            let url = diskURL(i)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try QCOW2Image.create(at: url, size: bytes)
        }
    }

    /// Host bytes used by the disk files (qcow2 grows as the guest writes).
    var diskAllocatedBytes: UInt64? {
        guard let settings = try? loadSettings(), settings.linked == nil, settings.disposable == nil else { return nil }
        var total: UInt64 = 0
        for i in settings.diskSizes.indices {
            let values = try? diskURL(i).resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            total += UInt64(values?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Host bytes used by everything in the VM folder (for a standalone VM
    /// that includes the disk files, with their snapshots and the data of
    /// linked clones stored in them).
    var folderAllocatedBytes: UInt64 { allocatedBytes(under: url) }

    // MARK: Migration from the earlier multi-file layout

    private enum Legacy {
        static let settings = "settings.json"
        static let hardwareModel = "HardwareModel"
        static let machineIdentifier = "MachineIdentifier"
        static let installed = ".installed"
        static let aux = "AuxiliaryStorage"
        static let meta = "meta.json"
    }

    private struct LegacySettings: Codable {
        var cpuCount: Int
        var memoryBytes: UInt64
        var diskBytes: UInt64
        var extraDiskBytes: [UInt64]?
        var macAddress: String
        var displayWidth: Int?
        var displayHeight: Int?
        var shares: [ShareRecord]?
    }

    private struct LegacyMeta: Codable {
        var name: String
        var created: Date
        var live: Bool
        var shares: [ShareRecord]
    }

    /// Folds settings.json, HardwareModel, MachineIdentifier, .installed and
    /// per-snapshot meta.json/settings.json into vm.yaml, and renames
    /// AuxiliaryStorage to nvram.bin.  No-op once vm.yaml exists.
    func migrateIfNeeded() throws {
        guard !isDisposableClone else { return }
        let fm = FileManager.default
        let legacySettings = url.appendingPathComponent(Legacy.settings)
        guard !fm.fileExists(atPath: settingsURL.path), fm.fileExists(atPath: legacySettings.path) else { return }

        let old = try JSONDecoder().decode(LegacySettings.self, from: Data(contentsOf: legacySettings))
        var s = VMSettings(cpuCount: old.cpuCount, memoryBytes: old.memoryBytes, diskBytes: old.diskBytes,
                           macAddress: old.macAddress, displayWidth: old.displayWidth ?? 1920,
                           displayHeight: old.displayHeight ?? 1200, shares: old.shares)
        s.extraDiskBytes = old.extraDiskBytes
        s.hardwareModel = try? Data(contentsOf: url.appendingPathComponent(Legacy.hardwareModel))
        s.machineIdentifier = try? Data(contentsOf: url.appendingPathComponent(Legacy.machineIdentifier))
        s.installed = fm.fileExists(atPath: url.appendingPathComponent(Legacy.installed).path)

        let oldAux = url.appendingPathComponent(Legacy.aux)
        if fm.fileExists(atPath: oldAux.path) && !fm.fileExists(atPath: auxStorageURL.path) {
            try fm.moveItem(at: oldAux, to: auxStorageURL)
        }

        var snapshots: [SnapshotMeta] = []
        let snapRoot = url.appendingPathComponent("snapshots")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for dir in (try? fm.contentsOfDirectory(at: snapRoot, includingPropertiesForKeys: nil)) ?? [] {
            let metaURL = dir.appendingPathComponent(Legacy.meta)
            guard let data = try? Data(contentsOf: metaURL), let m = try? decoder.decode(LegacyMeta.self, from: data) else { continue }
            var hw: LegacySettings?
            if let d = try? Data(contentsOf: dir.appendingPathComponent(Legacy.settings)) {
                hw = try? JSONDecoder().decode(LegacySettings.self, from: d)
            }
            snapshots.append(SnapshotMeta(name: m.name, created: m.created, live: m.live,
                                          cpuCount: hw?.cpuCount, memoryBytes: hw?.memoryBytes,
                                          displayWidth: hw?.displayWidth, displayHeight: hw?.displayHeight,
                                          shares: m.shares, diskCount: hw.map { 1 + ($0.extraDiskBytes?.count ?? 0) }))
            let snapAux = dir.appendingPathComponent(Legacy.aux)
            if fm.fileExists(atPath: snapAux.path) {
                try? fm.moveItem(at: snapAux, to: dir.appendingPathComponent("nvram.bin"))
            }
            try? fm.removeItem(at: metaURL)
            try? fm.removeItem(at: dir.appendingPathComponent(Legacy.settings))
        }
        s.snapshots = snapshots.isEmpty ? nil : snapshots.sorted { $0.created < $1.created }

        try save(s)
        for file in [Legacy.settings, Legacy.hardwareModel, Legacy.machineIdentifier, Legacy.installed] {
            try? fm.removeItem(at: url.appendingPathComponent(file))
        }
        log("migrated \(name) to vm.yaml")
    }
}

/// Host bytes allocated to the files under `url`, or to `url` itself if it
/// is a file (0 if it does not exist).
func allocatedBytes(under url: URL) -> UInt64 {
    let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
    if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
        return UInt64(v.totalFileAllocatedSize ?? 0)
    }
    guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
    var total: UInt64 = 0
    for case let f as URL in e {
        guard let v = try? f.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
        total += UInt64(v.totalFileAllocatedSize ?? 0)
    }
    return total
}

func formatBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
}

func log(_ message: String) {
    writeStderr("macvm: " + message + "\n")
    if let url = LogFiles.processLog { LogFiles.appendLine(message, to: url) }
}

/// Writes to a standard stream without ever taking the process down.
/// FileHandle.write(_:) raises an Objective-C exception when the reader has
/// gone away (EPIPE, e.g. output piped to `head`, or a closed terminal),
/// which aborts the process -- and a `macvm run` process with it, killing
/// its VM.  Plain write(2) just returns an error, which is ignored here.
func writeFD(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard var p = raw.baseAddress else { return }
        var left = raw.count
        while left > 0 {
            let n = Darwin.write(fd, p, left)
            if n > 0 { p += n; left -= n; continue }
            if n < 0 && errno == EINTR { continue }
            return   // EPIPE or any other error: drop the output
        }
    }
}

func writeStderr(_ data: Data) { writeFD(STDERR_FILENO, data) }
func writeStderr(_ text: String) { writeFD(STDERR_FILENO, Data(text.utf8)) }
func writeStdout(_ data: Data) { writeFD(STDOUT_FILENO, data) }
