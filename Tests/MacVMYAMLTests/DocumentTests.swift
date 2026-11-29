import XCTest
@testable import MacVMYAML

final class DocumentTests: XCTestCase {
    func testEmptyStreams() throws {
        XCTAssertNil(try YAML.parse(""))
        XCTAssertNil(try YAML.parse("# only a comment\n\n"))
        XCTAssertEqual(try YAML.parseAll("").count, 0)
    }

    func testExplicitDocuments() throws {
        let docs = try YAML.parseAll("---\na: 1\n---\nb: 2\n...\n---\n- 3\n")
        XCTAssertEqual(try docs.map { try $0.resolved() }, [["a": 1], ["b": 2], [3]])
    }

    func testInlineDocumentContent() throws {
        XCTAssertEqual(try YAML.parseAll("--- scalar\n--- [1, 2]\n--- {a: b}").map { try $0.resolved() },
                       ["scalar", [1, 2], ["a": "b"]])
    }

    func testEmptyExplicitDocuments() throws {
        XCTAssertEqual(try YAML.parseAll("---\n---\n").map { try $0.resolved() }, [nil, nil])
        XCTAssertEqual(try YAML.parseAll("--- # c\n...\n").map { try $0.resolved() }, [nil])
    }

    func testParseRejectsMultipleDocuments() {
        XCTAssertThrowsError(try YAML.parse("---\na\n---\nb"))
    }

    func testDirectives() throws {
        XCTAssertEqual(try yaml("%YAML 1.2\n---\na: 1"), ["a": 1])
        XCTAssertEqual(try yaml("%YAML 1.1\n---\nyes"), "yes")
        assertSyntaxError("%YAML 2.0\n---\na", contains: "version")
        assertSyntaxError("%YAML 1.2\na: 1", contains: "---")
        let node = try XCTUnwrap(YAML.parse("%TAG !e! tag:example.com,2026:\n---\nv: !e!point 1"))
        guard case .scalar(let s) = node["v"] else { return XCTFail("expected scalar") }
        XCTAssertEqual(s.tag, "tag:example.com,2026:point")
        assertSyntaxError("v: !x!y 1", contains: "undefined tag handle")
    }

    func testTagHandlesResetBetweenDocuments() {
        assertSyntaxError("%TAG !e! tag:x:\n---\na: !e!t 1\n...\n---\nb: !e!t 2", contains: "undefined tag handle")
    }

    func testDocumentMarkersNeedColumnZeroAndSeparation() throws {
        XCTAssertEqual(try yaml("a: ---x"), ["a": "---x"])
        XCTAssertEqual(try yaml("- ---"), ["---"])
        XCTAssertEqual(try yaml("a: ...b"), ["a": "...b"])
    }

    func testContentAfterDocumentEnd() {
        assertSyntaxError("a: 1\n... junk", contains: "unexpected content")
    }
}

final class AnchorAliasTests: XCTestCase {
    func testScalarAndCollectionAliases() throws {
        let text = """
        base: &base
          cpus: 4
          memory: 8
        name: &n test
        copy: *base
        label: *n
        list: [*n, *n]
        """
        XCTAssertEqual(try yaml(text), [
            "base": ["cpus": 4, "memory": 8], "name": "test",
            "copy": ["cpus": 4, "memory": 8], "label": "test", "list": ["test", "test"],
        ])
    }

    func testAliasAsKey() throws {
        XCTAssertEqual(try yaml("k: &key name\n*key : value"), ["k": "name", "name": "value"])
    }

    func testAnchorOnSequenceItemsAndFlow() throws {
        XCTAssertEqual(try yaml("- &a 1\n- *a\n- [&b x, *b]"), [1, 1, ["x", "x"]])
    }

    func testRedefinedAnchorUsesLatest() throws {
        XCTAssertEqual(try yaml("- &a one\n- *a\n- &a two\n- *a"), ["one", "one", "two", "two"])
    }

    func testUndefinedAlias() {
        assertSyntaxError("a: *missing", line: 1, column: 4, contains: "undefined alias")
    }

    func testAnchorsDoNotCrossDocuments() {
        assertSyntaxError("--- &a 1\n--- *a", contains: "undefined alias")
    }

    func testTwoAnchorsIsAnError() {
        assertSyntaxError("a: &x &y 1", contains: "only one anchor")
    }
}

final class SyntaxErrorTests: XCTestCase {
    func testTabIndentation() {
        assertSyntaxError("a:\n\tb: 1", line: 2, column: 1, contains: "tabs")
    }

    func testBadIndentation() {
        assertSyntaxError("a: 1\n  b: 2", line: 2, column: 3, contains: "indentation")
        assertSyntaxError("a:\n  - b\n - c", line: 3, contains: "indentation")
        // A deeper line after a plain value is a continuation, not an error.
        XCTAssertEqual(try yaml("- a\n  - b"), ["a - b"])
        assertSyntaxError("a:\n  b: 1\n    c: 2", line: 3, contains: "indentation")
    }

    func testDuplicateKeys() {
        assertSyntaxError("a: 1\nb: 2\na: 3", line: 3, column: 1, contains: "duplicate")
        assertSyntaxError("1: x\n1: y", line: 2, contains: "duplicate")
        assertSyntaxError("x:\n  k: 1\n  k: 2", line: 3, column: 3, contains: "duplicate")
    }

    func testSequenceEntryWhereKeyExpected() {
        assertSyntaxError("a: 1\n- b", line: 2, contains: "sequence entry")
    }

    func testMappingOnKeyLine() {
        assertSyntaxError("a: b: c", contains: "unexpected")
        assertSyntaxError("a: x: 1\n", line: 1)
    }

    func testStrayContent() {
        assertSyntaxError("'a' b", line: 1, column: 5, contains: "unexpected content")
        assertSyntaxError("a: 'x' y", contains: "unexpected content")
    }

    func testReservedIndicators() {
        assertSyntaxError("a: @x", contains: "cannot start")
        assertSyntaxError("a: `x", contains: "cannot start")
    }

    func testErrorDescriptionMentionsPosition() {
        do {
            _ = try YAML.parse("a: 1\nb: [")
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("line 2"), "\(error)")
        }
    }
}
