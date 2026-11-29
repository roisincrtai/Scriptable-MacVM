import XCTest
@testable import MacVMYAML

final class CodableTests: XCTestCase {
    struct Primitives: Codable, Equatable {
        var bool = true
        var string = "text"
        var int = -42
        var int8: Int8 = -8
        var int16: Int16 = 16
        var int32: Int32 = -32
        var int64: Int64 = .min
        var uint: UInt = 7
        var uint8: UInt8 = 255
        var uint16: UInt16 = 65535
        var uint32: UInt32 = .max
        var uint64: UInt64 = .max
        var double = 3.25
        var float: Float = 0.5
        var specialString = "true"
        var multiLine = "first\nsecond\n"
    }

    func testPrimitivesRoundTrip() throws {
        let value = Primitives()
        let text = try YAMLEncoder().encode(value)
        XCTAssertEqual(try YAMLDecoder().decode(Primitives.self, from: text), value)
        XCTAssertTrue(text.contains("specialString: \"true\""), text)
        XCTAssertTrue(text.contains("uint64: 18446744073709551615"), text)
        XCTAssertTrue(text.contains("multiLine: |\n  first\n  second\n"), text)
    }

    func testKeyOrderFollowsProperties() throws {
        struct Ordered: Codable { var zeta = 1; var alpha = 2; var mid = 3 }
        XCTAssertEqual(try YAMLEncoder().encode(Ordered()), "zeta: 1\nalpha: 2\nmid: 3\n")
    }

    struct Share: Codable, Equatable { var name: String; var path: String; var readOnly: Bool }
    enum OS: String, Codable { case macOS, linux }
    enum Boot: Codable, Equatable { case efi(variables: String), linux(kernel: String, args: [String]), macOS }

    struct Config: Codable, Equatable {
        var name: String
        var os: OS
        var cpus: Int
        var memoryBytes: UInt64
        var disks: [UInt64]
        var shares: [Share]?
        var note: String?
        var tags: [String: Int]
        var boot: Boot
        var created: Date
        var identity: Data
        var home: URL
        var ratio: Double?
    }

    private func sampleConfig() -> Config {
        Config(name: "test", os: .macOS, cpus: 4, memoryBytes: 8 << 30, disks: [80 << 30, 20 << 30],
               shares: [Share(name: "build", path: "/tmp/build dir", readOnly: true)],
               note: nil, tags: ["a": 1], boot: .linux(kernel: "/k", args: ["console=hvc0", "quiet"]),
               created: Date(timeIntervalSince1970: 1_795_000_000.5), identity: Data([0, 1, 2, 250, 255]),
               home: URL(string: "file:///Users/x/Documents/macvm/test/")!, ratio: 0.75)
    }

    func testStructRoundTrip() throws {
        let config = sampleConfig()
        let text = try YAMLEncoder().encode(config)
        XCTAssertFalse(text.contains("note"), "nil optionals are omitted:\n\(text)")
        XCTAssertTrue(text.contains("os: macOS"))
        XCTAssertTrue(text.contains("identity: AAEC+v8="), text)
        XCTAssertTrue(text.contains("created: \"2026-") || text.contains("created: 2026-"), text)
        XCTAssertEqual(try YAMLDecoder().decode(Config.self, from: text), config)
    }

