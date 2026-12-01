import Darwin
import Foundation

/// Exclusive lock held by the process that owns the VM (`run` or `install`).
/// Snapshot commands use it to tell whether the guest is running and which
/// process to signal for a live snapshot.
///
/// A disposable clone's lock lives in its runtime folder (lazy_cache/<name>/),
/// created here and removed — with everything in it — when the lock is
/// released, while still held, so nothing of it stays on disk.
final class BundleLock {
    private let fd: Int32
    private let removeOnRelease: URL?

    private init(fd: Int32, removeOnRelease: URL?) {
        self.fd = fd
        self.removeOnRelease = removeOnRelease
    }

    deinit {
        if let dir = removeOnRelease { try? FileManager.default.removeItem(at: dir) }
        close(fd)
    }

    static func lockURL(_ bundle: VMBundle) -> URL { bundle.url.appendingPathComponent(".lock") }

    static func acquire(_ bundle: VMBundle, purpose: String) throws -> BundleLock {
        if bundle.isDisposableClone {
            try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        }
        let fd = open(lockURL(bundle).path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw MacVMError("cannot open \(lockURL(bundle).path): \(String(cString: strerror(errno)))") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            let who = holder(bundle).map { " (\($0.purpose), pid \($0.pid))" } ?? ""
            throw MacVMError("this VM is already in use\(who)")
        }
        let text = "\(getpid()) \(purpose)\n"
        ftruncate(fd, 0)
        _ = text.withCString { write(fd, $0, strlen($0)) }
        return BundleLock(fd: fd, removeOnRelease: bundle.isDisposableClone ? bundle.url : nil)
    }

    /// The process holding the lock, or nil if the VM is not in use.
    static func holder(_ bundle: VMBundle) -> (pid: pid_t, purpose: String)? {
        let fd = open(lockURL(bundle).path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return nil
        }
        guard let text = try? String(contentsOf: lockURL(bundle), encoding: .utf8) else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1)
        guard let first = parts.first, let pid = pid_t(first.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let purpose = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "unknown"
        return (pid, purpose)
    }
}

/// Snapshots are handled entirely by macvm:
///   * disk contents: a qcow2 internal snapshot named <NAME> inside every
///     disk<N>.qcow2 (copy-on-write in macvm's qcow2 engine);
///   * metadata and hardware-at-the-time: the `snapshots` list in vm.yaml;
///   * <vm>/snapshots/<NAME>/: nvram.bin, plus State.vzvmsave for live snapshots.
/// No host filesystem features are used.
struct SnapshotStore {
    let bundle: VMBundle

    var root: URL { bundle.url.appendingPathComponent("snapshots") }
    func directory(_ name: String) -> URL { root.appendingPathComponent(name) }
    func stateURL(_ name: String) -> URL { directory(name).appendingPathComponent("State.vzvmsave") }
    private func partialDirectory(_ name: String) -> URL { root.appendingPathComponent(".\(name).partial") }
    private var nvramName: String { bundle.auxStorageURL.lastPathComponent }

