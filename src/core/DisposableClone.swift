import Darwin
import Foundation
import MacVMBlockCache
import MacVMYAML

/// The disposable clones of the library.  They exist only in the app's
/// memory: the app's registry is the real one; a CLI process gets a
/// read-only copy from the app (AppRequest .disposables) the first time it
/// needs one.  Each entry also counts as a reference on its snapshot and
/// base: deleting, replacing or compacting them is refused while it exists.
final class DisposableRegistry {
    static let shared = DisposableRegistry()

    struct Entry: Codable {
        var name: String
        var settings: VMSettings
    }

    private let lock = NSLock()
    private var entries: [String: VMSettings] = [:]
    private var loaded = false
    /// This process is the app: it owns the clones.
    private(set) var isAuthoritative = false

    func becomeAuthoritative() {
        lock.lock(); defer { lock.unlock() }
        isAuthoritative = true
        loaded = true
    }

    /// CLI: the app's clones, fetched once.
    private func loadIfNeeded() {
        lock.lock()
        let need = !loaded
        loaded = true
        lock.unlock()
        guard need else { return }
        var found: [String: VMSettings] = [:]
        if AppClient.isAppRunning, let reply = try? AppClient.request(AppRequest(cmd: .disposables)), let list = reply.disposables {
            for e in list { found[e.name] = e.settings }
        }
        // An app of an earlier version keeps its disposable clones as
        // lazy_cache/clones/<name>.yaml: read those too (read-only).
        let legacy = LazyCache.directory.appendingPathComponent("clones", isDirectory: true)
        for f in (try? FileManager.default.contentsOfDirectory(atPath: legacy.path)) ?? [] where f.hasSuffix(".yaml") {
            let name = String(f.dropLast(5))
            if found[name] == nil, let text = try? String(contentsOf: legacy.appendingPathComponent(f), encoding: .utf8),
               let s = try? YAMLDecoder().decode(VMSettings.self, from: text) {
                found[name] = s
            }
        }
        lock.lock(); defer { lock.unlock() }
        for (k, v) in found where entries[k] == nil { entries[k] = v }
    }

    /// The running app keeps disposable clones in memory (older apps did not).
    static var appSupportsInMemoryClones: Bool {
        (try? AppClient.request(AppRequest(cmd: .disposables)))?.disposables != nil
    }

    func settings(_ name: String) -> VMSettings? {
        loadIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return entries[name]
    }

    func names() -> [String] {
        loadIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return entries.keys.sorted()
    }

    var all: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.map { Entry(name: $0.key, settings: $0.value) }.sorted { $0.name < $1.name }
    }

    /// Adds or changes a clone (the app only).
    func update(_ name: String, _ settings: VMSettings) throws {
        lock.lock(); defer { lock.unlock() }
        guard isAuthoritative else {
            throw MacVMError("disposable clones live in Scriptable MacVM: change \(name) through the app (it must be running)")
        }
        entries[name] = settings
    }

    func remove(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        entries[name] = nil
    }

    func rename(_ old: String, to new: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard isAuthoritative else { throw MacVMError("disposable clones live in Scriptable MacVM: rename \(old) through the app") }
        guard let s = entries.removeValue(forKey: old) else { throw MacVMError("no disposable clone named \(old)") }
        entries[new] = s
    }
}

/// A disposable clone runs on a snapshot of another VM without writing any
/// disk file.  Reads come from the snapshot's clusters (immutable while the
/// snapshot exists); the guest's writes go to a BlockCache (RAM share from
/// the library-wide pool, then an unlinked file in lazy_cache/) and are
/// thrown away when it stops, so every run starts from the snapshot again.
struct DisposableClone: Codable, Equatable {
    /// The VM it was made from: its parent in the VM tree.
    var parent: String
    /// The parent's snapshot it runs on.
    var snapshot: String
    /// The VM folder whose disk files hold that snapshot (the tree's root).
    var storage: String
    /// The snapshot's entry name in those files ("<head>@<snapshot>" when
    /// the parent is a linked clone).
    var entry: String
}

extension VMSettings {
    /// The VM and snapshot a linked or disposable clone was made from.
    var origin: (parent: String, snapshot: String)? {
        if let l = linked { return (l.parent, l.snapshot) }
        if let d = disposable { return (d.parent, d.snapshot) }
        return nil
    }

    var kindName: String {
        disposable != nil ? "disposable clone" : linked != nil ? "linked clone" : "base"
    }
}

