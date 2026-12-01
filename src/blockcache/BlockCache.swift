import Darwin
import Foundation

/// A copy-on-write block cache over a read-only source: the write layer of
/// a disposable clone.
///
/// Reads come from the source until a block is written.  Written blocks
/// live in RAM (up to `ramBytes`); the least recently used ones move to a
/// spill file when RAM is full.  A spilled block that is read twice comes
/// back into RAM, and so does one that is written again, so RAM keeps the
/// most recently and frequently used blocks.  Nothing is ever written to
/// the source.
///
/// The spill file is created only when it is first needed, in
/// `spillDirectory`, and unlinked at once: only the open descriptor keeps
/// it, so it disappears when the cache closes or the process ends,
/// whatever the reason.
///
/// Thread-safe: one lock around each request.
public final class BlockCache {
    /// Reads `length` bytes at `offset` from the read-only source.
    public typealias Source = (_ buffer: UnsafeMutableRawPointer, _ offset: UInt64, _ length: Int) throws -> Void

    public struct Stats: Equatable {
        /// Written blocks held in RAM.
        public var ramBlocks = 0
        /// Written blocks held in the spill file.
        public var spillBlocks = 0
        /// Blocks discarded (they read as zeros, no storage).
        public var zeroBlocks = 0
        /// The spill file was created.
        public var spillFileCreated = false
        /// Size of the spill file (bytes, including freed slots).
        public var spillFileBytes: UInt64 = 0
        public var evictions = 0
        public var promotions = 0
    }

    public let size: UInt64
    public let blockSize: Int
    /// RAM blocks this cache may use (ramBytes / blockSize).
    public let ramCapacity: Int
    public let spillDirectory: URL

    private let source: Source
    private let lock = NSLock()

    private enum Entry {
        case ram(Int32)
        case spill(Int32, hits: UInt8)
        case zero
    }
    private var map: [UInt64: Entry] = [:]

    // RAM: one anonymous mapping of ramCapacity blocks.  Pages are only
    // backed by memory once written, so an idle share costs nothing.
    private var ram: UnsafeMutableRawPointer?
    private var ramFree: [Int32] = []
    private var ramUsed = 0                 // slots ever handed out (free list holds the rest)
    // LRU list over RAM slots: head = most recently used.
    private var prev: [Int32]
    private var next: [Int32]
    private var slotBlock: [UInt64]
    private var head: Int32 = -1
    private var tail: Int32 = -1

    // Spill file.
    private var spillFD: Int32 = -1
    private var spillFree: [Int32] = []
    private var spillUsed = 0
    private var stats = Stats()
    private var closed = false
    private let scratch: UnsafeMutableRawPointer
    private let zeros: UnsafeMutableRawPointer

