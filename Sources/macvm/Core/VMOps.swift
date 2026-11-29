import Foundation
import Virtualization

/// Operations on a VM that is not running in the calling process.  Shared by
/// the CLI (when the app is not running) and the app.  Anything touching the
/// qcow2 disks either takes the VM's lock or, when the caller runs the VM
/// itself, uses its already-open disks (`disks:`).
enum VMOps {
    static func withLock<T>(_ bundle: VMBundle, _ purpose: String, _ body: () throws -> T) throws -> T {
        let lock: BundleLock
        do { lock = try BundleLock.acquire(bundle, purpose: purpose) } catch {
            throw MacVMError("\(error) — stop it first")
        }
        return try withExtendedLifetime(lock) { try body() }
    }

    // MARK: Snapshots

    /// Disk snapshot of a stopped VM.
    static func saveSnapshot(_ bundle: VMBundle, name: String, force: Bool) throws {
        try withLock(bundle, "snapshot") {
            let store = SnapshotStore(bundle: bundle)
            let disks = try store.openDisks()
            let settings = try bundle.loadSettings()
            let scratch = try store.begin(name, force: force, disks: disks)
            do {
                try store.commit(name, scratch: scratch, live: false, shares: settings.shares ?? [], disks: disks)
            } catch {
                store.abort(scratch: scratch)
                throw error
            }
        }
    }

    /// Reverts a stopped VM to a snapshot.  Returns its metadata.
    @discardableResult
    static func restoreSnapshot(_ bundle: VMBundle, name: String) throws -> SnapshotMeta {
        try withLock(bundle, "snapshot") {
            let store = SnapshotStore(bundle: bundle)
            let meta = try store.meta(name)
            try store.restore(name, disks: try store.openDisks())
            return meta
        }
    }

    /// Deletes a snapshot.  Pass `disks` when the caller is running the VM.
    static func deleteSnapshot(_ bundle: VMBundle, name: String, disks: [QCOW2Image]? = nil) throws {
        let store = SnapshotStore(bundle: bundle)
        guard store.exists(name) else { throw MacVMError("no snapshot named \"\(name)\"") }
        if let disks {
            try store.delete(name, disks: disks)
        } else {
            try withLock(bundle, "snapshot") { try store.delete(name, disks: try store.openDisks()) }
        }
    }

    // MARK: Settings

    struct HardwareChange: Codable {
        var cpus: Int?
        var memoryGB: Int?
        var displayWidth: Int?
        var displayHeight: Int?
    }

    /// Changes CPUs / memory / display size of a stopped VM.
    static func setHardware(_ bundle: VMBundle, _ change: HardwareChange) throws -> VMSettings {
        try withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            if let cpus = change.cpus {
                let range = VZVirtualMachineConfiguration.minimumAllowedCPUCount...VZVirtualMachineConfiguration.maximumAllowedCPUCount
                guard range.contains(cpus) else { throw MacVMError("cpus must be \(range.lowerBound)–\(range.upperBound)") }
                s.cpuCount = cpus
            }
            if let gb = change.memoryGB {
                let bytes = UInt64(gb) << 30
                guard bytes >= VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                      bytes <= VZVirtualMachineConfiguration.maximumAllowedMemorySize else {
                    throw MacVMError("memory out of range")
                }
                s.memoryBytes = bytes
            }
            if let w = change.displayWidth, let h = change.displayHeight {
                guard (640...8192).contains(w), (480...8192).contains(h) else { throw MacVMError("display size out of range") }
                s.displayWidth = w
                s.displayHeight = h
            }
            try bundle.save(s)
            return s
        }
    }

    /// Adds diskN.qcow2 of `gigabytes` to a stopped VM.  Returns its index.
    static func addDisk(_ bundle: VMBundle, gigabytes: Int) throws -> Int {
        guard gigabytes > 0 else { throw MacVMError("disk size must be positive") }
        return try withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            let index = s.diskSizes.count
            let bytes = UInt64(gigabytes) << 30
            try QCOW2Image.create(at: bundle.diskURL(index), size: bytes)
            s.extraDiskBytes = (s.extraDiskBytes ?? []) + [bytes]
            try bundle.save(s)
            return index
        }
    }

    /// Shares apply at the next boot, so they can change while running.
    static func addShare(_ bundle: VMBundle, spec: String) throws -> SharedFolder {
        let share = try SharedFolder.parse(spec)
        var s = try bundle.loadSettings()
        var shares = s.shares ?? []
        shares.removeAll { $0.name == share.name }
        shares.append(share.record)
        s.shares = shares
        try bundle.save(s)
        return share
    }

    static func removeShare(_ bundle: VMBundle, name: String) throws {
        var s = try bundle.loadSettings()
        guard (s.shares ?? []).contains(where: { $0.name == name }) else { throw MacVMError("no share named \(name)") }
        s.shares = (s.shares ?? []).filter { $0.name != name }
        try bundle.save(s)
    }
}