/// RAM limits for the block caches of disposable clones, for the whole
/// library (`cache.yaml`): `totalBytes` for all running disposable clones
/// together (across processes), `perVMBytes` at most for one.
struct DisposableCacheConfig: Codable, Equatable {
    var totalBytes: UInt64 = 4 << 30
    var perVMBytes: UInt64 = 1 << 30
    /// All RAM disks of all VMs together (nil: half the host's memory).
    var ramDiskTotalBytes: UInt64?
    /// Free space file disks must leave on the host volume (nil: 20 GB).
    var minFreeBytes: UInt64?

    static var url: URL { _ = Library.root; return Library.configDirectory.appendingPathComponent("cache.yaml") }

    static func load() -> DisposableCacheConfig {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let c = try? YAMLDecoder().decode(DisposableCacheConfig.self, from: text) else { return DisposableCacheConfig() }
        return c
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Library.configDirectory, withIntermediateDirectories: true)
        let enc = YAMLEncoder()
        enc.headerComment = "MacVM: RAM for the write caches of disposable clones."
        try enc.encode(self).write(to: DisposableCacheConfig.url, atomically: true, encoding: .utf8)
    }
}

/// `<library>/lazy_cache/`: where caches spill when their RAM share is
/// full.  Files there are unlinked as soon as they are created; anything
/// left is from a process that no longer runs.
///
///     <name>/              a running clone's runtime folder: NVRAM copy,
///                          sockets, lock, guest tools, file disks (removed at stop)
///     cache-<pid>-XXXXXX   spill files (unlinked as soon as created)
///     .ram-shares          the RAM pools' ledgers (removed when empty)
///     .ramdisk-shares
/// The app removes the whole folder when it quits and when it launches.
enum LazyCache {
    /// Removes lazy_cache entirely (app quit, and app launch: leftovers of
    /// a crash).
    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    static var directory: URL { Library.lazyCache(in: Library.root) }
    static var pool: RAMPool { RAMPool(ledger: directory.appendingPathComponent(".ram-shares")) }

    /// Removes what processes that ended left behind: spill files and
    /// runtime folders nobody holds the lock of.
    static func removeStale(in dir: URL = directory) {
        BlockCache.removeStaleFiles(in: dir)
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !name.hasPrefix(".") {
            let sub = dir.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let lock = sub.appendingPathComponent(".lock").path
            let fd = open(lock, O_RDONLY)
            if fd < 0 {
                // No lock (yet): leave a folder that may be being set up right now.
                let age = (try? fm.attributesOfItem(atPath: sub.path)[.modificationDate] as? Date).map { -$0.timeIntervalSinceNow } ?? 0
                if age > 60 { try? fm.removeItem(at: sub) }
                continue
            }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { try? fm.removeItem(at: sub) }     // removed while we hold it
            close(fd)
        }
    }
}

// MARK: Reading a snapshot

/// Read-only view of one internal snapshot of a qcow2 file.  Opens the
/// file O_RDONLY and takes no lock: the snapshot's L1/L2 tables and data
/// clusters are never changed in place while it exists (writers copy
/// shared clusters first), so this is safe while another process writes
/// the image's active disk or its linked clones' heads.
final class QCOW2SnapshotReader {
    let url: URL
    let entry: String
    let size: UInt64
    let clusterSize: Int

    private let fd: Int32
    private let clusterBits: Int
    private let l2Entries: Int
    private let l1: [UInt64]
    private var l2Cache: [UInt64: [UInt64]] = [:]
    private let lock = NSLock()

    private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
    private static let compressedFlag: UInt64 = 1 << 62
    private static let zeroFlag: UInt64 = 1

    init(url: URL, entry: String) throws {
        // The header and snapshot table can be mid-update by a writer in
        // another process; a bad parse is retried.
        var parsed: (QCOW2Image.Snapshot, UInt32)?
        var lastError: Error = MacVMError("cannot read \(url.lastPathComponent)")
        for attempt in 0..<5 {
            do {
                let img = try QCOW2Image(url: url, readOnly: true)
                guard let snap = img.snapshots.first(where: { $0.name == entry }) else {
                    throw MacVMError("\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent) has no snapshot \"\(entry)\"")
                }
                parsed = (snap, img.clusterBits)
                break
            } catch {
                lastError = error
                if attempt < 4 { usleep(50_000) }
            }
        }
        guard let (snap, bits) = parsed else { throw lastError }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw MacVMError("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        do {
            let d = try QCOW2Image.preadExact(fd, count: Int(snap.l1Size) * 8, at: snap.l1Offset)
            l1 = (0..<Int(snap.l1Size)).map { d.be64(at: $0 * 8) }
        } catch {
            close(fd)
            throw error
        }
        self.url = url
        self.entry = entry
        self.fd = fd
        self.size = snap.diskSize
        self.clusterBits = Int(bits)
        self.clusterSize = 1 << Int(bits)
        self.l2Entries = (1 << Int(bits)) / 8
    }

