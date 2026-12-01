import Darwin
import Foundation

/// A disk held in memory: sparse, in chunks allocated on first write.
/// Untouched ranges read as zeros without allocating; trim and
/// write-zeroes give whole chunks back.  Contents live as long as the
/// object.  Thread-safe: one lock around each request.
public final class RAMDisk {
    public let size: UInt64
    public let chunkSize: Int

    private var chunks: [UInt64: UnsafeMutableRawPointer] = [:]
    private let lock = NSLock()
    private var closed = false

    /// - Parameters:
    ///   - size: bytes (a multiple of 512).
    ///   - chunkSize: allocation unit (a power of two, at least 4096).
    public init(size: UInt64, chunkSize: Int = 64 << 10) throws {
        guard size > 0, size % 512 == 0 else { throw BlockCacheError("RAM disk size must be a non-zero multiple of 512") }
        guard chunkSize >= 4096, chunkSize & (chunkSize - 1) == 0 else { throw BlockCacheError("bad chunk size") }
        self.size = size
        self.chunkSize = chunkSize
    }

    deinit { close() }

    /// Frees all memory; further requests fail.  Idempotent.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        for p in chunks.values { free(p) }
        chunks = [:]
    }

    /// Bytes of memory holding data.
    public var allocatedBytes: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return UInt64(chunks.count) * UInt64(chunkSize)
    }

    public func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, UInt64(length))
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let index = pos / UInt64(chunkSize)
            let inChunk = Int(pos % UInt64(chunkSize))
            let n = min(length - done, chunkSize - inChunk)
            if let c = chunks[index] { memcpy(buffer + done, c + inChunk, n) } else { memset(buffer + done, 0, n) }
            done += n
        }
    }

    public func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, UInt64(length))
        var done = 0
        while done < length {
            let pos = offset + UInt64(done)
            let index = pos / UInt64(chunkSize)
            let inChunk = Int(pos % UInt64(chunkSize))
            let n = min(length - done, chunkSize - inChunk)
            let c: UnsafeMutableRawPointer
            if let existing = chunks[index] {
                c = existing
            } else {
                guard let fresh = calloc(1, chunkSize) else { throw BlockCacheError("RAM disk: out of memory") }
                chunks[index] = fresh
                c = fresh
            }
            memcpy(c + inChunk, buffer + done, n)
            done += n
        }
    }

    /// Whole chunks in the range are freed (they read as zeros again);
    /// partial chunks are zero-filled when `zeroPartial` (write-zeroes) and
    /// left alone otherwise (trim is advisory).
    public func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        try check(offset, length)
        let cs = UInt64(chunkSize)
        var pos = offset
        let end = offset + length
        while pos < end {
            let index = pos / cs
            let inChunk = Int(pos % cs)
            let n = Int(min(end - pos, cs - UInt64(inChunk)))
            if n == chunkSize {
                if let c = chunks.removeValue(forKey: index) { free(c) }
            } else if zeroPartial, let c = chunks[index] {
                memset(c + inChunk, 0, n)
            }
            pos += UInt64(n)
        }
    }

    private func check(_ offset: UInt64, _ length: UInt64) throws {
        guard !closed else { throw BlockCacheError("RAM disk is closed") }
        guard offset <= size, length <= size - offset else {
            throw BlockCacheError("request \(offset)+\(length) is beyond the end of the disk (\(size))")
        }
    }
}