    /// - Parameters:
    ///   - size: the disk's size in bytes.
    ///   - blockSize: cache granularity (a power of two, at least 512).
    ///   - ramBytes: RAM this cache may hold (rounded down to whole blocks; 0: spill only).
    ///   - spillDirectory: where the spill file is created (when needed).
    ///   - source: reads from the read-only source.
    public init(size: UInt64, blockSize: Int = 64 << 10, ramBytes: Int, spillDirectory: URL, source: @escaping Source) throws {
        guard blockSize >= 512, blockSize & (blockSize - 1) == 0 else {
            throw BlockCacheError("block size must be a power of two ≥ 512")
        }
        self.size = size
        self.blockSize = blockSize
        self.ramCapacity = max(0, ramBytes / blockSize)
        self.spillDirectory = spillDirectory
        self.source = source
        prev = [Int32](repeating: -1, count: ramCapacity)
        next = [Int32](repeating: -1, count: ramCapacity)
        slotBlock = [UInt64](repeating: 0, count: ramCapacity)
        scratch = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 4096)
        zeros = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 16)
        memset(zeros, 0, blockSize)
        if ramCapacity > 0 {
            let p = mmap(nil, ramCapacity * blockSize, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
            guard let p, p != MAP_FAILED else {
                scratch.deallocate()
                zeros.deallocate()
                throw BlockCacheError("cannot map \(ramCapacity * blockSize) bytes of cache memory")
            }
            ram = p
        }
    }

    deinit {
        close()
        scratch.deallocate()
        zeros.deallocate()
    }

    /// Frees the RAM and closes (and so deletes) the spill file.  Further
    /// requests fail.  Idempotent.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if let ram { munmap(ram, ramCapacity * blockSize) }
        ram = nil
        if spillFD >= 0 { Darwin.close(spillFD) }
        spillFD = -1
        map = [:]
    }

    public var statistics: Stats {
        lock.lock(); defer { lock.unlock() }
        return stats
    }

    // MARK: Requests

    public func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, length)
        let bs = UInt64(blockSize)
        var done = 0
        // A run of blocks nobody wrote is read from the source in one call.
        var runStart = -1
        func flushRun(_ end: Int) throws {
            guard runStart >= 0 else { return }
            try source(buffer + runStart, offset + UInt64(runStart), end - runStart)
            runStart = -1
        }
        while done < length {
            let pos = offset + UInt64(done)
            let block = pos / bs
            let inBlock = Int(pos % bs)
            let n = min(length - done, blockSize - inBlock)
            guard let entry = map[block] else {
                if runStart < 0 { runStart = done }
                done += n
                continue
            }
            try flushRun(done)
            let dst = buffer + done
            switch entry {
            case .ram(let slot):
                memcpy(dst, ramSlot(slot) + inBlock, n)
                touch(slot)
            case .spill(let slot, let hits):
                // Read twice: bring it back into RAM (if that fails, e.g.
                // the eviction it needs cannot be written, read it in place).
                if hits >= 1 && ramCapacity > 0, let r = try? promote(block, from: slot) {
                    memcpy(dst, ramSlot(r) + inBlock, n)
                } else {
                    try preadAll(spillFD, dst, n, spillOffset(slot) + UInt64(inBlock))
                    map[block] = .spill(slot, hits: hits &+ 1)
                }
            case .zero:
                memset(dst, 0, n)
            }
            done += n
        }
        try flushRun(length)
    }

    public func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, length)
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let n = min(length - done, blockSize - Int(pos % UInt64(blockSize)))
            try writeBlock(pos / UInt64(blockSize), inBlock: Int(pos % UInt64(blockSize)), from: buffer + done, count: n)
            done += n
        }
    }

    /// Whole blocks in the range are dropped and read back as zeros.
    /// Partial blocks at the edges are zero-filled when `zeroPartial`
    /// (write-zeroes) and left alone otherwise (trim is advisory).
    public func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, Int(clamping: length))
        let bs = UInt64(blockSize)
        var pos = offset
        let end = offset + length
        while pos < end {
            let block = pos / bs
            let inBlock = Int(pos % bs)
            let n = Int(min(end - pos, bs - UInt64(inBlock)))
            if n == blockSize {
                drop(block)
                map[block] = .zero
                stats.zeroBlocks += 1
            } else if zeroPartial {
                try writeBlock(block, inBlock: inBlock, from: zeros, count: n)
            }
            pos += UInt64(n)
        }
    }

    /// Nothing to make durable: the cache is thrown away by design.
    public func flush() throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw BlockCacheError("cache is closed") }
    }

    // MARK: Internals (lock held)

    private func check(_ offset: UInt64, _ length: Int) throws {
        guard !closed else { throw BlockCacheError("cache is closed") }
        guard length >= 0, offset <= size, UInt64(length) <= size - offset else {
            throw BlockCacheError("request \(offset)+\(length) is beyond the end of the disk (\(size))")
        }
    }

    private func ramSlot(_ slot: Int32) -> UnsafeMutableRawPointer { ram! + Int(slot) * blockSize }
    private func spillOffset(_ slot: Int32) -> UInt64 { UInt64(slot) * UInt64(blockSize) }

    private func writeBlock(_ block: UInt64, inBlock: Int, from src: UnsafeRawPointer, count: Int) throws {
        let full = inBlock == 0 && count == blockSize
        switch map[block] {
        case .ram(let slot):
            memcpy(ramSlot(slot) + inBlock, src, count)
            touch(slot)
            return
        case .spill(let slot, _):
            if ramCapacity == 0 {
                try pwriteAll(spillFD, src, count, spillOffset(slot) + UInt64(inBlock))
                return
            }
            // Written again: it is hot, bring it back into RAM.  If that
            // fails (no room to evict to), update it in place: its slot is
            // already allocated.
            if let r = try? (full ? takeRAMSlot(for: block, freeingSpill: slot) : promote(block, from: slot)) {
                memcpy(ramSlot(r) + inBlock, src, count)
            } else {
                try pwriteAll(spillFD, src, count, spillOffset(slot) + UInt64(inBlock))
            }
            return
        case .zero:
            if full { break }
            try store(block) { memset($0, 0, self.blockSize) }
            try writeBlock(block, inBlock: inBlock, from: src, count: count)
            return
        case nil:
            if full { break }
            let base = min(UInt64(blockSize), size - block * UInt64(blockSize))
            try store(block) { dst in
                memset(dst, 0, self.blockSize)
                try self.source(dst, block * UInt64(self.blockSize), Int(base))
            }
            try writeBlock(block, inBlock: inBlock, from: src, count: count)
            return
        }
        try store(block) { memcpy($0, src, count) }
    }

    /// Gives `block` storage (RAM if any, else the spill file) filled by `fill`.
    private func store(_ block: UInt64, fill: (UnsafeMutableRawPointer) throws -> Void) throws {
        var wasZero = false
        if case .zero = map[block] { wasZero = true }
        // Counted down only once the block really has storage.
        defer { if wasZero, !isZero(block) { stats.zeroBlocks -= 1 } }
        if ramCapacity > 0 {
            let slot = try allocateRAM()
            do { try fill(ramSlot(slot)) } catch {
                ramFree.append(slot)
                throw error
            }
            link(slot, block)
            map[block] = .ram(slot)
            stats.ramBlocks += 1
        } else {
            try fill(scratch)
            let slot = try allocateSpill()
            do { try pwriteAll(spillFD, scratch, blockSize, spillOffset(slot)) } catch {
                spillFree.append(slot)
                throw error
            }
            map[block] = .spill(slot, hits: 0)
            stats.spillBlocks += 1
        }
    }

    private func isZero(_ block: UInt64) -> Bool {
        if case .zero = map[block] { return true }
        return false
    }

    /// Moves a spilled block into RAM (its spill slot is freed).
    private func promote(_ block: UInt64, from spill: Int32) throws -> Int32 {
        try preadAll(spillFD, scratch, blockSize, spillOffset(spill))
        let r = try takeRAMSlot(for: block, freeingSpill: spill)
        memcpy(ramSlot(r), scratch, blockSize)
        stats.promotions += 1
        return r
    }

    /// A RAM slot for a block currently in spill slot `spill` (freed here).
    /// Nothing changes if it fails.
    private func takeRAMSlot(for block: UInt64, freeingSpill spill: Int32) throws -> Int32 {
        // First the RAM slot (the block is not in the LRU list, so the
        // eviction this may need cannot pick it), then free its spill slot.
        let r = try allocateRAM()
        freeSpill(spill)
        stats.spillBlocks -= 1
        link(r, block)
        map[block] = .ram(r)
        stats.ramBlocks += 1
        return r
    }

    private func allocateRAM() throws -> Int32 {
        if let s = ramFree.popLast() { return s }
        if ramUsed < ramCapacity {
            ramUsed += 1
            return Int32(ramUsed - 1)
        }
        // Full: the least recently used block goes to the spill file.
        let victim = tail
        precondition(victim >= 0, "RAM cache full with an empty LRU list")
        let block = slotBlock[Int(victim)]
        let spill = try allocateSpill()
        do { try pwriteAll(spillFD, ramSlot(victim), blockSize, spillOffset(spill)) } catch {
            spillFree.append(spill)              // the victim stays in RAM
            throw error
        }
        unlink(victim)
        map[block] = .spill(spill, hits: 0)
        stats.ramBlocks -= 1
        stats.spillBlocks += 1
        stats.evictions += 1
        return victim
    }

    private func allocateSpill() throws -> Int32 {
        if spillFD < 0 { try openSpillFile() }
        if let s = spillFree.popLast() { return s }
        spillUsed += 1
        stats.spillFileBytes = UInt64(spillUsed) * UInt64(blockSize)
        return Int32(spillUsed - 1)
    }

    private func freeSpill(_ slot: Int32) {
        spillFree.append(slot)
        // Give the space back to the host (needs filesystem-block alignment).
        if blockSize % 4096 == 0 {
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(spillOffset(slot)), fp_length: off_t(blockSize))
            _ = fcntl(spillFD, F_PUNCHHOLE, &hole)
        }
    }

    /// Drops whatever storage `block` has.
    private func drop(_ block: UInt64) {
        switch map[block] {
        case .ram(let slot):
            unlink(slot)
            ramFree.append(slot)
            stats.ramBlocks -= 1
        case .spill(let slot, _):
            freeSpill(slot)
            stats.spillBlocks -= 1
        case .zero:
            stats.zeroBlocks -= 1
        case nil:
            break
        }
        map[block] = nil
    }

    private func openSpillFile() throws {
        try FileManager.default.createDirectory(at: spillDirectory, withIntermediateDirectories: true)
        var template = Array(spillDirectory.appendingPathComponent(BlockCache.spillPrefix + "\(getpid())-XXXXXX").path.utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else {
            throw BlockCacheError("cannot create a cache file in \(spillDirectory.path): \(String(cString: strerror(errno)))")
        }
        // Unlinked at once: the descriptor is all that keeps it.
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        Darwin.unlink(path)
        spillFD = fd
        stats.spillFileCreated = true
    }

    // LRU list

    private func link(_ slot: Int32, _ block: UInt64) {
        slotBlock[Int(slot)] = block
        prev[Int(slot)] = -1
        next[Int(slot)] = head
        if head >= 0 { prev[Int(head)] = slot }
        head = slot
        if tail < 0 { tail = slot }
    }

    private func unlink(_ slot: Int32) {
        let p = prev[Int(slot)], n = next[Int(slot)]
        if p >= 0 { next[Int(p)] = n } else { head = n }
        if n >= 0 { prev[Int(n)] = p } else { tail = p }
        prev[Int(slot)] = -1
        next[Int(slot)] = -1
    }

    private func touch(_ slot: Int32) {
        guard head != slot else { return }
        let block = slotBlock[Int(slot)]
        unlink(slot)
        link(slot, block)
    }

    // MARK: Spill files

    /// Spill files are named "<prefix><pid>-XXXXXX".
    public static let spillPrefix = "cache-"

    /// Removes spill files left in `directory` by processes that no longer
    /// run (or by this one, when `includingOwn`).  Normally there are
    /// none: files are unlinked right after they are created.  Returns
    /// the number removed.
    @discardableResult
    public static func removeStaleFiles(in directory: URL, includingOwn: Bool = false) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        for name in names where name.hasPrefix(spillPrefix) {
            let rest = name.dropFirst(spillPrefix.count)
            guard let pidText = rest.split(separator: "-").first, let pid = pid_t(pidText) else { continue }
            if pid == getpid() ? includingOwn : !processIsAlive(pid) {
                if Darwin.unlink(directory.appendingPathComponent(name).path) == 0 { removed += 1 }
            }
        }
        return removed
    }

    static func processIsAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

public struct BlockCacheError: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String) { description = message }
}

private func preadAll(_ fd: Int32, _ dst: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
    var done = 0
    while done < count {
        let n = pread(fd, dst + done, count - done, off_t(offset) + off_t(done))
        if n < 0 {
            if errno == EINTR { continue }
            throw BlockCacheError("cache file read: \(String(cString: strerror(errno)))")
        }
        if n == 0 { memset(dst + done, 0, count - done); return }
        done += n
    }
}

private func pwriteAll(_ fd: Int32, _ src: UnsafeRawPointer, _ count: Int, _ offset: UInt64) throws {
    var done = 0
    while done < count {
        let n = pwrite(fd, src + done, count - done, off_t(offset) + off_t(done))
        if n < 0 {
            if errno == EINTR { continue }
            throw BlockCacheError(errno == ENOSPC ? "cache file: the disk is full"
                                  : "cache file write: \(String(cString: strerror(errno)))")
        }
        done += n
    }
}
