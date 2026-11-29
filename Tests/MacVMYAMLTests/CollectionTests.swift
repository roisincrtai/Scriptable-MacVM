import XCTest
@testable import MacVMYAML

final class BlockCollectionTests: XCTestCase {
    func testNestedMappings() throws {
        let text = """
        vm:
          name: test
          hardware:
            cpus: 4
            memory: 8
        other: true
        """
        XCTAssertEqual(try yaml(text), ["vm": ["name": "test", "hardware": ["cpus": 4, "memory": 8]], "other": true])
    }

    func testKeyOrderIsPreserved() throws {
        let node = try XCTUnwrap(YAML.parse("z: 1\na: 2\nm: 3"))
        guard case .mapping(let pairs, _) = node else { return XCTFail("expected mapping") }
        XCTAssertEqual(pairs.map { $0.key.scalarValue }, ["z", "a", "m"])
    }

    func testSequences() throws {
        XCTAssertEqual(try yaml("- a\n- b\n- c"), ["a", "b", "c"])
        XCTAssertEqual(try yaml("- 1\n-\n- 3"), [1, nil, 3])
        XCTAssertEqual(try yaml("-\n  nested: map\n-\n  - nested\n  - seq"), [["nested": "map"], ["nested", "seq"]])
    }

    func testCompactNestedForms() throws {
        XCTAssertEqual(try yaml("- name: a\n  size: 1\n- name: b\n  size: 2"),
                       [["name": "a", "size": 1], ["name": "b", "size": 2]])
        XCTAssertEqual(try yaml("- - a\n  - b\n- - c"), [["a", "b"], ["c"]])
        XCTAssertEqual(try yaml("- - - deep"), [[["deep"]]])
        XCTAssertEqual(try yaml("- key: - not allowed"), [["key": "- not allowed"]])
    }

    func testSequenceAtKeyIndentation() throws {
        XCTAssertEqual(try yaml("items:\n- a\n- b\nnext: 1"), ["items": ["a", "b"], "next": 1])
        XCTAssertEqual(try yaml("items:\n  - a\n  - b\nnext: 1"), ["items": ["a", "b"], "next": 1])
    }

    func testEmptyValues() throws {
        XCTAssertEqual(try yaml("a:\nb:\n  c:\nd: 1"), ["a": nil, "b": ["c": nil], "d": 1])
        XCTAssertEqual(try yaml("a: # comment only\nb: 2"), ["a": nil, "b": 2])
    }

    func testExplicitKeys() throws {
        XCTAssertEqual(try yaml("? a\n: 1\n? b\n? - x\n  - y\n: seq key"),
                       ["a": 1, "b": nil, ["x", "y"]: "seq key"])
        XCTAssertEqual(try yaml("? |\n  block key\n: v"), ["block key\n": "v"])
    }

    func testFlowCollectionsAsKeysAndValues() throws {
        XCTAssertEqual(try yaml("[a, b]: pair\n{x: 1}: map"), [["a", "b"]: "pair", ["x": 1]: "map"])
        XCTAssertEqual(try yaml("k: [1, 2]\nm: {a: b}"), ["k": [1, 2], "m": ["a": "b"]])
    }

    func testDeepIndentationChanges() throws {
        let text = "a:\n    b:\n        c: 1\n    d: 2\ne: 3"
        XCTAssertEqual(try yaml(text), ["a": ["b": ["c": 1], "d": 2], "e": 3])
    }

    func testCommentsEverywhere() throws {
        let text = """
        # header
        a: 1 # trailing
        # between
        b:
          # inside
          - x # item
          # after item
          - y

        # end
        """
        XCTAssertEqual(try yaml(text), ["a": 1, "b": ["x", "y"]])
    }

    func testPropertiesOnKeysAndCollections() throws {
        XCTAssertEqual(try yaml("&k key: value\nother: *k"), ["key": "value", "other": "key"])
        XCTAssertEqual(try yaml("m: &m\n  x: 1\nn: *m"), ["m": ["x": 1], "n": ["x": 1]])
        XCTAssertEqual(try yaml("s: !!seq\n- 1"), ["s": [1]])
    }
}

final class FlowCollectionTests: XCTestCase {
    func testFlowSequences() throws {
        XCTAssertEqual(try yaml("[a, b, c]"), ["a", "b", "c"])
        XCTAssertEqual(try yaml("[1, 2.5, true, null, ~, 'q', \"d\"]"), [1, 2.5, true, nil, nil, "q", "d"])
        XCTAssertEqual(try yaml("[]"), [])
        XCTAssertEqual(try yaml("[a, [b, [c]], {d: e}]"), ["a", ["b", ["c"]], ["d": "e"]])
        XCTAssertEqual(try yaml("[a, b,]"), ["a", "b"])
    }

    func testFlowMappings() throws {
        XCTAssertEqual(try yaml("{a: 1, b: two, c: [3]}"), ["a": 1, "b": "two", "c": [3]])
        XCTAssertEqual(try yaml("{}"), [:])
        XCTAssertEqual(try yaml("{a, b: }"), ["a": nil, "b": nil])
        XCTAssertEqual(try yaml("{a: 1,}"), ["a": 1])
        XCTAssertEqual(try yaml("{? x : y}"), ["x": "y"])
    }

    func testJSONCompatible() throws {
        let json = #"{"name": "test", "cpus": 4, "tags": ["a", "b"], "nested": {"ok": true, "none": null}}"#
        XCTAssertEqual(try yaml(json), ["name": "test", "cpus": 4, "tags": ["a", "b"], "nested": ["ok": true, "none": nil]])
        XCTAssertEqual(try yaml(#"{"a":1,"b":[1,2]}"#), ["a": 1, "b": [1, 2]])
    }

    func testMultiLineFlow() throws {
        let text = """
        list: [
          one,   # comment
          two words,
          {k: v},
        ]
        map: {
          a: 1,
          b: [x,
              y]
        }
        """
        XCTAssertEqual(try yaml(text), ["list": ["one", "two words", ["k": "v"]], "map": ["a": 1, "b": ["x", "y"]]])
    }

    func testPlainScalarsWithIndicatorsInFlow() throws {
        XCTAssertEqual(try yaml("[a:b, http://x.y/z, -1, a-b]"), ["a:b", "http://x.y/z", -1, "a-b"])
    }

    func testSinglePairMappingsInSequence() throws {
        XCTAssertEqual(try yaml("[a: 1, b: 2, c]"), [["a": 1], ["b": 2], "c"])
        XCTAssertEqual(try yaml("[\"k\":v]"), [["k": "v"]])
        XCTAssertEqual(try yaml("[a: ]"), [["a": nil]])
    }

    func testFlowInBlock() throws {
        XCTAssertEqual(try yaml("- [1, 2]\n- {a: [b, {c: d}]}"), [[1, 2], ["a": ["b", ["c": "d"]]]])
    }

    func testFlowErrors() {
        assertSyntaxError("[a, b", contains: "unterminated flow sequence")
        assertSyntaxError("{a: 1", contains: "unterminated flow mapping")
        assertSyntaxError("[a b c] x", contains: "unexpected content")
        assertSyntaxError("[a, , b]", contains: "unexpected ','")
        assertSyntaxError("{a: 1 b: 2}", contains: "expected ',' or '}'")
        assertSyntaxError("[a] [b]", contains: "unexpected content")
        assertSyntaxError("{a: 1, a: 2}", line: 1, column: 8, contains: "duplicate")
    }
}
