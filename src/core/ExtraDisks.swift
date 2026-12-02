import Darwin
import Foundation
import MacVMBlockCache
import Virtualization

/// A disk macvm makes and owns for a VM, attached after the VM's own disks
/// and its attached images / NBD disks, in the order added.  The guest sees
/// the label as the disk's serial number (Linux: /dev/disk/by-id/virtio-LABEL).
///
///   file: a sparse raw image, <vm>/extra-disks/LABEL.img.  A disposable
///         clone's is created empty in its runtime folder (lazy_cache/<name>/)
///         at each start and goes with it at stop: nothing persists.
///   ram:  served from memory by the VM's own NBD server; allocated as the
///         guest writes, emptied at every stop.
struct ExtraDisk: Codable, Equatable {
    enum Kind: String, Codable { case file, ram }
    var kind: Kind
    var label: String
    var bytes: UInt64
}

extension VMSettings {
    var extraDiskList: [ExtraDisk] { extraDisks ?? [] }
    var ramDiskBytes: UInt64 { extraDiskList.filter { $0.kind == .ram }.reduce(0) { $0 + $1.bytes } }
    /// Every disk the guest sees except the Linux seed.
    var guestDiskCount: Int { diskSizes.count + (nbdDisks?.count ?? 0) + extraDiskList.count }
}

extension VMBundle {
    var extraDisksURL: URL { url.appendingPathComponent("extra-disks", isDirectory: true) }
    func extraDiskURL(_ label: String) -> URL { extraDisksURL.appendingPathComponent(label + ".img") }
}

extension RAMDisk: BlockDevice {
    var readOnly: Bool { false }
    var clusterSize: Int { 4096 }
    func flush() throws {}
}

