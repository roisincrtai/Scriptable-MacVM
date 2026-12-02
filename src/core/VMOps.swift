import Foundation
import Virtualization

/// Operations on a VM that is not running in the calling process.  Shared by
/// the CLI (when the app is not running) and the app.  Anything touching the
/// qcow2 disks either takes the VM's lock or, when the caller runs the VM
/// itself, uses its already-open disks (`disks:`).
enum VMOps {
    /// Changes that would make a suspended VM's saved state unusable.
    static func refuseIfSuspended(_ bundle: VMBundle, _ what: String) throws {
        if bundle.isSuspended {
            throw MacVMError("\(bundle.name) is suspended: start it (it resumes) or discard the saved state before you \(what)")
        }
    }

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
        if force { try SnapshotStore(bundle: bundle).refuseIfDisposableUsers(name) }   // before opening any disk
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
        try refuseIfSuspended(bundle, "restore a snapshot")
        return try withLock(bundle, "snapshot") {
            let store = SnapshotStore(bundle: bundle)
            let meta = try store.meta(name)
            try store.restore(name, disks: try store.openDisks())
            return meta
        }
    }

    /// Deletes a snapshot.  Pass `disks` when the caller is running the VM.
    static func deleteSnapshot(_ bundle: VMBundle, name: String, disks: [QCOW2Disk]? = nil) throws {
        let store = SnapshotStore(bundle: bundle)
        guard store.exists(name) else { throw MacVMError("no snapshot named \"\(name)\"") }
        try store.refuseIfDisposableUsers(name)
        if let disks {
            try store.delete(name, disks: disks)
        } else {
            try withLock(bundle, "snapshot") { try store.delete(name, disks: try store.openDisks()) }
        }
    }

    // MARK: Rename

    /// Renames a stopped VM (its folder, or a disposable clone's definition).  Linked clones that point at it
    /// (as parent or as the owner of their disk files) follow.
    static func renameVM(_ bundle: VMBundle, to newName: String) throws {
        try Library.validate(name: newName)
        guard !Library.nameTaken(newName, in: bundle.libraryRoot) else { throw MacVMError("a VM named \"\(newName)\" already exists") }
        try refuseIfRunningLinked(bundle)
        let children = linkedChildren(of: bundle), dependents = linkedDependents(of: bundle)
        try withLock(bundle, "rename") {
            if bundle.isDisposableClone {
                // A disposable clone is an entry in the app's memory.
                try Library.validateDisposable(name: newName)
                try DisposableRegistry.shared.rename(bundle.name, to: newName)
            } else {
                try FileManager.default.moveItem(at: bundle.url, to: bundle.libraryRoot.appendingPathComponent(newName, isDirectory: true))
                // Its logs follow.
                let logs = Library.logsDirectory
                try? FileManager.default.moveItem(at: logs.appendingPathComponent(bundle.name), to: logs.appendingPathComponent(newName))
            }
        }
        var seen = Set<String>()
        for c in children + dependents where seen.insert(c.name).inserted {
            try c.update { s in
                if s.linked?.parent == bundle.name { s.linked?.parent = newName }
                if s.linked?.storage == bundle.name { s.linked?.storage = newName }
                if s.disposable?.parent == bundle.name { s.disposable?.parent = newName }
                if s.disposable?.storage == bundle.name { s.disposable?.storage = newName }
            }
        }
    }

    /// A VM whose files other running VMs use cannot move.
    private static func refuseIfRunningLinked(_ bundle: VMBundle) throws {
        for d in linkedDependents(of: bundle) where BundleLock.holder(d) != nil {
            throw MacVMError("\(d.name) is running on \(bundle.name)'s disks: stop it first")
        }
    }

    /// Renames a snapshot: its record, side files and disk entries.  Pass
    /// `disks` when the caller is running the VM.  Clones made from it keep
    /// pointing at it.
    static func renameSnapshot(_ bundle: VMBundle, from old: String, to new: String, disks: [QCOW2Disk]? = nil) throws {
        try SnapshotStore.validate(name: new)
        let store = SnapshotStore(bundle: bundle)
        _ = try store.meta(old)
        guard !store.exists(new) else { throw MacVMError("snapshot \"\(new)\" already exists") }
        func body(_ disks: [QCOW2Disk]) throws {
            for disk in disks where disk.hasSnapshot(old) {
                try disk.renameSnapshot(old, to: new)
                try disk.flush()
            }
            if FileManager.default.fileExists(atPath: store.directory(old).path) {
                try FileManager.default.moveItem(at: store.directory(old), to: store.directory(new))
            }
            try bundle.update { s in
                if let i = s.snapshots?.firstIndex(where: { $0.name == old }) { s.snapshots?[i].name = new }
            }
            for c in linkedChildren(of: bundle) {
                try c.update { s in
                    if s.linked?.snapshot == old { s.linked?.snapshot = new }
                    if s.disposable?.snapshot == old, let entry = s.disposable?.entry {
                        // The snapshot's entry in the image files was renamed above.
                        s.disposable?.snapshot = new
                        s.disposable?.entry = entry == old ? new : String(entry.dropLast(old.count)) + new
                    }
                }
            }
        }
        if let users = disposableUsers(of: bundle, snapshot: old).filter({ BundleLock.holder($0) != nil }).first {
            throw MacVMError("disposable clone \(users.name) is running on \"\(old)\": stop it first")
        }
        if let disks { try body(disks) } else { try withLock(bundle, "snapshot") { try body(try store.openDisks()) } }
    }

    // MARK: Linked clones

    /// Creates linked clone `name` of `source` at its snapshot `snapshot`.
    /// The clone gets no disk files: its disks are new heads inside the
    /// tree root's images, sharing every cluster of the snapshot until the
    /// clone writes.  It is a machine of its own — a new machine identifier
    /// and MAC address, NAT networking, and its guest's computer name is set
    /// to `hostname` (default: `name`) at its first boot.  A live
    /// snapshot's memory state belongs to the source's hardware identity,
    /// so the clone boots afresh.  `source` may be running, and may itself
    /// be a linked clone (the new one then shares the same root images).
    @discardableResult
    static func clone(_ source: VMBundle, snapshot: String, name: String, hostname: String? = nil) throws -> VMSettings {
        try Library.validate(name: name)
        guard !Library.nameTaken(name, in: source.libraryRoot) else { throw MacVMError("a VM named \"\(name)\" already exists") }
        let dest = VMBundle(url: source.libraryRoot.appendingPathComponent(name, isDirectory: true))
        let host = hostname ?? name
        guard isHostname(host) else {
            throw MacVMError("computer names may use letters, digits and '-' (got \"\(host)\")")
        }
        let src = try source.loadSettings()
        guard src.installed == true else { throw MacVMError("\(source.name) is not installed yet") }
        guard src.disposable == nil else { throw MacVMError("\(source.name) is a disposable clone: it has no snapshots") }
        let meta = try SnapshotStore(bundle: source).meta(snapshot)
        let disks = Array(try source.openDisks(src).prefix(meta.diskCount ?? src.diskSizes.count))
        let head = "clone:" + UUID().uuidString.lowercased()

        var made: [QCOW2Disk] = []
        do {
            for disk in disks {
                try disk.image.createHead(head, from: disk.entryName(snapshot))
                made.append(disk)
            }
            for disk in made { try disk.flush() }
            try dest.createDirectory()
            let nvram = SnapshotStore(bundle: source).directory(snapshot).appendingPathComponent(source.auxStorageURL.lastPathComponent)
            try copyFileData(FileManager.default.fileExists(atPath: nvram.path) ? nvram : source.auxStorageURL,
                             to: dest.auxStorageURL)
            var s = src
            s.macAddress = VZMACAddress.randomLocallyAdministered().string
            s.machineIdentifier = src.usesGenericPlatform ? VZGenericMachineIdentifier().dataRepresentation
                                              : VZMacMachineIdentifier().dataRepresentation
            s.snapshots = nil
            s.extraDisks = nil          // its own disks only: none are part of a snapshot
            s.pendingHostname = host
            // Its own address (assigned below); only DNS carries over.
            s.network = PrivateNetworkConfig.load().newVMNetwork(dns: src.network?.dns)
            s.diskBytes = disks[0].size
            s.extraDiskBytes = disks.count > 1 ? disks.dropFirst().map(\.size) : nil
            if let v = meta.cpuCount { s.cpuCount = v }
            if let v = meta.memoryBytes { s.memoryBytes = v }
            if let v = meta.displayWidth { s.displayWidth = v }
            if let v = meta.displayHeight { s.displayHeight = v }
            s.shares = meta.shares.isEmpty ? nil : meta.shares
            s.linked = LinkedClone(parent: source.name, snapshot: snapshot,
                                   storage: source.storage(src).name, head: head)
            try dest.save(s)
            // A Linux clone keeps its base's cloud-init seed (same account and agent).
            if src.usesGenericPlatform, FileManager.default.fileExists(atPath: source.seedURL.path) {
                try copyFileData(source.seedURL, to: dest.seedURL)
                chmod(dest.seedURL.path, 0o600)
            }
            try PrivateNetwork.ensureAddress(dest)
            return try dest.loadSettings()
        } catch {
            for disk in made { try? disk.image.deleteSnapshot(name: head) }
            try? FileManager.default.removeItem(at: dest.url)
            throw error
        }
    }

    /// Creates disposable clone `name` of `source` at its snapshot
    /// `snapshot`.  It exists only in the app's memory (DisposableRegistry;
    /// call this in the app) and writes no file: its run reads the snapshot
    /// and keeps its writes in a block cache, and when it stops it is gone.  Otherwise it is a machine of its own like a linked clone
    /// (machine identifier, MAC address, NAT address, computer name — set
    /// at every boot, since nothing persists).  `source` may be running.
    @discardableResult
    static func cloneDisposable(_ source: VMBundle, snapshot: String, name: String, hostname: String? = nil) throws -> VMSettings {
        try Library.validate(name: name)
        try Library.validateDisposable(name: name)
        guard !Library.nameTaken(name, in: source.libraryRoot) else { throw MacVMError("a VM named \"\(name)\" already exists") }
        let dest = Library.disposableBundle(named: name, in: source.libraryRoot)
        let host = hostname ?? name
        guard isHostname(host) else {
            throw MacVMError("computer names may use letters, digits and '-' (got \"\(host)\")")
        }
        let src = try source.loadSettings()
        guard src.installed == true else { throw MacVMError("\(source.name) is not installed yet") }
        guard src.disposable == nil else { throw MacVMError("\(source.name) is a disposable clone: it has no snapshots") }
        let meta = try SnapshotStore(bundle: source).meta(snapshot)
        let store = source.storage(src)
        let entry = src.linked.map { "\($0.head)@\(snapshot)" } ?? snapshot
        // Read-only: the snapshot must be in every disk it covers.
        let count = meta.diskCount ?? src.diskSizes.count
        let sizes = try (0..<count).map { i in try QCOW2SnapshotReader(url: store.diskURL(i), entry: entry).size }
        guard !sizes.isEmpty else { throw MacVMError("snapshot \"\(snapshot)\" has no disks") }

        // Nothing is written: the NVRAM is copied from the snapshot into its
        // runtime folder when it starts, and the Linux seed is the parent's.
        guard DisposableRegistry.shared.isAuthoritative else {
            throw MacVMError("disposable clones live in Scriptable MacVM: open it first (they exist only while it runs)")
        }
        do {
            var s = src
            s.macAddress = VZMACAddress.randomLocallyAdministered().string
            s.machineIdentifier = src.usesGenericPlatform ? VZGenericMachineIdentifier().dataRepresentation
                                              : VZMacMachineIdentifier().dataRepresentation
            s.snapshots = nil
            s.extraDisks = nil          // its own disks only: none are part of a snapshot
            s.pendingHostname = host
            s.network = PrivateNetworkConfig.load().newVMNetwork(dns: src.network?.dns)
            s.diskBytes = sizes[0]
            s.extraDiskBytes = sizes.count > 1 ? Array(sizes.dropFirst()) : nil
            if let v = meta.cpuCount { s.cpuCount = v }
            if let v = meta.memoryBytes { s.memoryBytes = v }
            if let v = meta.displayWidth { s.displayWidth = v }
            if let v = meta.displayHeight { s.displayHeight = v }
            s.shares = meta.shares.isEmpty ? nil : meta.shares
            s.linked = nil
            s.disposable = DisposableClone(parent: source.name, snapshot: snapshot, storage: store.name, entry: entry)
            try dest.save(s)
            try PrivateNetwork.ensureAddress(dest)
            return try dest.loadSettings()
        } catch {
            DisposableRegistry.shared.remove(name)
            throw error
        }
    }

    /// Copies its snapshot's NVRAM into a disposable clone's runtime folder
    /// (each run starts from the snapshot).
    static func resetDisposableNVRAM(_ bundle: VMBundle, _ d: DisposableClone) throws {
        let parent = bundle.sibling(d.parent)
        let saved = SnapshotStore(bundle: parent).directory(d.snapshot).appendingPathComponent(bundle.auxStorageURL.lastPathComponent)
        let source = FileManager.default.fileExists(atPath: saved.path) ? saved : parent.auxStorageURL
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try copyFileData(source, to: bundle.auxStorageURL)
    }

    /// VMs cloned from `bundle` (its children in the VM tree), linked or disposable.
    static func linkedChildren(of bundle: VMBundle) -> [VMBundle] {
        siblings(of: bundle).filter { (try? $0.loadSettings())?.origin?.parent == bundle.name }
    }

    /// Every VM whose disks live in `bundle`'s image files (linked clones,
    /// and disposable clones reading its snapshots).
    static func linkedDependents(of bundle: VMBundle) -> [VMBundle] {
        siblings(of: bundle).filter {
            let s = try? $0.loadSettings()
            return s?.linked?.storage == bundle.name || s?.disposable?.storage == bundle.name
        }
    }

    /// Disposable clones running on `bundle`'s snapshot `snapshot`.
    static func disposableUsers(of bundle: VMBundle, snapshot: String) -> [VMBundle] {
        siblings(of: bundle).filter {
            guard let d = (try? $0.loadSettings())?.disposable else { return false }
            return d.parent == bundle.name && d.snapshot == snapshot
        }
    }

    /// The other VMs of the library (folders and disposable clones).
    private static func siblings(of bundle: VMBundle) -> [VMBundle] {
        Library.all(in: bundle.libraryRoot).filter { $0.name != bundle.name }
    }

    /// Deletes a stopped VM.  A linked clone gives its disks (heads) and its
    /// snapshots back to the base images and its folder is removed; a
    /// standalone VM's folder goes to the Trash.  A VM that others were
    /// cloned from cannot be deleted while those clones exist.
    static func deleteVM(_ bundle: VMBundle) throws {
        if let child = linkedChildren(of: bundle).first ?? linkedDependents(of: bundle).first {
            let kind = (try? child.loadSettings())?.kindName ?? "linked clone"
            throw MacVMError("\(child.name) is a \(kind) of \(bundle.name): delete it first")
        }
        if bundle.isDisposableClone {
            // Only an entry in memory (the lock's release removes any runtime folder).
            try withLock(bundle, "delete") { DisposableRegistry.shared.remove(bundle.name) }
            return
        }
        let linked = try withLock(bundle, "delete") { () -> Bool in
            let s = try bundle.loadSettings()
            if s.linked != nil {
                for disk in try bundle.openDisks(s) {
                    for snap in s.snapshots ?? [] where disk.hasSnapshot(snap.name) { try disk.deleteSnapshot(snap.name) }
                    if let head = disk.head, disk.image.hasEntry(head) { try disk.image.deleteSnapshot(name: head) }
                    try disk.image.reclaimFreeSpace()
                }
            }
            return s.linked != nil
        }
        try? FileManager.default.removeItem(at: bundle.logsURL)
        if linked {
            try FileManager.default.removeItem(at: bundle.url)
        } else {
            // Its file disks are deleted, not kept in the Trash with the rest.
            try? FileManager.default.removeItem(at: bundle.extraDisksURL)
            try FileManager.default.trashItem(at: bundle.url, resultingItemURL: nil)
        }
    }

    static func isHostname(_ text: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        return !text.isEmpty && text.count <= 63 && !text.hasPrefix("-") && !text.hasSuffix("-")
            && text.unicodeScalars.allSatisfy { allowed.contains($0) }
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
        try refuseIfSuspended(bundle, "change hardware")
        return try withLock(bundle, "settings") {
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
        try refuseIfSuspended(bundle, "add a disk")
        return try withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            guard s.linked == nil else { throw MacVMError("\(bundle.name) is a linked clone: its disks live in \(s.linked!.storage)") }
            guard s.disposable == nil else { throw MacVMError("\(bundle.name) is a disposable clone: it keeps no disks") }
            let index = s.diskSizes.count
            let bytes = UInt64(gigabytes) << 30
            try QCOW2Image.create(at: bundle.diskURL(index), size: bytes)
            s.extraDiskBytes = (s.extraDiskBytes ?? []) + [bytes]
            try bundle.save(s)
            return index
        }
    }

    /// The form a `disk attach` / `detach` argument is stored in: a raw image
    /// path becomes the canonical file:// URL of an existing, checked image
    /// (call it where the path was typed: relative paths are resolved
    /// against the current directory); NBD URLs are kept as they are.
    static func normalizeAttachment(_ spec: String, library: URL = Library.root) throws -> String {
        if let u = URL(string: spec), u.isFileURL {
            return try ExternalImages.resolve(u.path, library: library).absoluteString
        }
        if spec.hasPrefix("/") || spec.hasPrefix("~") || spec.hasPrefix(".") || !spec.contains("://") {
            return try ExternalImages.resolve(spec, library: library).absoluteString
        }
        guard let u = URL(string: spec), ["nbd", "nbds", "nbd+unix", "nbds+unix"].contains(u.scheme ?? "") else {
            throw MacVMError("expected a raw image file path, nbd://HOST[:PORT]/EXPORT or nbd+unix:///EXPORT?socket=PATH, got \(spec)")
        }
        return spec
    }

    /// Attaches a disk macvm does not own (VM stopped; it shows up in the
    /// guest after the VM's own disks at the next boot): a raw image file on
    /// the host or a disk of an external NBD server.  For a disposable clone
    /// the record lives only in the app's memory.  The image itself is never
    /// changed, moved or deleted by macvm.  Returns the record.
    @discardableResult
    static func attachNBD(_ bundle: VMBundle, url urlIn: String, readOnly: Bool, label wanted: String? = nil) throws -> NBDDiskRecord {
        try refuseIfSuspended(bundle, "attach a disk")
        let url = try normalizeAttachment(urlIn, library: bundle.libraryRoot)
        let isFile = URL(string: url)?.isFileURL == true
        return try withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            var list = s.nbdDisks ?? []
            guard !list.contains(where: { $0.url == url }) else { throw MacVMError("\(isFile ? URL(string: url)!.path : url) is already attached to \(bundle.name)") }
            let taken = Set(list.compactMap(\.label) + s.extraDiskList.map(\.label))
            let label = wanted ?? {
                let stem = isFile ? "img" : "nbd"
                var n = 1
                while taken.contains("\(stem)\(n)") { n += 1 }
                return "\(stem)\(n)"
            }()
            try ExtraDisks.validate(label: label)
            guard !taken.contains(label) else { throw MacVMError("\(bundle.name) already has a disk labelled \(label)") }
            let record = NBDDiskRecord(url: url, readOnly: readOnly, label: label)
            list.append(record)
            s.nbdDisks = list
            try bundle.save(s)
            return record
        }
    }

    /// Detaches an attached disk by label, path or URL (VM stopped).  An
    /// image file stays where it is, untouched.  Returns the record.
    @discardableResult
    static func detachNBD(_ bundle: VMBundle, url spec: String) throws -> NBDDiskRecord {
        try refuseIfSuspended(bundle, "detach a disk")
        // The same file may be named by another path (symbolic links,
        // relative to the current directory), or be gone already.
        var candidates: Set<String> = [spec]
        if let u = URL(string: spec), u.isFileURL { candidates.insert(u.standardizedFileURL.absoluteString) }
        if spec.hasPrefix("/") || spec.hasPrefix("~") || spec.hasPrefix(".") || spec.contains("/") {
            let expanded = (spec as NSString).expandingTildeInPath
            let absolute = expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
            candidates.insert(URL(fileURLWithPath: absolute).standardizedFileURL.absoluteString)
            if let real = try? ExternalImages.canonicalExisting(absolute) { candidates.insert(real.absoluteString) }
        }
        return try withLock(bundle, "settings") {
            var s = try bundle.loadSettings()
            let list = s.nbdDisks ?? []
            guard let record = list.first(where: { $0.label == spec }) ?? list.first(where: { candidates.contains($0.url) }) else {
                throw MacVMError("\(bundle.name) has no attached disk \(spec) (see macvm disk \(bundle.name) list)")
            }
            s.nbdDisks = list.filter { $0 != record }
            if s.nbdDisks?.isEmpty == true { s.nbdDisks = nil }
            try bundle.save(s)
            return record
        }
    }

    /// Compacts every disk of a stopped VM (see QCOW2Image.compact).
    /// Guest-visible data and snapshots are unchanged, so a suspended VM can
    /// be compacted too.  Returns a summary.
    static func compact(_ bundle: VMBundle, progress: ((Double) -> Void)? = nil) throws -> String {
        try withLock(bundle, "compact") {
            let settings = try bundle.loadSettings()
            if let link = settings.linked {
                throw MacVMError("\(bundle.name) is a linked clone: compact \(link.storage), whose files hold its disks")
            }
            if settings.disposable != nil { throw MacVMError("\(bundle.name) is a disposable clone: it has no disks") }
            // A disposable clone in another process reads the snapshots' clusters without a lock.
            for d in linkedDependents(of: bundle) where BundleLock.holder(d) != nil {
                throw MacVMError("\(d.name) is running on \(bundle.name)'s disks: stop it first")
            }
            var before: UInt64 = 0, after: UInt64 = 0
            let count = settings.diskSizes.count
            for i in 0..<count {
                let img = try DiskRegistry.image(bundle.diskURL(i))
                let r = try img.compact { f in progress?((Double(i) + f) / Double(count)) }
                before += r.hostBytesBefore
                after += r.hostBytesAfter
            }
            return "compacted \(count) disk(s): \(formatBytes(before)) → \(formatBytes(after)) on the host"
        }
    }

    /// Network mode, bridge interface and DNS.  The attachment applies at the
    /// next boot; DNS also applies to a running guest (the caller does that).
    static func setNetwork(_ bundle: VMBundle, _ network: NetworkSettings) throws -> VMSettings {
        if network.mode == .bridged, let iface = network.bridgeInterface,
           !bridgeableInterfaces().contains(where: { $0.id == iface }) {
            throw MacVMError("no host interface \(iface); available: " + bridgeableInterfaces().map(\.id).joined(separator: ", "))
        }
        for server in network.dns ?? [] where !isIPAddress(server) {
            throw MacVMError("\(server) is not an IPv4 or IPv6 address")
        }
        if let ip = network.ip {
            let config = PrivateNetworkConfig.load()
            let (net, p) = try config.parsedSubnet()
            guard let addr = PrivateNetwork.parse(ip), addr & (~UInt32(0) << (32 - p)) == net,
                  addr > net + 1, addr < net | ~(~UInt32(0) << (32 - p)) else {
                throw MacVMError("\(ip) is not a VM address in the private network \(config.subnet)")
            }
            if let other = PrivateNetwork.allocations().first(where: { $0.ip == ip && $0.name != bundle.name }) {
                throw MacVMError("\(ip) is already \(other.name)'s address")
            }
        }
        var s = try bundle.loadSettings()
        s.network = (network == NetworkSettings()) ? nil : network
        try bundle.save(s)
        return s
    }

    /// Display size; also allowed while running (applied live by the caller).
    static func setDisplay(_ bundle: VMBundle, width: Int, height: Int) throws -> VMSettings {
        guard (640...8192).contains(width), (480...8192).contains(height) else { throw MacVMError("display size out of range") }
        var s = try bundle.loadSettings()
        s.displayWidth = width
        s.displayHeight = height
        try bundle.save(s)
        return s
    }

    static func isIPAddress(_ text: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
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