    deinit { close(fd) }

    func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let cluster = pos >> UInt64(clusterBits)
            let inCluster = Int(pos & UInt64(clusterSize - 1))
            let n = min(length - done, clusterSize - inCluster)
            let host = try dataCluster(l1i: Int(cluster / UInt64(l2Entries)), l2i: Int(cluster % UInt64(l2Entries)))
            if host == 0 {
                memset(buffer + done, 0, n)
            } else {
                try preadFull(buffer + done, n, host + UInt64(inCluster))
            }
            done += n
        }
    }

    private func dataCluster(l1i: Int, l2i: Int) throws -> UInt64 {
        guard l1i < l1.count else { return 0 }
        let l2Off = l1[l1i] & QCOW2SnapshotReader.offsetMask
        guard l2Off != 0 else { return 0 }
        let e = try l2Table(l2Off)[l2i]
        if e & QCOW2SnapshotReader.compressedFlag != 0 { throw MacVMError("compressed qcow2 clusters are not supported") }
        if e & QCOW2SnapshotReader.zeroFlag != 0 { return 0 }
        return e & QCOW2SnapshotReader.offsetMask
    }

    private func l2Table(_ off: UInt64) throws -> [UInt64] {
        lock.lock(); defer { lock.unlock() }
        if let t = l2Cache[off] { return t }
        let d = try QCOW2Image.preadExact(fd, count: clusterSize, at: off, allowShort: true)
        var t = [UInt64](repeating: 0, count: l2Entries)
        for i in 0..<min(l2Entries, d.count / 8) { t[i] = d.be64(at: i * 8) }
        if l2Cache.count >= 2048 { l2Cache.removeAll(keepingCapacity: true) }
        l2Cache[off] = t
        return t
    }

    private func preadFull(_ dst: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
        var got = 0
        while got < count {
            let n = pread(fd, dst + got, count - got, off_t(offset) + off_t(got))
            if n < 0 {
                if errno == EINTR { continue }
                throw MacVMError("read \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            if n == 0 { memset(dst + got, 0, count - got); return }
            got += n
        }
    }
}

// MARK: Disks of a running disposable clone

/// One disk: the snapshot underneath, the block cache on top.
final class DisposableDisk: BlockDevice {
    let reader: QCOW2SnapshotReader
    let cache: BlockCache

    init(reader: QCOW2SnapshotReader, ramBytes: Int) throws {
        self.reader = reader
        cache = try BlockCache(size: reader.size, blockSize: reader.clusterSize, ramBytes: ramBytes,
                               spillDirectory: LazyCache.directory) { dst, offset, length in
            try reader.read(into: dst, offset: offset, length: length)
        }
    }

    var size: UInt64 { reader.size }
    var readOnly: Bool { false }
    var clusterSize: Int { reader.clusterSize }

    func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        try cache.read(into: buffer, offset: offset, length: length)
    }

    func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws {
        try cache.write(from: buffer, offset: offset, length: length)
    }

    func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws {
        try cache.discard(offset: offset, length: length, zeroPartial: zeroPartial)
    }

    func flush() throws { try cache.flush() }
}

/// All disks of a running disposable clone and its RAM share.  `close()`
/// drops every change, deletes the spill files and gives the RAM back.
final class DisposableStorage {
    let disks: [DisposableDisk]
    let share: RAMShare

    init(bundle: VMBundle, settings: VMSettings) throws {
        guard let d = settings.disposable else { throw MacVMError("\(bundle.name) is not a disposable clone") }
        LazyCache.removeStale()
        let store = bundle.sibling(d.storage)
        let readers = try settings.diskSizes.indices.map { i in
            try QCOW2SnapshotReader(url: store.diskURL(i), entry: d.entry)
        }
        let config = DisposableCacheConfig.load()
        let granule = (readers.map(\.clusterSize).max() ?? 65536) * max(1, readers.count)
        share = try LazyCache.pool.reserve(owner: bundle.name, want: Int(clamping: config.perVMBytes),
                                           total: Int(clamping: config.totalBytes), granule: granule)
        do {
            // The share is split evenly over the disks.
            let each = share.bytes / max(1, readers.count)
            disks = try readers.map { try DisposableDisk(reader: $0, ramBytes: each) }
        } catch {
            share.release()
            throw error
        }
    }

    deinit { close() }

    /// Bytes in the spill files (0 while everything fits in RAM).
    var spillBytes: UInt64 { disks.reduce(0) { $0 + $1.cache.statistics.spillFileBytes } }

    func close() {
        for d in disks { d.cache.close() }
        share.release()
        LazyCache.removeStale()
    }
}
