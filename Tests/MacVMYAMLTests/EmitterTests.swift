import XCTest
@testable import MacVMYAML

final class EmitterTests: XCTestCase {
    func testBlockLayout() {
        let value: YAMLValue = [
            "name": "test",
            "cpus": 4,
            "ratio": 1.5,
            "enabled": true,
            "nothing": nil,
            "disks": [80, 20],
            "shares": [["name": "build", "readOnly": true], ["name": "src", "readOnly": false]],
            "nested": ["deep": ["x": 1]],
            "empty list": [],
            "empty map": [:],
            "matrix": [[1, 2], [3]],
        ]
        let expected = """
        name: test
        cpus: 4
        ratio: 1.5
        enabled: true
        nothing: null
        disks:
          - 80
          - 20
        shares:
          - name: build
            readOnly: true
          - name: src
            readOnly: false
        nested:
          deep:
            x: 1
        empty list: []
        empty map: {}
        matrix:
          - - 1
            - 2
          - - 3

        """
        XCTAssertEqual(YAML.emit(value), expected)
        assertRoundTrip(value)
    }

    func testIndentWidth() {
        XCTAssertEqual(YAML.emit(["a": ["b": 1]], indent: 4), "a:\n    b: 1\n")
    }

    func testStringsThatMustBeQuoted() {
        let cases: [String: String] = [
            "": "\"\"", "true": "\"true\"", "null": "\"null\"", "~": "\"~\"", "123": "\"123\"",
            "1.5": "\"1.5\"", "0x1F": "\"0x1F\"", ".inf": "\".inf\"", "- a": "\"- a\"", "a: b": "\"a: b\"",
            "x #y": "\"x #y\"", "#c": "\"#c\"", "end:": "\"end:\"", " lead": "\" lead\"", "trail ": "\"trail \"",
            "[x]": "\"[x]\"", "{x}": "\"{x}\"", "*a": "\"*a\"", "&a": "\"&a\"", "!t": "\"!t\"", "|": "\"|\"",
            ">": "\">\"", "'": "\"'\"", "\"": "\"\\\"\"", "%x": "\"%x\"", "@x": "\"@x\"", "`x": "\"`x\"",
            "---": "\"---\"", "...": "\"...\"", "a\tb": "\"a\\tb\"", "\u{0}": "\"\\0\"", "\u{7F}": "\"\\x7F\"",
        ]
        for (input, expected) in cases {
            XCTAssertEqual(YAML.emit(YAMLValue.string(input)), expected + "\n", "for \(input.debugDescription)")
        }
    }

    func testStringsThatStayPlain() {
        for s in ["hello", "hello world", "a:b", "a#b", "-x", "?x", "path/to/file.txt", "e5", "yes",
                  "1.2.3", "héllo", "😀", "it's", "say \"hi\"", "C:\\dir"] {
            XCTAssertEqual(YAML.emit(YAMLValue.string(s)), s + "\n", "for \(s.debugDescription)")
        }
    }

    func testMultiLineStringsUseLiteralBlocks() {
        XCTAssertEqual(YAML.emit(["v": "line one\nline two\n"]), "v: |\n  line one\n  line two\n")
        XCTAssertEqual(YAML.emit(["v": "no newline\nat end"]), "v: |-\n  no newline\n  at end\n")
        XCTAssertEqual(YAML.emit(["v": "many\n\n\n"]), "v: |+\n  many\n\n\n")
        XCTAssertEqual(YAML.emit(["v": " leading space\nx"]), "v: \" leading space\\nx\"\n")
        XCTAssertEqual(YAML.emit(["v": "a\r\nb"]), "v: \"a\\r\\nb\"\n")
        assertRoundTrip(["v": "line one\nline two\n"])
        assertRoundTrip(["v": "a\n\n  indented after blank\nend"])
    }

    func testKeysAreQuotedWhenNeeded() {
        XCTAssertEqual(YAML.emit(["a b": 1, "true": 2, "x: y": 3, "1": 4, "": 5, "[k]": 6]),
                       "a b: 1\n\"true\": 2\n\"x: y\": 3\n\"1\": 4\n\"\": 5\n\"[k]\": 6\n")
    }

    func testComplexKeys() {
        let value: YAMLValue = [["a", "b"]: "seq key", ["k": 1]: "map key", 7: "int key", true: "bool key"]
        assertRoundTrip(value)
        XCTAssertTrue(YAML.emit(value).contains("? - a"))
    }

