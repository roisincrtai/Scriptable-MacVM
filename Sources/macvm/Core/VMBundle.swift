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
struct VMBundle {
    let url: URL

    var settingsURL: URL      { url.appendingPathComponent("vm.yaml") }
    var auxStorageURL: URL    { url.appendingPathComponent("nvram.bin") }
    func diskURL(_ index: Int) -> URL { url.appendingPathComponent("disk\(index).qcow2") }
    var guestToolsURL: URL    { url.appendingPathComponent("guest-tools") }
    var controlSocketURL: URL { url.appendingPathComponent("control.sock") }
    /// Where the control socket really lives (falls back to /tmp for long paths).
    var controlSocketPath: String { socketPath(for: controlSocketURL) }
    var nbdSocketURL: URL     { url.appendingPathComponent("nbd.sock") }
    var nbdSocketPath: String { socketPath(for: nbdSocketURL) }
    var name: String          { url.lastPathComponent }

    var exists: Bool {
        FileManager.default.fileExists(atPath: settingsURL.path)
            || FileManager.default.fileExists(atPath: url.appendingPathComponent(Legacy.settings).path)
    }

    var isInstalled: Bool { (try? loadSettings())?.installed == true }

    func createDirectory() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func loadSettings() throws -> VMSettings {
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
        guard let settings = try? loadSettings() else { return nil }
        var total: UInt64 = 0
        for i in settings.diskSizes.indices {
            let values = try? diskURL(i).resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            total += UInt64(values?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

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

func formatBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
}

func log(_ message: String) {
    FileHandle.standardError.write(("macvm: " + message + "\n").data(using: .utf8)!)
}
