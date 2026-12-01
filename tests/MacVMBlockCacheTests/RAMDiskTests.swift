import Foundation
import XCTest
@testable import MacVMBlockCache

final class RAMDiskTests: XCTestCase {
    func testUntouchedReadsZerosWithoutMemory() throws {
        let d = try RAMDisk(size: 1 << 30)
        var buf = [UInt8](repeating: 0xFF, count: 1 << 20)
        try buf.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: 512 << 20, length: 1 << 20) }
        XCTAssertTrue(buf.allSatisfy { $0 == 0 })
        XCTAssertEqual(d.allocatedBytes, 0)
    }

    func testRandomIOAgainstReference() throws {
        let size = 8 << 20 + 512
        let d = try RAMDisk(size: UInt64(size), chunkSize: 4096)
        var ref = [UInt8](repeating: 0, count: size)
        var rng = SplitMix(77)
        var buf = [UInt8](repeating: 0, count: 50_000)
        for _ in 0..<5000 {
            let off = Int(rng.next() % UInt64(size)), len = min(size - off, 1 + Int(rng.next() % 50_000))
            switch rng.next() % 10 {
            case 0..<4:
                try buf.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: UInt64(off), length: len) }
                XCTAssertTrue(buf[0..<len] == ref[off..<(off + len)], "read \(off)+\(len)")
            case 4..<8:
                for i in 0..<len { buf[i] = UInt8(truncatingIfNeeded: rng.next()) }
                try buf.withUnsafeBytes { try d.write(from: $0.baseAddress!, offset: UInt64(off), length: len) }
                ref.replaceSubrange(off..<(off + len), with: buf[0..<len])
            default:
                let zero = rng.next() % 2 == 0
                try d.discard(offset: UInt64(off), length: UInt64(len), zeroPartial: zero)
                let first = (off + 4095) / 4096 * 4096, end = (off + len) / 4096 * 4096
                if first < end { for i in first..<end { ref[i] = 0 } }
                if zero { for i in off..<(off + len) { ref[i] = 0 } }
            }
        }
        var all = [UInt8](repeating: 0, count: size)
        try all.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: 0, length: size) }
        XCTAssertTrue(all == ref)
        XCTAssertLessThanOrEqual(d.allocatedBytes, UInt64((size + 4095) / 4096 * 4096))
    }

    func testDiscardFreesAndCloseFreesAll() throws {
        let d = try RAMDisk(size: 16 << 20)
        let data = [UInt8](repeating: 7, count: 4 << 20)
        try data.withUnsafeBytes { try d.write(from: $0.baseAddress!, offset: 0, length: data.count) }
        XCTAssertEqual(d.allocatedBytes, 4 << 20)
        try d.discard(offset: 0, length: 2 << 20, zeroPartial: false)
        XCTAssertEqual(d.allocatedBytes, 2 << 20)
        d.close()
        XCTAssertEqual(d.allocatedBytes, 0)
        var b = [UInt8](repeating: 0, count: 1)
        XCTAssertThrowsError(try b.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: 0, length: 1) })
    }

    func testBoundsAndSizes() throws {
        XCTAssertThrowsError(try RAMDisk(size: 0))
        XCTAssertThrowsError(try RAMDisk(size: 1000))
        let d = try RAMDisk(size: 4096)
        var b = [UInt8](repeating: 0, count: 2)
        XCTAssertThrowsError(try b.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: 4095, length: 2) })
        XCTAssertThrowsError(try b.withUnsafeBytes { try d.write(from: $0.baseAddress!, offset: 4096, length: 1) })
        XCTAssertNoThrow(try b.withUnsafeBytes { try d.write(from: $0.baseAddress!, offset: 4094, length: 2) })
    }

    func testConcurrentDisjointWriters() throws {
        let d = try RAMDisk(size: 8 << 20)
        DispatchQueue.concurrentPerform(iterations: 8) { t in
            let block = [UInt8](repeating: UInt8(t + 1), count: 1 << 20)
            try! block.withUnsafeBytes { try d.write(from: $0.baseAddress!, offset: UInt64(t << 20), length: block.count) }
        }
        for t in 0..<8 {
            var b = [UInt8](repeating: 0, count: 1 << 20)
            let n = b.count
            try b.withUnsafeMutableBytes { try d.read(into: $0.baseAddress!, offset: UInt64(t << 20), length: n) }
            XCTAssertTrue(b.allSatisfy { $0 == UInt8(t + 1) })
        }
    }
}