    func testDoubles() {
        XCTAssertEqual(YAML.emit(.double(1)), "1.0\n")
        XCTAssertEqual(YAML.emit(.double(.infinity)), ".inf\n")
        XCTAssertEqual(YAML.emit(.double(-.infinity)), "-.inf\n")
        XCTAssertEqual(YAML.emit(.double(.nan)), ".nan\n")
        for d in [0.0, -0.5, 1e-5, 1e16, 123456.789, Double.leastNonzeroMagnitude, Double.greatestFiniteMagnitude] {
            assertRoundTrip(.double(d))
        }
    }

    func testTricksyStringsRoundTrip() {
        let strings = [
            "", " ", "  ", "\t", "\n", "\n\n", "a\n", "\na", "true", "False", "NULL", "~", "123", "-1", "+1",
            "0o17", "0x1F", "1e3", ".5", ".inf", "-.inf", ".nan", "- ", "-", "? ", "?", ": ", ":", "a: b",
            "a #b", "#", "x:", "[", "]", "{", "}", ",", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`",
            "---", "...", "--- x", "a\\b", "a\"b'c", "\u{0}\u{1}\u{1F}", "\u{7F}\u{85}\u{A0}", "\u{2028}\u{2029}",
            "\u{FEFF}bom", "é", "日本語", "😀👍", "tab\there", "cr\rhere", "crlf\r\nhere", " lead", "trail ",
            "multi\nline\nstring", "ends with newline\n", "  indented\nfirst", "x\n  y\n    z\n", "a\n \nb",
        ]
        for s in strings {
            assertRoundTrip(.string(s))
            assertRoundTrip(["key": .string(s)])
            assertRoundTrip([.string(s): "as key"])
            assertRoundTrip([.string(s)])
        }
    }

    func testTagsAreEmitted() throws {
        let node: YAMLNode = .mapping([YAMLPair(.string("p"), .scalar(YAMLScalar("1,2", style: .plain, tag: "!point")))])
        let text = YAML.emit(node)
        XCTAssertEqual(text, "p: !point 1,2\n")
        let back = try XCTUnwrap(YAML.parse(text))
        guard case .scalar(let s) = back["p"] else { return XCTFail("expected scalar") }
        XCTAssertEqual(s.tag, "!point")
        XCTAssertEqual(YAML.emit(.scalar(YAMLScalar("5", style: .plain, tag: YAMLTag.str))), "!!str 5\n")
    }

    func testMultipleDocuments() throws {
        let text = YAMLEmitter().emit(documents: [.plain("1"), YAMLValue.array(["a"]).node])
        XCTAssertEqual(try YAML.parseAll(text).map { try $0.resolved() }, [1, ["a"]])
    }

    func testRandomizedRoundTrip() {
        var rng = SeededRandom(seed: 20261128)
        for _ in 0..<400 {
            assertRoundTrip(randomValue(depth: 0, rng: &rng))
        }
    }

    // MARK: Random trees

    private func randomString(_ rng: inout SeededRandom) -> String {
        let alphabet = Array("abcXYZ019 -_:#,[]{}&*!|>'\"%@`?\n\t\\/.~é😀")
        let length = Int(rng.next() % 12)
        return String((0..<length).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] })
    }

    private func randomValue(depth: Int, rng: inout SeededRandom) -> YAMLValue {
        let pick = rng.next() % (depth > 3 ? 6 : 8)
        switch pick {
        case 0: return .null
        case 1: return .bool(rng.next() % 2 == 0)
        case 2: return .int(Int(truncatingIfNeeded: rng.next()) >> Int(rng.next() % 60))
        case 3: return .double(Double(Int(truncatingIfNeeded: rng.next() % 2_000_000) - 1_000_000) / 64)
        case 4, 5: return .string(randomString(&rng))
        case 6:
            return .array((0..<Int(rng.next() % 5)).map { _ in randomValue(depth: depth + 1, rng: &rng) })
        default:
            var pairs: [YAMLValuePair] = []
            var seen = Set<YAMLValue>()
            for _ in 0..<Int(rng.next() % 5) {
                let key: YAMLValue = rng.next() % 4 == 0 ? randomValue(depth: depth + 2, rng: &rng) : .string(randomString(&rng))
                guard seen.insert(key).inserted else { continue }
                pairs.append(YAMLValuePair(key, randomValue(depth: depth + 1, rng: &rng)))
            }
            return .mapping(pairs)
        }
    }
}

struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
