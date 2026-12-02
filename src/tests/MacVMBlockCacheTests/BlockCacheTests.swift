import Darwin
import Foundation
import XCTest
@testable import MacVMBlockCache

/// Random I/O against a reference image held in memory: every read from the
/// cache must equal the reference, and the source must never change.
final class BlockCacheTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("blockcache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// The read-only source and the expected disk contents.
    private final class Fixture {
        let base: UnsafeMutableRawBufferPointer
        var reference: [UInt8]
        let baseDigest: Int
        var sourceReads = 0

        init(size: Int, seed: UInt64) {
            var rng = SplitMix(seed)
            base = .allocate(byteCount: size, alignment: 16)
            for i in 0..<size { base[i] = UInt8(truncatingIfNeeded: rng.next()) }
            reference = Array(base)
            baseDigest = Fixture.digest(base)
        }

        deinit { base.deallocate() }

        static func digest(_ b: UnsafeMutableRawBufferPointer) -> Int {
            var h = Hasher()
            h.combine(bytes: UnsafeRawBufferPointer(b))
            return h.finalize()
        }

        func makeCache(blockSize: Int, ramBytes: Int, dir: URL) throws -> BlockCache {
            let base = self.base
            return try BlockCache(size: UInt64(base.count), blockSize: blockSize, ramBytes: ramBytes,
                                  spillDirectory: dir) { [weak self] dst, off, len in
                precondition(Int(off) + len <= base.count, "source read beyond the end")
                memcpy(dst, base.baseAddress! + Int(off), len)
                self?.sourceReads += 1
            }
        }
    }

    /// `rounds` random reads, writes, discards and flushes; checks every read.
    private func exercise(_ cache: BlockCache, _ fx: Fixture, rounds: Int, seed: UInt64,
                          maxLength: Int, aligned: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        var rng = SplitMix(seed)
        let size = fx.reference.count
        let bs = cache.blockSize
        var buf = [UInt8](repeating: 0, count: maxLength)
        for round in 0..<rounds {
            var off: Int, len: Int
            if aligned {
                let blocks = size / bs
                let b = Int(rng.next() % UInt64(blocks))
                off = b * bs
                len = min(size - off, (1 + Int(rng.next() % UInt64(max(1, maxLength / bs)))) * bs)
            } else {
                off = Int(rng.next() % UInt64(size))
                len = 1 + Int(rng.next() % UInt64(maxLength))
                len = min(len, size - off)
            }
            switch rng.next() % 20 {
            case 0..<8:                                      // read
                try buf.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: UInt64(off), length: len) }
                if buf[0..<len] != fx.reference[off..<(off + len)] {
                    let first = (0..<len).first { buf[$0] != fx.reference[off + $0] }!
                    XCTFail("round \(round): read \(off)+\(len) differs at byte \(off + first)", file: file, line: line)
                    return
                }
            case 8..<17:                                     // write
                for i in 0..<len { buf[i] = UInt8(truncatingIfNeeded: rng.next()) }
                try buf.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: UInt64(off), length: len) }
                fx.reference.replaceSubrange(off..<(off + len), with: buf[0..<len])
            case 17, 18:                                     // trim / write-zeroes
                let zero = rng.next() % 2 == 0
                try cache.discard(offset: UInt64(off), length: UInt64(len), zeroPartial: zero)
                // Whole blocks inside the range become zeros; edges only for write-zeroes.
                let firstWhole = (off + bs - 1) / bs * bs
                let endWhole = (off + len) / bs * bs
                if firstWhole < endWhole {
                    for i in firstWhole..<endWhole { fx.reference[i] = 0 }
                }
                if zero {
                    for i in off..<min(off + len, max(off, firstWhole)) { fx.reference[i] = 0 }
                    for i in min(off + len, max(off, endWhole, firstWhole))..<(off + len) { fx.reference[i] = 0 }
                }
            default:
                try cache.flush()
            }
        }
        try verifyAll(cache, fx, file: file, line: line)
        XCTAssertEqual(Fixture.digest(fx.base), fx.baseDigest, "the source was modified", file: file, line: line)
    }

    private func verifyAll(_ cache: BlockCache, _ fx: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        var out = [UInt8](repeating: 0, count: fx.reference.count)
        let n = out.count
        try out.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 0, length: n) }
        XCTAssertTrue(out == fx.reference, "full read differs from the reference", file: file, line: line)
    }

    private func dirEntries() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    // MARK: Modes

    func testRAMOnly() throws {
        let fx = Fixture(size: 4 << 20, seed: 1)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 8 << 20, dir: dir)
        try exercise(cache, fx, rounds: 4000, seed: 11, maxLength: 64 << 10, aligned: true)
        try exercise(cache, fx, rounds: 4000, seed: 12, maxLength: 20_000, aligned: false)
        let s = cache.statistics
        XCTAssertFalse(s.spillFileCreated, "RAM was large enough: no spill file")
        XCTAssertEqual(s.spillBlocks, 0)
        XCTAssertEqual(s.evictions, 0)
        XCTAssertGreaterThan(s.ramBlocks, 0)
        XCTAssertTrue(dirEntries().isEmpty)
    }

    func testRAMAndSpill() throws {
        let fx = Fixture(size: 6 << 20 + 777, seed: 2)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 256 << 10, dir: dir)  // 64 blocks
        try exercise(cache, fx, rounds: 6000, seed: 21, maxLength: 48 << 10, aligned: true)
        try exercise(cache, fx, rounds: 6000, seed: 22, maxLength: 30_000, aligned: false)
        let s = cache.statistics
        XCTAssertTrue(s.spillFileCreated)
        XCTAssertGreaterThan(s.evictions, 0)
        XCTAssertGreaterThan(s.promotions, 0)
        XCTAssertGreaterThan(s.spillBlocks, 0)
        XCTAssertLessThanOrEqual(s.ramBlocks, cache.ramCapacity)
        XCTAssertTrue(dirEntries().isEmpty, "the spill file is unlinked right after it is created")
    }

    func testSpillOnly() throws {
        let fx = Fixture(size: 3 << 20 + 5, seed: 3)
        let cache = try fx.makeCache(blockSize: 65536, ramBytes: 0, dir: dir)
        XCTAssertEqual(cache.ramCapacity, 0)
        XCTAssertFalse(cache.statistics.spillFileCreated, "created lazily")
        try exercise(cache, fx, rounds: 3000, seed: 31, maxLength: 200_000, aligned: false)
        let s = cache.statistics
        XCTAssertTrue(s.spillFileCreated)
        XCTAssertEqual(s.ramBlocks, 0)
        XCTAssertEqual(s.promotions, 0)
        XCTAssertTrue(dirEntries().isEmpty)
    }

    func testRAMSmallerThanOneBlockIsSpillOnly() throws {
        let fx = Fixture(size: 1 << 20, seed: 4)
        let cache = try fx.makeCache(blockSize: 65536, ramBytes: 65535, dir: dir)
        XCTAssertEqual(cache.ramCapacity, 0)
        try exercise(cache, fx, rounds: 800, seed: 41, maxLength: 100_000, aligned: false)
    }

    func testUnalignedTinyBlocks() throws {
        let fx = Fixture(size: 300_001, seed: 5)
        let cache = try fx.makeCache(blockSize: 512, ramBytes: 16 << 10, dir: dir)
        try exercise(cache, fx, rounds: 8000, seed: 51, maxLength: 3000, aligned: false)
        XCTAssertTrue(cache.statistics.spillFileCreated)
    }

    func testLastPartialBlock() throws {
        let fx = Fixture(size: 65536 * 3 + 100, seed: 6)
        let cache = try fx.makeCache(blockSize: 65536, ramBytes: 65536, dir: dir)
        let tail: [UInt8] = Array(repeating: 0xAB, count: 50)
        try tail.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: UInt64(65536 * 3 + 50), length: 50) }
        fx.reference.replaceSubrange((65536 * 3 + 50)..<(65536 * 3 + 100), with: tail)
        try verifyAll(cache, fx)
        var one = [UInt8](repeating: 0, count: 2)
        XCTAssertThrowsError(try one.withUnsafeMutableBytes {
            try cache.read(into: $0.baseAddress!, offset: UInt64(65536 * 3 + 99), length: 2)
        })
        XCTAssertThrowsError(try one.withUnsafeBytes {
            try cache.write(from: $0.baseAddress!, offset: UInt64(65536 * 3 + 100), length: 1)
        })
    }

    // MARK: Behaviour

    func testUnwrittenReadsComeFromSourceCoalesced() throws {
        let fx = Fixture(size: 1 << 20, seed: 7)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 1 << 20, dir: dir)
        try verifyAll(cache, fx)
        XCTAssertEqual(fx.sourceReads, 1, "one source read for a run of unwritten blocks")
        XCTAssertEqual(cache.statistics.ramBlocks, 0, "reads do not fill the cache")
    }

    func testFullBlockWriteSkipsSource() throws {
        let fx = Fixture(size: 1 << 20, seed: 8)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 1 << 20, dir: dir)
        let data = [UInt8](repeating: 7, count: 8192)
        try data.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: 8192, length: 8192) }
        XCTAssertEqual(fx.sourceReads, 0)
        try data.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: 100, length: 10) }
        XCTAssertEqual(fx.sourceReads, 1, "a partial write reads its block once")
    }

    func testDiscardFreesStorage() throws {
        let fx = Fixture(size: 1 << 20, seed: 9)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 64 << 10, dir: dir)
        let data = [UInt8](repeating: 1, count: 1 << 20)
        try data.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: 0, length: data.count) }
        XCTAssertEqual(cache.statistics.ramBlocks, 16)
        XCTAssertEqual(cache.statistics.spillBlocks, 256 - 16)
        try cache.discard(offset: 0, length: 1 << 20, zeroPartial: false)
        let s = cache.statistics
        XCTAssertEqual(s.ramBlocks, 0)
        XCTAssertEqual(s.spillBlocks, 0)
        XCTAssertEqual(s.zeroBlocks, 256)
        fx.reference = [UInt8](repeating: 0, count: 1 << 20)
        try verifyAll(cache, fx)
    }

    func testHotBlocksStayInRAM() throws {
        let fx = Fixture(size: 4 << 20, seed: 10)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 40960, dir: dir)  // 10 blocks
        let page = [UInt8](repeating: 3, count: 4096)
        // Block 0 is written first, then touched between every other write.
        for b in 0..<200 {
            try page.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: UInt64(b * 4096), length: 4096) }
            var one = [UInt8](repeating: 0, count: 1)
            try one.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 0, length: 1) }
        }
        let before = cache.statistics
        var one = [UInt8](repeating: 0, count: 1)
        try one.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 0, length: 1) }
        XCTAssertEqual(cache.statistics.promotions, before.promotions, "block 0 never left RAM")
        // A cold block read twice comes back into RAM.
        try one.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 4096 * 5, length: 1) }
        try one.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 4096 * 5, length: 1) }
        XCTAssertEqual(cache.statistics.promotions, before.promotions + 1)
    }

    func testConcurrentDisjointRegions() throws {
        let fx = Fixture(size: 8 << 20, seed: 12)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 512 << 10, dir: dir)
        let threads = 8, region = (8 << 20) / threads
        let refs = UnsafeMutablePointer<[UInt8]>.allocate(capacity: threads)
        for t in 0..<threads { (refs + t).initialize(to: Array(fx.reference[(t * region)..<((t + 1) * region)])) }
        defer { refs.deinitialize(count: threads); refs.deallocate() }
        let failures = UnsafeMutablePointer<Int>.allocate(capacity: threads)
        failures.initialize(repeating: 0, count: threads)
        defer { failures.deallocate() }
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            var rng = SplitMix(UInt64(100 + t))
            var buf = [UInt8](repeating: 0, count: 20_000)
            for _ in 0..<1500 {
                let off = Int(rng.next() % UInt64(region - 20_000)), len = 1 + Int(rng.next() % 20_000)
                let abs = UInt64(t * region + off)
                if rng.next() % 2 == 0 {
                    for i in 0..<len { buf[i] = UInt8(truncatingIfNeeded: rng.next()) }
                    try! buf.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: abs, length: len) }
                    refs[t].replaceSubrange(off..<(off + len), with: buf[0..<len])
                } else {
                    try! buf.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: abs, length: len) }
                    if buf[0..<len] != refs[t][off..<(off + len)] { failures[t] += 1 }
                }
            }
        }
        XCTAssertEqual((0..<threads).map { failures[$0] }.reduce(0, +), 0)
        for t in 0..<threads { fx.reference.replaceSubrange((t * region)..<((t + 1) * region), with: refs[t]) }
        try verifyAll(cache, fx)
    }

    // MARK: Spill file full

    /// The spill file cannot grow (as on a full disk): writes that need
    /// space fail, nothing written before is lost, reads never fail, and
    /// everything works again once there is room.
    func testSpillFileFullLosesNothing() throws {
        let fx = Fixture(size: 4 << 20, seed: 14)
        let cache = try fx.makeCache(blockSize: 4096, ramBytes: 64 << 10, dir: dir)   // 16 blocks
        var known = [Bool](repeating: true, count: fx.reference.count)
        let oldHandler = signal(SIGXFSZ, SIG_IGN)
        var saved = rlimit()
        getrlimit(RLIMIT_FSIZE, &saved)
        var small = saved
        small.rlim_cur = 512 << 10                         // the spill file stops at 128 blocks
        setrlimit(RLIMIT_FSIZE, &small)
        var rng = SplitMix(1414)
        var failures = 0, readErrors = 0
        var buf = [UInt8](repeating: 0, count: 40_000)
        for _ in 0..<6000 {
            let off = Int(rng.next() % UInt64(fx.reference.count - 40_000))
            let len = 1 + Int(rng.next() % 40_000)
            if rng.next() % 3 == 0 {
                do {
                    try buf.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: UInt64(off), length: len) }
                } catch { readErrors += 1; continue }
                for i in 0..<len where known[off + i] && buf[i] != fx.reference[off + i] {
                    XCTFail("byte \(off + i) lost after a failed write elsewhere")
                    break
                }
            } else {
                for i in 0..<len { buf[i] = UInt8(truncatingIfNeeded: rng.next()) }
                do {
                    try buf.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: UInt64(off), length: len) }
                    fx.reference.replaceSubrange(off..<(off + len), with: buf[0..<len])
                    for i in off..<(off + len) { known[i] = true }
                } catch {
                    failures += 1                           // the failed range is undefined now
                    for i in off..<(off + len) { known[i] = false }
                }
            }
        }
        setrlimit(RLIMIT_FSIZE, &saved)
        signal(SIGXFSZ, oldHandler)
        XCTAssertGreaterThan(failures, 0, "the spill file filled up")
        XCTAssertEqual(readErrors, 0, "reads never fail")
        // Room again: rewrite the undefined ranges, then everything must match.
        var i = 0
        while i < known.count {
            guard !known[i] else { i += 1; continue }
            var j = i
            while j < known.count && !known[j] { j += 1 }
            let run = Array(fx.reference[i..<j])
            try run.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: UInt64(i), length: run.count) }
            i = j
        }
        try exercise(cache, fx, rounds: 1500, seed: 1415, maxLength: 30_000, aligned: false)
    }

    // MARK: Spill file lifetime

    func testSpillFileIsUnlinkedAndGoneAfterClose() throws {
        let fx = Fixture(size: 2 << 20, seed: 13)
        let cache = try fx.makeCache(blockSize: 65536, ramBytes: 0, dir: dir)
        let fdsBefore = openDescriptors()
        let data = [UInt8](repeating: 9, count: 1 << 20)
        try data.withUnsafeBytes { try cache.write(from: $0.baseAddress!, offset: 0, length: data.count) }
        XCTAssertTrue(cache.statistics.spillFileCreated)
        XCTAssertEqual(cache.statistics.spillFileBytes, 1 << 20)
        XCTAssertTrue(dirEntries().isEmpty, "no name in the directory while in use")
        let spillFDs = openDescriptors().subtracting(fdsBefore)
        XCTAssertEqual(spillFDs.count, 1, "one open (unlinked) spill file")
        if let fd = spillFDs.first {
            var st = stat()
            XCTAssertEqual(fstat(fd, &st), 0)
            XCTAssertEqual(st.st_nlink, 0, "the spill file has no links")
        }
        cache.close()
        XCTAssertTrue(openDescriptors().subtracting(fdsBefore).isEmpty, "closing the cache closes the spill file")
        var b = [UInt8](repeating: 0, count: 1)
        XCTAssertThrowsError(try b.withUnsafeMutableBytes { try cache.read(into: $0.baseAddress!, offset: 0, length: 1) })
        cache.close()                                        // idempotent
    }

    func testRemoveStaleFiles() throws {
        // A dead process's leftover, a live one's, our own, and something else.
        var dead: pid_t = 99_999
        while BlockCache.processIsAlive(dead) { dead += 1 }
        let names = ["cache-\(dead)-abc123", "cache-1-xyz", "cache-\(getpid())-own", "notes.txt"]
        for n in names { FileManager.default.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data()) }
        XCTAssertEqual(BlockCache.removeStaleFiles(in: dir), 1)
        XCTAssertEqual(Set(dirEntries()), ["cache-1-xyz", "cache-\(getpid())-own", "notes.txt"])
        XCTAssertEqual(BlockCache.removeStaleFiles(in: dir, includingOwn: true), 1)
        XCTAssertEqual(Set(dirEntries()), ["cache-1-xyz", "notes.txt"])
    }

    private func openDescriptors() -> Set<Int32> {
        Set((0..<Int32(4096)).filter { fcntl($0, F_GETFD) != -1 })
    }

    // MARK: RAM pool

    func testRAMPoolQuota() throws {
        let pool = RAMPool(ledger: dir.appendingPathComponent(".ram-shares"))
        let gib = 1 << 30
        let a = try pool.reserve(owner: "a", want: gib, total: 4 * gib / 2, granule: 65536)
        let b = try pool.reserve(owner: "b", want: gib, total: 4 * gib / 2, granule: 65536)
        XCTAssertEqual(a.bytes, gib)
        XCTAssertEqual(b.bytes, gib)
        let c = try pool.reserve(owner: "c", want: gib, total: 2 * gib, granule: 65536)
        XCTAssertEqual(c.bytes, 0, "pool exhausted: no RAM share")
        XCTAssertEqual(pool.used(), 2 * gib)
        a.release()
        a.release()                                          // idempotent
        XCTAssertEqual(pool.used(), gib)
        let d = try pool.reserve(owner: "d", want: gib, total: gib + 100_000, granule: 65536)
        XCTAssertEqual(d.bytes, 65536, "partial grant, whole granules")
        XCTAssertEqual(pool.shares().map(\.owner).sorted(), ["b", "c", "d"])
        b.release(); c.release(); d.release()
        XCTAssertEqual(pool.used(), 0)
        XCTAssertTrue(pool.shares().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pool.ledger.path), "an empty pool leaves no file")
    }

    func testRAMPoolReleasesOnDeinitAndIgnoresDeadProcesses() throws {
        let ledger = dir.appendingPathComponent(".ram-shares")
        let pool = RAMPool(ledger: ledger)
        do {
            let s = try pool.reserve(owner: "temp", want: 1000, total: 5000)
            XCTAssertEqual(s.bytes, 1000)
            XCTAssertEqual(pool.used(), 1000)
        }
        XCTAssertEqual(pool.used(), 0, "released when the share goes away")
        var dead: pid_t = 99_999
        while BlockCache.processIsAlive(dead) { dead += 1 }
        try "\(dead) tok 4000 crashed vm\n".write(to: ledger, atomically: false, encoding: .utf8)
        let s = try pool.reserve(owner: "new", want: 5000, total: 5000)
        XCTAssertEqual(s.bytes, 5000, "a dead process's share does not count")
        XCTAssertEqual(pool.shares().count, 1)
    }
}

/// Small deterministic generator for reproducible tests.
struct SplitMix {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