    func testDateAndDataStrategies() throws {
        struct D: Codable, Equatable { var when: Date; var blob: Data }
        let value = D(when: Date(timeIntervalSince1970: 1000), blob: Data("hi".utf8))
        let enc = YAMLEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        let text = try enc.encode(value)
        XCTAssertTrue(text.contains("when: 1000.0"), text)
        let dec = YAMLDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try dec.decode(D.self, from: text), value)
    }

    func testDecodesHandWrittenYAML() throws {
        let text = """
        # A VM
        name: test          # the name
        os: linux
        cpus: 0x4
        memoryBytes: 8589934592
        disks: [85899345920]
        tags: {}
        boot:
          efi:
            variables: nvram.bin
        created: 2026-11-28T20:00:00Z
        identity: |
          AAEC
          +v8=
        home: "file:///tmp/"
        note: >
          folded
          note
        """
        let config = try YAMLDecoder().decode(Config.self, from: text)
        XCTAssertEqual(config.os, .linux)
        XCTAssertEqual(config.cpus, 4)
        XCTAssertEqual(config.boot, .efi(variables: "nvram.bin"))
        XCTAssertEqual(config.identity, Data([0, 1, 2, 250, 255]))
        XCTAssertEqual(config.note, "folded note\n")
        XCTAssertNil(config.shares)
        XCTAssertNil(config.ratio)
    }

    func testOptionalsAndNull() throws {
        struct O: Codable, Equatable { var a: Int?; var b: String?; var c: [Int]? }
        XCTAssertEqual(try YAMLDecoder().decode(O.self, from: "a: null\nb: ~\n"), O(a: nil, b: nil, c: nil))
        XCTAssertEqual(try YAMLDecoder().decode(O.self, from: "a: 1\nb: \"null\"\nc: [1]"), O(a: 1, b: "null", c: [1]))
        XCTAssertEqual(try YAMLEncoder().encode(O(a: nil, b: nil, c: nil)), "{}\n")
    }

    func testStringFromNonStringScalar() throws {
        struct S: Codable { var v: String }
        XCTAssertEqual(try YAMLDecoder().decode(S.self, from: "v: 123").v, "123")
        XCTAssertEqual(try YAMLDecoder().decode(S.self, from: "v: true").v, "true")
    }

    func testTopLevelValues() throws {
        XCTAssertEqual(try YAMLDecoder().decode([Int].self, from: "- 1\n- 2"), [1, 2])
        XCTAssertEqual(try YAMLDecoder().decode([String: [String]].self, from: "a: [x]\nb: []"), ["a": ["x"], "b": []])
        XCTAssertEqual(try YAMLDecoder().decode(Int.self, from: "7"), 7)
        XCTAssertEqual(try YAMLEncoder().encode([1, 2]), "- 1\n- 2\n")
        XCTAssertEqual(try YAMLEncoder().encode("plain"), "plain\n")
        XCTAssertEqual(try YAMLEncoder().encode(Optional<Int>.none), "null\n")
    }

    func testNestedArraysAndOptionalsInArrays() throws {
        struct N: Codable, Equatable { var grid: [[Int]]; var maybe: [Int?] }
        let value = N(grid: [[1, 2], [], [3]], maybe: [1, nil, 3])
        XCTAssertEqual(try YAMLDecoder().decode(N.self, from: try YAMLEncoder().encode(value)), value)
    }

    func testHeaderComment() throws {
        let enc = YAMLEncoder()
        enc.headerComment = "MacVM virtual machine\n\nEdit while stopped."
        let text = try enc.encode(["a": 1])
        XCTAssertTrue(text.hasPrefix("# MacVM virtual machine\n#\n# Edit while stopped.\na: 1\n"), text)
        XCTAssertEqual(try YAMLDecoder().decode([String: Int].self, from: text), ["a": 1])
    }

    func testCustomCodingKeysAndNestedContainers() throws {
        struct Custom: Codable, Equatable {
            var cpuCount: Int
            var display: (Int, Int)
            enum CodingKeys: String, CodingKey { case cpuCount = "cpus", display }
            enum DisplayKeys: String, CodingKey { case width, height }
            init(cpuCount: Int, display: (Int, Int)) { self.cpuCount = cpuCount; self.display = display }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                cpuCount = try c.decode(Int.self, forKey: .cpuCount)
                let d = try c.nestedContainer(keyedBy: DisplayKeys.self, forKey: .display)
                display = (try d.decode(Int.self, forKey: .width), try d.decode(Int.self, forKey: .height))
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(cpuCount, forKey: .cpuCount)
                var d = c.nestedContainer(keyedBy: DisplayKeys.self, forKey: .display)
                try d.encode(display.0, forKey: .width)
                try d.encode(display.1, forKey: .height)
            }
            static func == (a: Custom, b: Custom) -> Bool { a.cpuCount == b.cpuCount && a.display == b.display }
        }
        let value = Custom(cpuCount: 6, display: (1920, 1200))
        let text = try YAMLEncoder().encode(value)
        XCTAssertEqual(text, "cpus: 6\ndisplay:\n  width: 1920\n  height: 1200\n")
        XCTAssertEqual(try YAMLDecoder().decode(Custom.self, from: text), value)
    }

    func testClassInheritanceWithSuperEncoder() throws {
        class Base: Codable { var id = 1 }
        final class Derived: Base {
            var extra = "x"
            enum K: String, CodingKey { case extra }
            override init() { super.init() }
            required init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: K.self)
                extra = try c.decode(String.self, forKey: .extra)
                try super.init(from: c.superDecoder())
            }
            override func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: K.self)
                try c.encode(extra, forKey: .extra)
                try super.encode(to: c.superEncoder())
            }
        }
        let d = Derived()
        d.id = 9
        d.extra = "y"
        let text = try YAMLEncoder().encode(d)
        XCTAssertEqual(text, "extra: y\nsuper:\n  id: 9\n")
        let back = try YAMLDecoder().decode(Derived.self, from: text)
        XCTAssertEqual(back.id, 9)
        XCTAssertEqual(back.extra, "y")
    }

    // MARK: Errors

    func testKeyNotFound() {
        struct R: Codable { var required: Int }
        XCTAssertThrowsError(try YAMLDecoder().decode(R.self, from: "other: 1")) { error in
            guard case DecodingError.keyNotFound(let key, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(key.stringValue, "required")
        }
    }

    func testTypeMismatchHasCodingPath() {
        struct Inner: Codable { var n: Int }
        struct Outer: Codable { var items: [Inner] }
        XCTAssertThrowsError(try YAMLDecoder().decode(Outer.self, from: "items:\n  - n: 1\n  - n: abc")) { error in
            guard case DecodingError.typeMismatch(_, let ctx) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(ctx.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }, ["items", "1", "n"])
        }
    }

    func testValueNotFoundForNull() {
        struct R: Codable { var v: Int }
        XCTAssertThrowsError(try YAMLDecoder().decode(R.self, from: "v: ~")) { error in
            guard case DecodingError.typeMismatch = error else {
                guard case DecodingError.valueNotFound = error else { return XCTFail("\(error)") }
                return
            }
        }
        struct S: Codable { var s: String }
        XCTAssertThrowsError(try YAMLDecoder().decode(S.self, from: "s: null")) { error in
            guard case DecodingError.valueNotFound = error else { return XCTFail("\(error)") }
        }
    }

    func testIntegerOverflow() {
        struct Small: Codable { var v: Int8 }
        XCTAssertThrowsError(try YAMLDecoder().decode(Small.self, from: "v: 300"))
        struct U: Codable { var v: UInt }
        XCTAssertThrowsError(try YAMLDecoder().decode(U.self, from: "v: -1"))
    }

    func testWrongContainerKinds() {
        struct M: Codable { var m: [String: Int] }
        XCTAssertThrowsError(try YAMLDecoder().decode(M.self, from: "m: [1]"))
        struct A: Codable { var a: [Int] }
        XCTAssertThrowsError(try YAMLDecoder().decode(A.self, from: "a: {x: 1}"))
    }

    func testInvalidBase64AndDates() {
        struct B: Codable { var d: Data }
        XCTAssertThrowsError(try YAMLDecoder().decode(B.self, from: "d: '***'"))
        struct T: Codable { var t: Date }
        XCTAssertThrowsError(try YAMLDecoder().decode(T.self, from: "t: yesterday"))
    }

    func testSyntaxErrorsSurfaceFromDecoder() {
        struct R: Codable { var a: Int }
        XCTAssertThrowsError(try YAMLDecoder().decode(R.self, from: "a: [")) { error in
            guard case YAMLError.syntax = error else { return XCTFail("\(error)") }
        }
    }
}
