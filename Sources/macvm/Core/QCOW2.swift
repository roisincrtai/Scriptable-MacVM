import Darwin
import Foundation

/// A self-contained qcow2 (QEMU copy-on-write v2/v3) image implementation:
/// create, read, write, flush, discard, and internal snapshots
/// (create / list / revert / delete).
///
/// Format reference: QEMU docs/interop/qcow2.txt.  Supported subset:
///   * version 2 and 3, 16-bit refcounts (refcount_order 4), no encryption,
///     no backing file, no external data file, no extended L2 entries;
///   * compressed clusters are rejected (macvm never writes them).
/// Images created here are version 3 with 64 KiB clusters and are readable
/// by qemu-img.
///
/// Metadata is written through on every change (data before the L2 entry
/// that points at it, refcount increments before references, decrements
/// after), so a crash can at worst leak clusters — never corrupt data.
/// Thread-safe: every public method takes an internal lock.
final class QCOW2Image {
    struct Snapshot {
        var id: String
        var name: String
        var l1Offset: UInt64
        var l1Size: UInt32
        var date: Date
        var vmClockNs: UInt64
        var vmStateSize: UInt64
        var diskSize: UInt64
    }

    static let magic: UInt32 = 0x5146_49FB          // "QFI\xfb"
    private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
    private static let copiedFlag: UInt64 = 1 << 63
    private static let compressedFlag: UInt64 = 1 << 62
    private static let zeroFlag: UInt64 = 1

    let url: URL
    let readOnly: Bool
    private(set) var size: UInt64
    let clusterBits: UInt32
    let version: UInt32
    var clusterSize: Int { 1 << Int(clusterBits) }
    private(set) var snapshots: [Snapshot] = []

    private let fd: Int32
    private let lock = NSLock()
    private let l2Entries: Int
    private let refsPerBlock: Int
    private let headerLength: UInt32
    private var l1: [UInt64]
    private let l1Offset: UInt64
    private let refTableOffset: UInt64
    private var refTable: [UInt64]
    private var refBlocks: [Int: [UInt16]] = [:]
    private var l2Cache: [UInt64: [UInt64]] = [:]
    private var snapshotsOffset: UInt64
    private var snapshotTableClusters: Int = 0
    private var freeHint = 0

    // MARK: Create / open

    /// Creates a new, empty version-3 image of `size` bytes.
    static func create(at url: URL, size: UInt64, clusterBits: UInt32 = 16) throws {
        guard size > 0, size % 512 == 0 else { throw MacVMError("qcow2 size must be a positive multiple of 512") }
        let cs = UInt64(1) << clusterBits
        let l2Entries = cs / 8
        let l1Size = (size + cs * l2Entries - 1) / (cs * l2Entries)
        let l1Clusters = max(1, (l1Size * 8 + cs - 1) / cs)
        let refsPerBlock = cs / 2
        guard 3 + l1Clusters < refsPerBlock else { throw MacVMError("qcow2 image too large") }

        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw MacVMError("cannot create \(url.path): \(String(cString: strerror(errno)))") }
        var ok = false
        defer {
            close(fd)
            if !ok { unlink(url.path) }
        }

        // Layout: cluster 0 header, 1 refcount table, 2 refcount block 0, 3… L1 table.
        let refTableOffset = cs
        let refBlockOffset = 2 * cs
        let l1Offset = 3 * cs
        let usedClusters = 3 + l1Clusters

        var header = Data(count: Int(cs))
        header.putBE32(magic, at: 0)
        header.putBE32(3, at: 4)                          // version
        header.putBE32(clusterBits, at: 20)
        header.putBE64(size, at: 24)
        header.putBE32(UInt32(l1Size), at: 36)
        header.putBE64(l1Offset, at: 40)
        header.putBE64(refTableOffset, at: 48)
        header.putBE32(1, at: 56)                         // refcount table clusters
        header.putBE32(4, at: 96)                         // refcount_order: 16-bit
        header.putBE32(112, at: 100)                      // header_length (104 + compression type + padding)
        // Byte 104: compression type 0 (zlib); bytes 112…119: end-of-extensions marker (zeros).
        try pwriteAll(fd, header, at: 0)

        var refTable = Data(count: Int(cs))
        refTable.putBE64(refBlockOffset, at: 0)
        try pwriteAll(fd, refTable, at: refTableOffset)

        var refBlock = Data(count: Int(cs))
        for i in 0..<Int(usedClusters) { refBlock.putBE16(1, at: i * 2) }
        try pwriteAll(fd, refBlock, at: refBlockOffset)

