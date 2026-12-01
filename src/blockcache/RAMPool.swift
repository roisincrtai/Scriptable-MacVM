import Darwin
import Foundation

/// The RAM quota shared by every block cache on this Mac, across processes
/// (the app and `macvm run` each run VMs).  Shares are recorded in a small
/// ledger file under an exclusive lock; a share whose process has ended is
/// ignored, so a crash never leaks quota.
///
/// Ledger lines: "<pid> <token> <bytes> <owner>".  The file is removed when
/// no share is left, so an idle pool leaves nothing on disk.
public struct RAMPool {
    public struct Share: Equatable {
        public let pid: pid_t
        public let token: String
        public let bytes: Int
        public let owner: String
    }

    public let ledger: URL

    public init(ledger: URL) { self.ledger = ledger }

    /// Reserves up to `want` bytes (in whole `granule`s) without exceeding
    /// `total` across all live shares.  The grant may be smaller, or 0
    /// when the pool is used up.
    public func reserve(owner: String, want: Int, total: Int, granule: Int = 1) throws -> RAMShare {
        try locked { shares in
            let used = shares.reduce(0) { $0 + $1.bytes }
            var grant = max(0, min(want, total - used))
            if granule > 1 { grant -= grant % granule }
            let share = Share(pid: getpid(), token: UUID().uuidString, bytes: grant,
                              owner: owner.replacingOccurrences(of: "\n", with: " "))
            shares.append(share)
            return RAMShare(pool: self, share: share)
        }
    }

    /// Live shares.
    public func shares() -> [Share] {
        guard FileManager.default.fileExists(atPath: ledger.path) else { return [] }
        return (try? locked { $0 }) ?? []
    }

    /// Bytes held by live shares.
    public func used() -> Int { shares().reduce(0) { $0 + $1.bytes } }

    func release(_ share: Share) {
        guard FileManager.default.fileExists(atPath: ledger.path) else { return }
        _ = try? locked { shares in shares.removeAll { $0.token == share.token } }
    }

    /// Runs `body` on the live shares under the ledger lock and writes back
    /// what it leaves.
    private func locked<T>(_ body: (inout [Share]) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        var fd: Int32 = -1
        // The holder of the lock may remove the file (pool empty): if the
        // file we locked is no longer the one at the path, start over.
        while true {
            fd = open(ledger.path, O_RDWR | O_CREAT, 0o644)
            guard fd >= 0 else { throw BlockCacheError("cannot open \(ledger.path): \(String(cString: strerror(errno)))") }
            while flock(fd, LOCK_EX) != 0 {
                guard errno == EINTR else {
                    close(fd)
                    throw BlockCacheError("cannot lock \(ledger.path): \(String(cString: strerror(errno)))")
                }
            }
            var a = stat(), b = stat()
            if fstat(fd, &a) == 0, stat(ledger.path, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev { break }
            close(fd)
        }
        defer { close(fd) }                          // also drops the lock
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var off: off_t = 0
        while true {
            let n = pread(fd, &buf, buf.count, off)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            off += off_t(n)
        }
        var shares: [Share] = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count >= 3, let pid = pid_t(f[0]), let bytes = Int(f[2]) else { return nil }
            return Share(pid: pid, token: String(f[1]), bytes: bytes, owner: f.count > 3 ? String(f[3]) : "")
        }.filter { BlockCache.processIsAlive($0.pid) }
        let result = try body(&shares)
        if shares.isEmpty {
            unlink(ledger.path)                      // still locked: nobody reads it half-gone
        } else {
            let text = shares.map { "\($0.pid) \($0.token) \($0.bytes) \($0.owner)\n" }.joined()
            ftruncate(fd, 0)
            _ = text.withCString { pwrite(fd, $0, strlen($0), 0) }
        }
        return result
    }
}

/// One cache's part of the RAM pool.  Released by `release()` or when the
/// object goes away; releasing twice is harmless.
public final class RAMShare {
    public let bytes: Int
    private let pool: RAMPool
    private let share: RAMPool.Share
    private let lock = NSLock()
    private var released = false

    init(pool: RAMPool, share: RAMPool.Share) {
        self.pool = pool
        self.share = share
        self.bytes = share.bytes
    }

    deinit { release() }

    public func release() {
        lock.lock(); defer { lock.unlock() }
        guard !released else { return }
        released = true
        pool.release(share)
    }
}