    static func validate(name: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !name.isEmpty, !name.hasPrefix("."),
              name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MacVMError("snapshot names may use letters, digits, '.', '_' and '-' (got \"\(name)\")")
        }
    }

    func list() -> [SnapshotMeta] {
        ((try? bundle.loadSettings())?.snapshots ?? []).sorted { $0.created < $1.created }
    }

    func exists(_ name: String) -> Bool {
        list().contains { $0.name == name }
    }

    func meta(_ name: String) throws -> SnapshotMeta {
        guard let m = list().first(where: { $0.name == name }) else { throw MacVMError("no snapshot named \"\(name)\"") }
        return m
    }

    /// Opens the VM's disks for an offline operation.  The caller must hold
    /// the BundleLock (so no running VM is writing them).
    func openDisks() throws -> [QCOW2Disk] {
        try bundle.openDisks(try bundle.loadSettings())
    }

    /// Starts a snapshot: returns an empty scratch directory.  A live
    /// snapshot writes State.vzvmsave into it before calling `commit`.
    func begin(_ name: String, force: Bool, disks: [QCOW2Disk]) throws -> URL {
        try SnapshotStore.validate(name: name)
        if exists(name) || disks.contains(where: { $0.hasSnapshot(name) }) {
            guard force else { throw MacVMError("snapshot \"\(name)\" already exists (use --force to replace it)") }
            try delete(name, disks: disks)
        }
        let partial = partialDirectory(name)
        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        return partial
    }

    /// Takes the qcow2 snapshot of every disk, saves the NVRAM, records the
    /// snapshot in vm.yaml.  The disks must be quiet (VM stopped, or paused
    /// for a live snapshot).
    func commit(_ name: String, scratch: URL, live: Bool, shares: [ShareRecord], disks: [QCOW2Disk]) throws {
        var done: [QCOW2Disk] = []
        do {
            for disk in disks {
                try disk.flush()
                try disk.createSnapshot(name)
                try disk.flush()
                done.append(disk)
            }
            try copyFileData(bundle.auxStorageURL, to: scratch.appendingPathComponent(nvramName))
            let final = directory(name)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: scratch, to: final)
            try bundle.update { s in
                let meta = SnapshotMeta(name: name, created: Date(), live: live,
                                        cpuCount: s.cpuCount, memoryBytes: s.memoryBytes,
                                        displayWidth: s.displayWidth, displayHeight: s.displayHeight,
                                        shares: shares, diskCount: disks.count)
                s.snapshots = (s.snapshots ?? []).filter { $0.name != name } + [meta]
            }
        } catch {
            for disk in done { try? disk.deleteSnapshot(name) }
            try? FileManager.default.removeItem(at: directory(name))
            throw error
        }
    }

    func abort(scratch: URL) {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Reverts the disks to the snapshot and restores NVRAM and the
    /// hardware settings it was taken with.  The VM must be stopped.
    func restore(_ name: String, disks: [QCOW2Disk]) throws {
        let meta = try meta(name)
        let snapshotDisks = Array(disks.prefix(meta.diskCount ?? disks.count))
        for disk in snapshotDisks where !disk.hasSnapshot(name) {
            throw MacVMError("\(disk.url.lastPathComponent) has no snapshot \"\(name)\"")
        }
        for disk in snapshotDisks {
            try disk.revert(to: name)
            try disk.flush()
        }
        let savedNVRAM = directory(name).appendingPathComponent(nvramName)
        if FileManager.default.fileExists(atPath: savedNVRAM.path) {
            try copyFileData(savedNVRAM, to: bundle.auxStorageURL)
        }
        try bundle.update { s in
            if let v = meta.cpuCount { s.cpuCount = v }
            if let v = meta.memoryBytes { s.memoryBytes = v }
            if let v = meta.displayWidth { s.displayWidth = v }
            if let v = meta.displayHeight { s.displayHeight = v }
            s.shares = meta.shares.isEmpty ? nil : meta.shares
        }
    }

    /// A disposable clone reads its snapshot itself: the snapshot must stay
    /// (and keep its contents) while the clone exists.
    func refuseIfDisposableUsers(_ name: String) throws {
        let users = VMOps.disposableUsers(of: bundle, snapshot: name)
        if !users.isEmpty {
            throw MacVMError("disposable clone\(users.count > 1 ? "s" : "") \(users.map(\.name).joined(separator: ", ")) "
                             + "run\(users.count > 1 ? "" : "s") on snapshot \"\(name)\": delete \(users.count > 1 ? "them" : "it") first")
        }
    }

    func delete(_ name: String, disks: [QCOW2Disk]) throws {
        try refuseIfDisposableUsers(name)
        for disk in disks where disk.hasSnapshot(name) {
            try disk.deleteSnapshot(name)
            try disk.image.reclaimFreeSpace()          // the host gets the space back now
        }
        try? FileManager.default.removeItem(at: directory(name))
        try bundle.update { s in
            let remaining = (s.snapshots ?? []).filter { $0.name != name }
            s.snapshots = remaining.isEmpty ? nil : remaining
        }
    }

    /// Size of the snapshot's side files (disk contents live in the qcow2 files).
    func logicalSize(_ name: String) -> UInt64 {
        let dir = directory(name)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { total, url in
            total + UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
}

/// Copies a file with plain reads and writes, skipping holes so a sparse
/// disk image stays sparse.  Deliberately filesystem-neutral: no clonefile,
/// no copyfile (which would clone on APFS), no volume features of any kind.
func copyFileData(_ source: URL, to destination: URL) throws {
    let src = open(source.path, O_RDONLY)
    guard src >= 0 else { throw MacVMError("cannot open \(source.path): \(String(cString: strerror(errno)))") }
    defer { close(src) }
    var st = stat()
    guard fstat(src, &st) == 0 else { throw MacVMError("stat \(source.path): \(String(cString: strerror(errno)))") }

    let tmp = destination.path + ".partial"
    unlink(tmp)
    let dst = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard dst >= 0 else { throw MacVMError("cannot create \(tmp): \(String(cString: strerror(errno)))") }
    var ok = false
    defer {
        close(dst)
        if !ok { unlink(tmp) }
    }
    _ = fcntl(src, F_NOCACHE, 1)
    _ = fcntl(dst, F_NOCACHE, 1)
    guard ftruncate(dst, st.st_size) == 0 else {
        throw MacVMError("truncate \(tmp): \(String(cString: strerror(errno)))")
    }

    let chunk = 8 << 20
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
    defer { buffer.deallocate() }
    var pos: off_t = 0
    while pos < st.st_size {
        let dataStart = lseek(src, pos, SEEK_DATA)
        if dataStart < 0 {
            if errno == ENXIO { break }          // only a hole remains
            throw MacVMError("seek \(source.path): \(String(cString: strerror(errno)))")
        }
        var dataEnd = lseek(src, dataStart, SEEK_HOLE)
        if dataEnd < 0 { dataEnd = st.st_size }
        var off = dataStart
        while off < dataEnd {
            let want = Int(min(off_t(chunk), dataEnd - off))
            let n = pread(src, buffer, want, off)
            if n < 0 {
                if errno == EINTR { continue }
                throw MacVMError("read \(source.path): \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            var written = 0
            while written < n {
                let w = pwrite(dst, buffer + written, n - written, off + off_t(written))
                if w < 0 {
                    if errno == EINTR { continue }
                    throw MacVMError("write \(tmp): \(String(cString: strerror(errno)))")
                }
                written += w
            }
            off += off_t(n)
        }
        pos = dataEnd
    }
    if fcntl(dst, F_FULLFSYNC) != 0 { _ = fsync(dst) }
    guard rename(tmp, destination.path) == 0 else {
        throw MacVMError("rename \(tmp): \(String(cString: strerror(errno)))")
    }
    ok = true
}