        try pwriteAll(fd, Data(count: Int(l1Clusters * cs)), at: l1Offset)
        guard ftruncate(fd, off_t(usedClusters * cs)) == 0 else {
            throw MacVMError("truncate \(url.path): \(String(cString: strerror(errno)))")
        }
        if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
        ok = true
    }

    private struct Parsed {
        var version: UInt32
        var clusterBits: UInt32
        var size: UInt64
        var headerLength: UInt32
        var l1: [UInt64]
        var l1Offset: UInt64
        var refTableOffset: UInt64
        var refTable: [UInt64]
        var snapshotsOffset: UInt64
        var snapshotTableClusters: Int
        var snapshots: [Snapshot]
    }

    init(url: URL, readOnly: Bool = false) throws {
        let fd = open(url.path, readOnly ? O_RDONLY : O_RDWR)
        guard fd >= 0 else { throw MacVMError("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        let p: Parsed
        do {
            p = try QCOW2Image.parse(fd: fd, name: url.lastPathComponent)
        } catch {
            close(fd)
            throw error
        }
        self.url = url
        self.readOnly = readOnly
        self.fd = fd
        version = p.version
        clusterBits = p.clusterBits
        size = p.size
        headerLength = p.headerLength
        l1 = p.l1
        l1Offset = p.l1Offset
        refTableOffset = p.refTableOffset
        refTable = p.refTable
        snapshotsOffset = p.snapshotsOffset
        snapshotTableClusters = p.snapshotTableClusters
        snapshots = p.snapshots
        l2Entries = (1 << Int(p.clusterBits)) / 8
        refsPerBlock = (1 << Int(p.clusterBits)) / 2
    }

    private static func parse(fd: Int32, name: String) throws -> Parsed {
        let h = try preadExact(fd, count: 104, at: 0, allowShort: true)
        guard h.count >= 72, h.be32(at: 0) == magic else { throw MacVMError("\(name) is not a qcow2 image") }
        let version = h.be32(at: 4)
        guard version == 2 || version == 3 else { throw MacVMError("unsupported qcow2 version \(version)") }
        guard h.be64(at: 8) == 0 else { throw MacVMError("qcow2 backing files are not supported") }
        let clusterBits = h.be32(at: 20)
        guard (9...21).contains(clusterBits) else { throw MacVMError("unsupported qcow2 cluster size") }
        let size = h.be64(at: 24)
        guard h.be32(at: 32) == 0 else { throw MacVMError("encrypted qcow2 images are not supported") }
        let l1Size = Int(h.be32(at: 36))
        let l1Offset = h.be64(at: 40)
        let refTableOffset = h.be64(at: 48)
        let refTableClusters = Int(h.be32(at: 56))
        let nbSnapshots = Int(h.be32(at: 60))
        let snapshotsOffset = h.be64(at: 64)
        var headerLength: UInt32 = 72
        if version == 3 {
            guard h.count >= 104 else { throw MacVMError("truncated qcow2 v3 header") }
            let incompatible = h.be64(at: 72)
            if incompatible & 1 != 0 { throw MacVMError("\(name) was not closed cleanly (dirty bit); repair it first") }
            if incompatible & 2 != 0 { throw MacVMError("\(name) is marked corrupt") }
            if incompatible & ~UInt64(3) != 0 {
                throw MacVMError("\(name) uses unsupported qcow2 features (0x\(String(incompatible, radix: 16)))")
            }
            guard h.be32(at: 96) == 4 else { throw MacVMError("only 16-bit qcow2 refcounts are supported") }
            headerLength = h.be32(at: 100)
        }
        let cs = 1 << Int(clusterBits)
        let l1Data = try preadExact(fd, count: l1Size * 8, at: l1Offset)
        let l1 = (0..<l1Size).map { l1Data.be64(at: $0 * 8) }
        let refData = try preadExact(fd, count: refTableClusters * cs, at: refTableOffset)
        let refTable = (0..<(refTableClusters * cs / 8)).map { refData.be64(at: $0 * 8) }

        var snapshots: [Snapshot] = []
        var snapshotTableClusters = 0
        if nbSnapshots > 0 {
            var off = snapshotsOffset
            for _ in 0..<nbSnapshots {
                let fixed = try preadExact(fd, count: 40, at: off)
                let idLen = Int(fixed.be16(at: 12))
                let nameLen = Int(fixed.be16(at: 14))
                let extraLen = Int(fixed.be32(at: 36))
                let rest = try preadExact(fd, count: extraLen + idLen + nameLen, at: off + 40)
                var stateSize = UInt64(fixed.be32(at: 32))
                var diskSize = size
                if extraLen >= 8 { stateSize = rest.be64(at: 0) }
                if extraLen >= 16 { diskSize = rest.be64(at: 8) }
                let id = String(decoding: rest[extraLen..<(extraLen + idLen)], as: UTF8.self)
                let snapName = String(decoding: rest[(extraLen + idLen)..<(extraLen + idLen + nameLen)], as: UTF8.self)
                let secs = Double(fixed.be32(at: 16)) + Double(fixed.be32(at: 20)) / 1e9
                snapshots.append(Snapshot(id: id, name: snapName, l1Offset: fixed.be64(at: 0),
                                          l1Size: fixed.be32(at: 8), date: Date(timeIntervalSince1970: secs),
                                          vmClockNs: fixed.be64(at: 24), vmStateSize: stateSize, diskSize: diskSize))
                off += UInt64((40 + extraLen + idLen + nameLen + 7) & ~7)
            }
            snapshotTableClusters = Int((off - snapshotsOffset + UInt64(cs) - 1) / UInt64(cs))
        }
        return Parsed(version: version, clusterBits: clusterBits, size: size, headerLength: headerLength,
                      l1: l1, l1Offset: l1Offset, refTableOffset: refTableOffset, refTable: refTable,
                      snapshotsOffset: snapshotsOffset, snapshotTableClusters: snapshotTableClusters,
                      snapshots: snapshots)
    }

    deinit {
        close(fd)
    }

    // MARK: Public I/O

    func read(offset: UInt64, length: Int) throws -> Data {
        var out = Data(count: length)
        try out.withUnsafeMutableBytes { raw in
            try read(into: raw.baseAddress!, offset: offset, length: length)
        }
        return out
    }

    func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        try checkRange(offset, length)
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let (l1i, l2i, inCluster) = split(pos)
            let n = min(length - done, clusterSize - inCluster)
            let dst = buffer + done
            let host = try dataCluster(l1i, l2i)
            if host == 0 {
                memset(dst, 0, n)
            } else {
                try QCOW2Image.preadInto(fd, dst, count: n, at: host + UInt64(inCluster))
            }
            done += n
        }
    }

    func write(_ data: Data, offset: UInt64) throws {
        try data.withUnsafeBytes { raw in
            try write(from: raw.baseAddress!, offset: offset, length: raw.count)
        }
    }

    func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw MacVMError("image is read-only") }
        try checkRange(offset, length)
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let (l1i, l2i, inCluster) = split(pos)
            let n = min(length - done, clusterSize - inCluster)
            try writeCluster(l1i, l2i, inCluster: inCluster, from: buffer + done, count: n)
            done += n
        }
    }

    /// Deallocates whole clusters in the range (they read back as zeros).
    /// Partial clusters at the edges are zero-filled when `zeroPartial`
    /// (WRITE_ZEROES) and left alone otherwise (TRIM is advisory).
    func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw MacVMError("image is read-only") }
        try checkRange(offset, Int(clamping: length))
        let cs = UInt64(clusterSize)
        var pos = offset
        let end = offset + length
        while pos < end {
            let (l1i, l2i, inCluster) = split(pos)
            let n = min(end - pos, cs - UInt64(inCluster))
            if inCluster == 0 && n == cs {
                try deallocate(l1i, l2i)
            } else if zeroPartial {
                let zeros = [UInt8](repeating: 0, count: Int(n))
                try zeros.withUnsafeBytes { raw in
                    try writeCluster(l1i, l2i, inCluster: inCluster, from: raw.baseAddress!, count: Int(n))
                }
            }
            pos += n
        }
    }

    func flush() throws {
        lock.lock(); defer { lock.unlock() }
        if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 {
            throw MacVMError("flush \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: Snapshots

    func createSnapshot(name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw MacVMError("image is read-only") }
        guard !name.isEmpty, name.utf8.count < 0xFFFF else { throw MacVMError("invalid snapshot name") }
        guard !snapshots.contains(where: { $0.name == name }) else {
            throw MacVMError("snapshot \"\(name)\" already exists in \(url.lastPathComponent)")
        }
        // 1. The active tree gains a second owner: +1 on every L2 table and data cluster.
        try adjustTree(l1, by: +1)
        // 2. Nothing is exclusively owned any more: clear COPIED everywhere.
        try rewriteActiveFlags()
        // 3. Copy the L1 table.
        let l1Bytes = l1.count * 8
        let l1Clusters = max(1, (l1Bytes + clusterSize - 1) / clusterSize)
        let snapL1 = try allocateRun(l1Clusters)
        var l1Data = Data(count: l1Clusters * clusterSize)
        for (i, e) in l1.enumerated() { l1Data.putBE64(e & ~QCOW2Image.copiedFlag, at: i * 8) }
        try QCOW2Image.pwriteAll(fd, l1Data, at: snapL1)
        // 4. Record it.
        let nextID = (snapshots.compactMap { Int($0.id) }.max() ?? 0) + 1
        snapshots.append(Snapshot(id: String(nextID), name: name, l1Offset: snapL1, l1Size: UInt32(l1.count),
                                  date: Date(), vmClockNs: 0, vmStateSize: 0, diskSize: size))
        try writeSnapshotTable()
    }

    /// Makes the active disk identical to the snapshot.  The snapshot stays.
    func revert(to name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw MacVMError("image is read-only") }
        guard let snap = snapshots.first(where: { $0.name == name }) else {
            throw MacVMError("no snapshot \"\(name)\" in \(url.lastPathComponent)")
        }
        guard snap.diskSize == size, Int(snap.l1Size) <= l1.count else {
            throw MacVMError("snapshot \"\(name)\" was taken at a different disk size")
        }
        var newL1 = try readL1(at: snap.l1Offset, count: Int(snap.l1Size))
        newL1 += [UInt64](repeating: 0, count: l1.count - newL1.count)
        newL1 = newL1.map { $0 & ~QCOW2Image.copiedFlag }
        try adjustTree(newL1, by: +1)        // now also owned by the active tree
        try adjustTree(l1, by: -1)           // the old active tree lets go
        l1 = newL1
        var data = Data(count: l1.count * 8)
        for (i, e) in l1.enumerated() { data.putBE64(e, at: i * 8) }
        try QCOW2Image.pwriteAll(fd, data, at: l1Offset)
        try rewriteActiveFlags()
    }

    func deleteSnapshot(name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !readOnly else { throw MacVMError("image is read-only") }
        guard let index = snapshots.firstIndex(where: { $0.name == name }) else {
            throw MacVMError("no snapshot \"\(name)\" in \(url.lastPathComponent)")
        }
        let snap = snapshots[index]
        let snapL1 = try readL1(at: snap.l1Offset, count: Int(snap.l1Size))
        snapshots.remove(at: index)
        try writeSnapshotTable()             // unlink first, then release its clusters
        try adjustTree(snapL1, by: -1)
        let l1Clusters = max(1, (Int(snap.l1Size) * 8 + clusterSize - 1) / clusterSize)
        for c in 0..<l1Clusters {
            try adjustRefcount(snap.l1Offset + UInt64(c * clusterSize), by: -1)
        }
        try rewriteActiveFlags()
    }

    /// Bytes of host file in use (allocated clusters × cluster size).
    func allocatedBytes() throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        var used: UInt64 = 0
        for b in 0..<refTable.count where refTable[b] & QCOW2Image.offsetMask != 0 {
            used += UInt64(try refBlock(b).filter { $0 != 0 }.count)
        }
        return used * UInt64(clusterSize)
    }

    // MARK: Consistency check

    struct CheckResult {
        var errors: [String] = []
        var leaked = 0
        var ok: Bool { errors.isEmpty }
    }

    /// Recomputes every cluster's refcount from the active and snapshot
    /// trees and compares with the stored refcounts and COPIED flags.
    func check() throws -> CheckResult {
        lock.lock(); defer { lock.unlock() }
        var expected: [Int: Int] = [:]
        func ref(_ off: UInt64, _ what: String, _ result: inout CheckResult) {
            guard off % UInt64(clusterSize) == 0 else {
                result.errors.append("\(what) at unaligned offset \(off)")
                return
            }
            expected[Int(off >> UInt64(clusterBits)), default: 0] += 1
        }
        var result = CheckResult()
        ref(0, "header", &result)
        for c in 0..<max(1, (refTable.count * 8) / clusterSize) {
            ref(refTableOffset + UInt64(c * clusterSize), "refcount table", &result)
        }
        for e in refTable where e & QCOW2Image.offsetMask != 0 { ref(e & QCOW2Image.offsetMask, "refcount block", &result) }
        let activeL1Clusters = max(1, (l1.count * 8 + clusterSize - 1) / clusterSize)
        for c in 0..<activeL1Clusters { ref(l1Offset + UInt64(c * clusterSize), "L1", &result) }
        if !snapshots.isEmpty {
            for c in 0..<snapshotTableClusters {
                ref(snapshotsOffset + UInt64(c * clusterSize), "snapshot table", &result)
            }
        }
        var trees: [(String, [UInt64])] = [("active", l1)]
        for s in snapshots {
            let sl1 = try readL1(at: s.l1Offset, count: Int(s.l1Size))
            let clusters = max(1, (Int(s.l1Size) * 8 + clusterSize - 1) / clusterSize)
            for c in 0..<clusters { ref(s.l1Offset + UInt64(c * clusterSize), "snapshot L1", &result) }
            trees.append(("snapshot \(s.name)", sl1))
        }
        for (_, tree) in trees {
            for e in tree {
                let l2Off = e & QCOW2Image.offsetMask
                guard l2Off != 0 else { continue }
                ref(l2Off, "L2", &result)
                for d in try l2Table(l2Off) {
                    let host = d & QCOW2Image.offsetMask
                    if d & QCOW2Image.compressedFlag != 0 { result.errors.append("compressed cluster"); continue }
                    if host != 0 { ref(host, "data", &result) }
                }
            }
        }
        let maxIndex = max(expected.keys.max() ?? 0, highestAllocatedIndex())
        for idx in 0...maxIndex {
            let stored = Int(try refcount(idx))
            let want = expected[idx] ?? 0
            if stored == want { continue }
            if want == 0 { result.leaked += 1 } else {
                result.errors.append("cluster \(idx): refcount \(stored), referenced \(want) time(s)")
            }
        }
        // COPIED must be set exactly when the referenced cluster's refcount is 1.
        for (i, e) in l1.enumerated() {
            let l2Off = e & QCOW2Image.offsetMask
            guard l2Off != 0 else { continue }
            let rc = try refcount(Int(l2Off >> UInt64(clusterBits)))
            if (e & QCOW2Image.copiedFlag != 0) != (rc == 1) {
                result.errors.append("L1[\(i)] COPIED flag wrong (refcount \(rc))")
            }
            guard rc == 1 else { continue }
            for (j, d) in try l2Table(l2Off).enumerated() {
                let host = d & QCOW2Image.offsetMask
                guard host != 0 else { continue }
                let drc = try refcount(Int(host >> UInt64(clusterBits)))
                if (d & QCOW2Image.copiedFlag != 0) != (drc == 1) {
                    result.errors.append("L2[\(i)][\(j)] COPIED flag wrong (refcount \(drc))")
                }
            }
        }
        return result
    }

    // MARK: Internals — addressing

    private func checkRange(_ offset: UInt64, _ length: Int) throws {
        guard length >= 0, offset <= size, UInt64(length) <= size - offset else {
            throw MacVMError("I/O beyond the end of the disk (offset \(offset), length \(length), size \(size))")
        }
    }

    private func split(_ pos: UInt64) -> (Int, Int, Int) {
        let cluster = pos >> UInt64(clusterBits)
        return (Int(cluster / UInt64(l2Entries)), Int(cluster % UInt64(l2Entries)), Int(pos & UInt64(clusterSize - 1)))
    }

    /// Host offset holding the data for (l1i, l2i), or 0 when it reads as zeros.
    private func dataCluster(_ l1i: Int, _ l2i: Int) throws -> UInt64 {
        let l2Off = l1[l1i] & QCOW2Image.offsetMask
        guard l2Off != 0 else { return 0 }
        let e = try l2Table(l2Off)[l2i]
        if e & QCOW2Image.compressedFlag != 0 { throw MacVMError("compressed qcow2 clusters are not supported") }
        if e & QCOW2Image.zeroFlag != 0 { return 0 }
        return e & QCOW2Image.offsetMask
    }

    // MARK: Internals — write path

    private func writeCluster(_ l1i: Int, _ l2i: Int, inCluster: Int, from src: UnsafeRawPointer, count: Int) throws {
        let l2Off = try writableL2(l1i)
        let entry = try l2Table(l2Off)[l2i]
        if entry & QCOW2Image.compressedFlag != 0 { throw MacVMError("compressed qcow2 clusters are not supported") }
        let host = entry & QCOW2Image.offsetMask
        let isZero = entry & QCOW2Image.zeroFlag != 0
        let full = inCluster == 0 && count == clusterSize

        if host != 0, try refcount(Int(host >> UInt64(clusterBits))) == 1 {
            // Exclusively ours: write in place.
            if isZero && !full {
                // Preallocated-zero cluster: make the rest of it zeros first.
                try QCOW2Image.pwriteAll(fd, Data(count: clusterSize), at: host)
            }
            try QCOW2Image.pwriteRaw(fd, src, count: count, at: host + UInt64(inCluster))
            if entry != host | QCOW2Image.copiedFlag {
                try setL2Entry(l2Off, l2i, host | QCOW2Image.copiedFlag)
            }
            return
        }

        // Unallocated, zero, or shared with a snapshot: copy on write.
        let newHost = try allocateCluster()
        if full {
            try QCOW2Image.pwriteRaw(fd, src, count: count, at: newHost)
        } else {
            var cluster = (host != 0 && !isZero)
                ? try QCOW2Image.preadExact(fd, count: clusterSize, at: host, allowShort: true)
                : Data(count: clusterSize)
            if cluster.count < clusterSize { cluster.append(Data(count: clusterSize - cluster.count)) }
            cluster.withUnsafeMutableBytes { raw in
                _ = memcpy(raw.baseAddress! + inCluster, src, count)
            }
            try QCOW2Image.pwriteAll(fd, cluster, at: newHost)
        }
        try setL2Entry(l2Off, l2i, newHost | QCOW2Image.copiedFlag)
        if host != 0 { try adjustRefcount(host, by: -1) }
    }

    private func deallocate(_ l1i: Int, _ l2i: Int) throws {
        let current = l1[l1i] & QCOW2Image.offsetMask
        guard current != 0 else { return }                        // already zeros
        let entry = try l2Table(current)[l2i]
        if entry == 0 { return }
        let l2Off = try writableL2(l1i)
        let host = entry & QCOW2Image.offsetMask
        try setL2Entry(l2Off, l2i, 0)
        if host != 0 && entry & QCOW2Image.compressedFlag == 0 { try adjustRefcount(host, by: -1) }
    }

    /// L2 table for l1i that this tree owns exclusively (allocating or
    /// copying it as needed).
    private func writableL2(_ l1i: Int) throws -> UInt64 {
        let e = l1[l1i]
        let off = e & QCOW2Image.offsetMask
        if off == 0 {
            let new = try allocateCluster()
            try QCOW2Image.pwriteAll(fd, Data(count: clusterSize), at: new)
            l2Cache[new] = [UInt64](repeating: 0, count: l2Entries)
            try setL1Entry(l1i, new | QCOW2Image.copiedFlag)
            return new
        }
        if try refcount(Int(off >> UInt64(clusterBits))) == 1 {
            if e & QCOW2Image.copiedFlag == 0 { try setL1Entry(l1i, off | QCOW2Image.copiedFlag) }
            return off
        }
        // Shared with a snapshot: copy the table.  Its data clusters keep the
        // same number of logical owners, so their refcounts do not change.
        let table = try l2Table(off)
        let new = try allocateCluster()
        var copy = table
        var bytes = Data(count: clusterSize)
        for i in 0..<l2Entries {
            let host = copy[i] & QCOW2Image.offsetMask
            if host != 0, copy[i] & QCOW2Image.compressedFlag == 0 {
                let rc = try refcount(Int(host >> UInt64(clusterBits)))
                copy[i] = (copy[i] & ~QCOW2Image.copiedFlag) | (rc == 1 ? QCOW2Image.copiedFlag : 0)
            }
            bytes.putBE64(copy[i], at: i * 8)
        }
        try QCOW2Image.pwriteAll(fd, bytes, at: new)
        cacheL2(new, copy)
        try setL1Entry(l1i, new | QCOW2Image.copiedFlag)
        try adjustRefcount(off, by: -1)
        return new
    }

    private func setL1Entry(_ i: Int, _ value: UInt64) throws {
        l1[i] = value
        var d = Data(count: 8)
        d.putBE64(value, at: 0)
        try QCOW2Image.pwriteAll(fd, d, at: l1Offset + UInt64(i * 8))
    }

    private func setL2Entry(_ table: UInt64, _ i: Int, _ value: UInt64) throws {
        var t = try l2Table(table)
        t[i] = value
        cacheL2(table, t)
        var d = Data(count: 8)
        d.putBE64(value, at: 0)
        try QCOW2Image.pwriteAll(fd, d, at: table + UInt64(i * 8))
    }

    private func l2Table(_ off: UInt64) throws -> [UInt64] {
        if let t = l2Cache[off] { return t }
        let d = try QCOW2Image.preadExact(fd, count: clusterSize, at: off, allowShort: true)
        var t = [UInt64](repeating: 0, count: l2Entries)
        for i in 0..<min(l2Entries, d.count / 8) { t[i] = d.be64(at: i * 8) }
        cacheL2(off, t)
        return t
    }

    private func cacheL2(_ off: UInt64, _ table: [UInt64]) {
        if l2Cache[off] == nil && l2Cache.count >= 2048 {
            // Bounded cache (2048 × 64 KiB tables = 128 MiB worst case).
            for key in l2Cache.keys.prefix(512) { l2Cache.removeValue(forKey: key) }
        }
        l2Cache[off] = table
    }

    private func readL1(at off: UInt64, count: Int) throws -> [UInt64] {
        let d = try QCOW2Image.preadExact(fd, count: count * 8, at: off)
        return (0..<count).map { d.be64(at: $0 * 8) }
    }

    /// Adds `delta` to the refcount of every L2 table and data cluster
    /// reachable from `tree`.
    private func adjustTree(_ tree: [UInt64], by delta: Int) throws {
        for e in tree {
            let l2Off = e & QCOW2Image.offsetMask
            guard l2Off != 0 else { continue }
            let table = try l2Table(l2Off)
            for d in table {
                let host = d & QCOW2Image.offsetMask
                if host != 0 && d & QCOW2Image.compressedFlag == 0 { try adjustRefcount(host, by: delta) }
            }
            try adjustRefcount(l2Off, by: delta)
            if delta < 0, try refcount(Int(l2Off >> UInt64(clusterBits))) == 0 {
                l2Cache.removeValue(forKey: l2Off)
            }
        }
    }

    /// Sets COPIED on active L1/L2 entries exactly when the cluster they
    /// point at has refcount 1.
    private func rewriteActiveFlags() throws {
        var l1Changed = false
        for i in 0..<l1.count {
            let off = l1[i] & QCOW2Image.offsetMask
            guard off != 0 else { continue }
            let rc = try refcount(Int(off >> UInt64(clusterBits)))
            let want = off | (rc == 1 ? QCOW2Image.copiedFlag : 0)
            if want != l1[i] { l1[i] = want; l1Changed = true }
            guard rc == 1 else { continue }
            var table = try l2Table(off)
            var changed = false
            for j in 0..<l2Entries {
                let host = table[j] & QCOW2Image.offsetMask
                guard host != 0, table[j] & QCOW2Image.compressedFlag == 0 else { continue }
                let drc = try refcount(Int(host >> UInt64(clusterBits)))
                let wantEntry = (table[j] & ~QCOW2Image.copiedFlag) | (drc == 1 ? QCOW2Image.copiedFlag : 0)
                if wantEntry != table[j] { table[j] = wantEntry; changed = true }
            }
            if changed {
                var bytes = Data(count: clusterSize)
                for j in 0..<l2Entries { bytes.putBE64(table[j], at: j * 8) }
                try QCOW2Image.pwriteAll(fd, bytes, at: off)
                cacheL2(off, table)
            }
        }
        // Shared L2 tables must not carry COPIED on their entries either;
        // clear any that would be stale after a snapshot.
        for i in 0..<l1.count {
            let off = l1[i] & QCOW2Image.offsetMask
            guard off != 0, try refcount(Int(off >> UInt64(clusterBits))) > 1 else { continue }
            var table = try l2Table(off)
            var changed = false
            for j in 0..<l2Entries where table[j] & QCOW2Image.copiedFlag != 0 {
                table[j] &= ~QCOW2Image.copiedFlag
                changed = true
            }
            if changed {
                var bytes = Data(count: clusterSize)
                for j in 0..<l2Entries { bytes.putBE64(table[j], at: j * 8) }
                try QCOW2Image.pwriteAll(fd, bytes, at: off)
                cacheL2(off, table)
            }
        }
        if l1Changed {
            var data = Data(count: l1.count * 8)
            for (i, e) in l1.enumerated() { data.putBE64(e, at: i * 8) }
            try QCOW2Image.pwriteAll(fd, data, at: l1Offset)
        }
    }

    private func writeSnapshotTable() throws {
        var table = Data()
        for s in snapshots {
            let id = Data(s.id.utf8)
            let name = Data(s.name.utf8)
            var e = Data(count: 40)
            e.putBE64(s.l1Offset, at: 0)
            e.putBE32(s.l1Size, at: 8)
            e.putBE16(UInt16(id.count), at: 12)
            e.putBE16(UInt16(name.count), at: 14)
            let t = s.date.timeIntervalSince1970
            e.putBE32(UInt32(t), at: 16)
            e.putBE32(UInt32((t - floor(t)) * 1e9), at: 20)
            e.putBE64(s.vmClockNs, at: 24)
            e.putBE32(UInt32(truncatingIfNeeded: min(s.vmStateSize, UInt64(UInt32.max))), at: 32)
            e.putBE32(16, at: 36)                         // extra data: state size (64-bit) + disk size
            var extra = Data(count: 16)
            extra.putBE64(s.vmStateSize, at: 0)
            extra.putBE64(s.diskSize, at: 8)
            e.append(extra)
            e.append(id)
            e.append(name)
            while e.count % 8 != 0 { e.append(0) }
            table.append(e)
        }

        let oldOffset = snapshotsOffset
        let oldClusters = snapshotTableClusters
        var newOffset: UInt64 = 0
        var newClusters = 0
        if !snapshots.isEmpty {
            newClusters = (table.count + clusterSize - 1) / clusterSize
            newOffset = try allocateRun(newClusters)
            table.append(Data(count: newClusters * clusterSize - table.count))
            try QCOW2Image.pwriteAll(fd, table, at: newOffset)
        }
        // Switch the header to the new table in one 12-byte write.
        var h = Data(count: 12)
        h.putBE32(UInt32(snapshots.count), at: 0)
        h.putBE64(newOffset, at: 4)
        try QCOW2Image.pwriteAll(fd, h, at: 60)
        snapshotsOffset = newOffset
        snapshotTableClusters = newClusters
        if oldOffset != 0 {
            for c in 0..<oldClusters { try adjustRefcount(oldOffset + UInt64(c * clusterSize), by: -1) }
        }
    }

    // MARK: Internals — refcounts and allocation

    private func refBlock(_ b: Int) throws -> [UInt16] {
        if let blk = refBlocks[b] { return blk }
        let off = refTable[b] & QCOW2Image.offsetMask
        guard off != 0 else { return [] }
        let d = try QCOW2Image.preadExact(fd, count: clusterSize, at: off, allowShort: true)
        var blk = [UInt16](repeating: 0, count: refsPerBlock)
        for i in 0..<min(refsPerBlock, d.count / 2) { blk[i] = d.be16(at: i * 2) }
        refBlocks[b] = blk
        return blk
    }

    private func refcount(_ index: Int) throws -> UInt16 {
        let b = index / refsPerBlock
        guard b < refTable.count else { return 0 }
        let blk = try refBlock(b)
        return blk.isEmpty ? 0 : blk[index % refsPerBlock]
    }

    private func setRefcount(_ index: Int, _ value: UInt16) throws {
        let b = index / refsPerBlock
        guard b < refTable.count else { throw MacVMError("qcow2 image is full (refcount table)") }
        if refTable[b] & QCOW2Image.offsetMask == 0 { try createRefBlock(b) }
        var blk = try refBlock(b)
        blk[index % refsPerBlock] = value
        refBlocks[b] = blk
        var d = Data(count: 2)
        d.putBE16(value, at: 0)
        try QCOW2Image.pwriteAll(fd, d, at: (refTable[b] & QCOW2Image.offsetMask) + UInt64((index % refsPerBlock) * 2))
        if value == 0 { freeHint = min(freeHint, index) }
    }

    /// A missing refcount block means every cluster it would cover is free,
    /// so the block can live in the first cluster of its own range.
    private func createRefBlock(_ b: Int) throws {
        let first = b * refsPerBlock
        let off = UInt64(first) << UInt64(clusterBits)
        var data = Data(count: clusterSize)
        data.putBE16(1, at: 0)
        try QCOW2Image.pwriteAll(fd, data, at: off)
        var blk = [UInt16](repeating: 0, count: refsPerBlock)
        blk[0] = 1
        refBlocks[b] = blk
        refTable[b] = off
        var e = Data(count: 8)
        e.putBE64(off, at: 0)
        try QCOW2Image.pwriteAll(fd, e, at: refTableOffset + UInt64(b * 8))
    }

    private func adjustRefcount(_ hostOffset: UInt64, by delta: Int) throws {
        let index = Int(hostOffset >> UInt64(clusterBits))
        let current = Int(try refcount(index))
        let next = current + delta
        guard next >= 0, next <= Int(UInt16.max) else {
            throw MacVMError("qcow2 refcount out of range for cluster \(index) (\(current) \(delta >= 0 ? "+" : "")\(delta))")
        }
        try setRefcount(index, UInt16(next))
    }

    private func allocateCluster() throws -> UInt64 {
        try allocateRun(1)
    }

    /// Finds `count` contiguous free clusters, marks them used, and returns
    /// the host offset of the first.
    private func allocateRun(_ count: Int) throws -> UInt64 {
        let limit = refTable.count * refsPerBlock
        var start = freeHint
        search: while start + count <= limit {
            for i in start..<(start + count) {
                let b = i / refsPerBlock
                if refTable[b] & QCOW2Image.offsetMask == 0 {
                    try createRefBlock(b)               // may occupy cluster i
                }
                if try refcount(i) != 0 {
                    start = i + 1
                    continue search
                }
            }
            for i in start..<(start + count) { try setRefcount(i, 1) }
            if count == 1 || start == freeHint { freeHint = start + count }
            return UInt64(start) << UInt64(clusterBits)
        }
        throw MacVMError("qcow2 image is full")
    }

    private func highestAllocatedIndex() -> Int {
        var highest = 0
        for b in 0..<refTable.count where refTable[b] & QCOW2Image.offsetMask != 0 {
            if let blk = try? refBlock(b), let last = blk.lastIndex(where: { $0 != 0 }) {
                highest = max(highest, b * refsPerBlock + last)
            }
        }
        return highest
    }

    // MARK: Raw file I/O

    static func pwriteAll(_ fd: Int32, _ data: Data, at offset: UInt64) throws {
        try data.withUnsafeBytes { raw in
            try pwriteRaw(fd, raw.baseAddress!, count: raw.count, at: offset)
        }
    }

    static func pwriteRaw(_ fd: Int32, _ src: UnsafeRawPointer, count: Int, at offset: UInt64) throws {
        var done = 0
        while done < count {
            let n = pwrite(fd, src + done, count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw MacVMError("qcow2 write: \(String(cString: strerror(errno)))")
            }
            done += n
        }
    }

    static func preadInto(_ fd: Int32, _ dst: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws {
        var done = 0
        while done < count {
            let n = pread(fd, dst + done, count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw MacVMError("qcow2 read: \(String(cString: strerror(errno)))")
            }
            if n == 0 {                     // past end of file: reads as zeros
                memset(dst + done, 0, count - done)
                return
            }
            done += n
        }
    }

    static func preadExact(_ fd: Int32, count: Int, at offset: UInt64, allowShort: Bool = false) throws -> Data {
        var d = Data(count: count)
        var got = 0
        try d.withUnsafeMutableBytes { raw in
            while got < count {
                let n = pread(fd, raw.baseAddress! + got, count - got, off_t(offset) + off_t(got))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MacVMError("qcow2 read: \(String(cString: strerror(errno)))")
                }
                if n == 0 { break }
                got += n
            }
        }
        if got < count {
            if !allowShort { throw MacVMError("qcow2 file truncated at offset \(offset)") }
            d.count = got
        }
        return d
    }
}

// MARK: - Big-endian helpers

extension Data {
    func be16(at i: Int) -> UInt16 {
        let s = startIndex + i
        return UInt16(self[s]) << 8 | UInt16(self[s + 1])
    }
    func be32(at i: Int) -> UInt32 {
        let s = startIndex + i
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(self[s + $1]) }
    }
    func be64(at i: Int) -> UInt64 {
        let s = startIndex + i
        return (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(self[s + $1]) }
    }
    mutating func putBE16(_ v: UInt16, at i: Int) {
        let s = startIndex + i
        self[s] = UInt8(v >> 8); self[s + 1] = UInt8(v & 0xFF)
    }
    mutating func putBE32(_ v: UInt32, at i: Int) {
        let s = startIndex + i
        for k in 0..<4 { self[s + k] = UInt8((v >> UInt32(24 - 8 * k)) & 0xFF) }
    }
    mutating func putBE64(_ v: UInt64, at i: Int) {
        let s = startIndex + i
        for k in 0..<8 { self[s + k] = UInt8((v >> UInt64(56 - 8 * k)) & 0xFF) }
    }
}