enum ExtraDisks {
    /// Labels are the guest's serial numbers: at most 20 ASCII characters.
    static func validate(label: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !label.isEmpty, label.count <= 20, !label.hasPrefix("."), label.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MacVMError("disk labels are 1–20 letters, digits, '.', '_' or '-' (got \"\(label)\")")
        }
        try VZVirtioBlockDeviceConfiguration.validateBlockDeviceIdentifier(label)
    }

    static let maxFileBytes: UInt64 = 64 << 40

    /// The RAM pool for RAM disks of all VMs (all processes): a VM reserves
    /// the full size of its RAM disks when it starts.
    static var pool: RAMPool { RAMPool(ledger: LazyCache.directory.appendingPathComponent(".ramdisk-shares")) }

    /// Default limit for all RAM disks together: a quarter of the host's
    /// memory; it can be set up to half (the host and the VMs need the rest).
    static var defaultLimit: UInt64 { ProcessInfo.processInfo.physicalMemory / 4 }
    static var maxLimit: UInt64 { ProcessInfo.processInfo.physicalMemory / 2 }
    static var limit: UInt64 { min(DisposableCacheConfig.load().ramDiskTotalBytes ?? defaultLimit, maxLimit) }

    /// Free space a file disk must leave on the host volume, counting its
    /// full size (it is sparse, but the guest may fill it).
    static let defaultMinFree: UInt64 = 20 << 30
    static var minFree: UInt64 { DisposableCacheConfig.load().minFreeBytes ?? defaultMinFree }

    /// Refuses a file disk of `bytes` (or several, `bytes` in all) that could
    /// bring the host volume holding `url` below the safety margin.
    static func checkHostSpace(_ bytes: UInt64, at url: URL, what: String) throws {
        guard let free = freeBytes(at: url) else { return }
        let margin = minFree
        if free < bytes || free - bytes < margin {
            throw MacVMError("\(what) of \(formatBytes(bytes)) could leave the host volume with less than \(formatBytes(margin)) free "
                + "(\(formatBytes(free)) free now); use a smaller disk, free space, or change the margin "
                + "(macvm cache set --min-free SIZE)")
        }
    }

    static func freeBytes(at url: URL) -> UInt64? {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path) && dir.pathComponents.count > 1 { dir = dir.deletingLastPathComponent() }
        let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
    }

    /// Creates (or empties) a sparse raw image of `bytes`.
    static func createSparse(_ url: URL, bytes: UInt64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw MacVMError("cannot create \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard ftruncate(fd, off_t(bytes)) == 0 else { throw MacVMError("cannot size \(url.path): \(String(cString: strerror(errno)))") }
    }

    /// Adds a disk to a stopped VM.  Returns a note (e.g. a space warning) or nil.
    static func add(_ bundle: VMBundle, kind: ExtraDisk.Kind, bytes: UInt64, label wanted: String?) throws -> (ExtraDisk, String?) {
        guard bytes > 0, bytes % 512 == 0 else { throw MacVMError("disk size must be a non-zero multiple of 512 bytes") }
        try VMOps.refuseIfSuspended(bundle, "add a disk")
        var note: String?
        switch kind {
        case .file:
            guard bytes <= maxFileBytes else { throw MacVMError("a file disk can be at most \(formatBytes(maxFileBytes))") }
            // Counted with the VM's other file disks, which may fill up too.
            let others = ((try? bundle.loadSettings())?.extraDiskList ?? []).filter { $0.kind == .file }.reduce(0) { $0 + $1.bytes }
            try checkHostSpace(bytes + others, at: bundle.isDisposableClone ? LazyCache.directory : bundle.url,
                               what: others > 0 ? "\(bundle.name)'s file disks with this one" : "a file disk")
            note = nil
        case .ram:
            let cap = limit
            guard bytes <= cap else {
                throw MacVMError("a RAM disk of \(formatBytes(bytes)) exceeds the RAM-disk limit of \(formatBytes(cap)) "
                                 + "(macvm cache set --ram-disks SIZE, at most half the host's memory: \(formatBytes(maxLimit)))")
            }
        }
        return try VMOps.withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            var list = s.extraDiskList
            let label = wanted ?? {
                var n = 1
                while list.contains(where: { $0.label == "\(kind.rawValue)\(n)" })
                        || (s.nbdDisks ?? []).contains(where: { $0.label == "\(kind.rawValue)\(n)" }) { n += 1 }
                return "\(kind.rawValue)\(n)"
            }()
            try validate(label: label)
            guard !list.contains(where: { $0.label == label }), !(s.nbdDisks ?? []).contains(where: { $0.label == label }) else {
                throw MacVMError("\(bundle.name) already has a disk labelled \(label)")
            }
            if kind == .ram, s.ramDiskBytes + bytes > limit {
                throw MacVMError("\(bundle.name)'s RAM disks would need \(formatBytes(s.ramDiskBytes + bytes)), "
                                 + "more than the RAM-disk limit of \(formatBytes(limit))")
            }
            let disk = ExtraDisk(kind: kind, label: label, bytes: bytes)
            // A normal VM's file disk is made now and kept; a disposable
            // clone's is made at each start in its runtime folder.
            if kind == .file && !bundle.isDisposableClone {
                try createSparse(bundle.extraDiskURL(label), bytes: bytes)
            }
            list.append(disk)
            s.extraDisks = list
            do { try bundle.save(s) } catch {
                if kind == .file && !bundle.isDisposableClone { try? FileManager.default.removeItem(at: bundle.extraDiskURL(label)) }
                throw error
            }
            return (disk, note)
        }
    }

    /// Removes a disk from a stopped VM (a file disk's file is deleted).
    static func remove(_ bundle: VMBundle, label: String) throws {
        try VMOps.refuseIfSuspended(bundle, "remove a disk")
        try VMOps.withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            guard let disk = s.extraDiskList.first(where: { $0.label == label }) else {
                throw MacVMError("\(bundle.name) has no disk labelled \(label)")
            }
            s.extraDisks = s.extraDiskList.filter { $0.label != label }
            if s.extraDisks?.isEmpty == true { s.extraDisks = nil }
            try bundle.save(s)
            if disk.kind == .file && !bundle.isDisposableClone {
                try? FileManager.default.removeItem(at: bundle.extraDiskURL(label))
                rmdir(bundle.extraDisksURL.path)
            }
        }
    }
}

/// The extra disks of one run: file images ready, RAM disks allocated
/// lazily and their RAM reserved from the pool.  `close()` frees the RAM,
/// returns the reservation and, for a disposable clone, deletes the files.
final class ExtraDiskSet {
    let disks: [ExtraDisk]
    private(set) var ram: [String: RAMDisk] = [:]
    private var share: RAMShare?
    private let bundle: VMBundle

    init(bundle: VMBundle, settings: VMSettings) throws {
        self.bundle = bundle
        disks = settings.extraDiskList
        let ramBytes = settings.ramDiskBytes
        if ramBytes > 0 {
            let limit = ExtraDisks.limit
            let share = try ExtraDisks.pool.reserve(owner: bundle.name, want: Int(clamping: ramBytes), total: Int(clamping: limit))
            guard share.bytes == Int(clamping: ramBytes) else {
                let others = ExtraDisks.pool.shares().filter { $0.pid != getpid() || $0.owner != bundle.name }
                share.release()
                let used = others.reduce(0) { $0 + $1.bytes }
                throw MacVMError("\(bundle.name)'s RAM disks need \(formatBytes(ramBytes)), but only \(formatBytes(UInt64(max(0, Int(clamping: limit) - used)))) "
                    + "of the \(formatBytes(limit)) RAM-disk limit is free"
                    + (others.isEmpty ? "" : " (in use: " + others.map { "\($0.owner) \(formatBytes(UInt64($0.bytes)))" }.joined(separator: ", ") + ")")
                    + "; stop those VMs, shrink the disks or raise the limit (macvm cache set --ram-disks SIZE)")
            }
            self.share = share
        }
        do {
            // A disposable clone's file disks are made anew: check the space again.
            let fileBytes = disks.filter { $0.kind == .file }.reduce(0) { $0 + $1.bytes }
            if bundle.isDisposableClone && fileBytes > 0 {
                try ExtraDisks.checkHostSpace(fileBytes, at: bundle.url, what: "\(bundle.name)'s file disks")
            }
            for d in disks {
                switch d.kind {
                case .ram:
                    ram[d.label] = try RAMDisk(size: d.bytes)
                case .file:
                    let url = bundle.extraDiskURL(d.label)
                    if bundle.isDisposableClone {
                        try ExtraDisks.createSparse(url, bytes: d.bytes)       // empty at every start
                    } else {
                        guard FileManager.default.fileExists(atPath: url.path) else {
                            throw MacVMError("\(bundle.name)'s disk \(d.label) (\(url.path)) is missing; remove it with `macvm disk \(bundle.name) remove \(d.label)`")
                        }
                    }
                }
            }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        for r in ram.values { r.close() }
        ram = [:]
        share?.release()
        share = nil
        if bundle.isDisposableClone {
            try? FileManager.default.removeItem(at: bundle.extraDisksURL)
        }
    }

    static func exportName(_ label: String) -> String { "ram-" + label }

    /// One virtio block device per disk, in order, serial = label.
    func storageDevices(server: NBDServer, events: VZNetworkBlockDeviceStorageDeviceAttachmentDelegate) throws -> [VZStorageDeviceConfiguration] {
        try disks.map { d in
            let dev: VZVirtioBlockDeviceConfiguration
            switch d.kind {
            case .file:
                let attachment = try VZDiskImageStorageDeviceAttachment(
                    url: bundle.extraDiskURL(d.label), readOnly: false, cachingMode: .uncached, synchronizationMode: .full)
                dev = VZVirtioBlockDeviceConfiguration(attachment: attachment)
            case .ram:
                let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                    url: server.url(for: ExtraDiskSet.exportName(d.label)), timeout: 10, isForcedReadOnly: false, synchronizationMode: .full)
                attachment.delegate = events
                dev = VZVirtioBlockDeviceConfiguration(attachment: attachment)
            }
            dev.blockDeviceIdentifier = d.label
            return dev
        }
    }
}

extension ExtraDisk.Kind: Identifiable {
    var id: String { rawValue }
}
