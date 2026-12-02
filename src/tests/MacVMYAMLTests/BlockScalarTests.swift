import XCTest
@testable import MacVMYAML

final class BlockScalarTests: XCTestCase {
    func testLiteralChomping() throws {
        let body = "  line one\n    indented\n  line three\n\n\n"
        XCTAssertEqual(try yaml("v: |\n" + body + "w: 1"), ["v": "line one\n  indented\nline three\n", "w": 1])
        XCTAssertEqual(try yaml("v: |-\n" + body + "w: 1"), ["v": "line one\n  indented\nline three", "w": 1])
        XCTAssertEqual(try yaml("v: |+\n" + body + "w: 1"), ["v": "line one\n  indented\nline three\n\n\n", "w": 1])
    }

    func testFoldedChomping() throws {
        XCTAssertEqual(try yaml("v: >\n  a\n  b\n\n  c\n"), ["v": "a b\nc\n"])
        XCTAssertEqual(try yaml("v: >-\n  a\n  b\n"), ["v": "a b"])
        XCTAssertEqual(try yaml("v: >+\n  a\n\n"), ["v": "a\n\n"])
    }

    func testFoldedKeepsMoreIndentedLines() throws {
        let text = "v: >\n  folded\n  text\n\n    code line 1\n    code line 2\n\n  back to\n  folding\n"
        XCTAssertEqual(try yaml(text), ["v": "folded text\n\n  code line 1\n  code line 2\n\nback to folding\n"])
    }

    func testIndentationIndicator() throws {
        XCTAssertEqual(try yaml("v: |2\n    leading spaces\n  normal\n"), ["v": "  leading spaces\nnormal\n"])
        XCTAssertEqual(try yaml("v: |1-\n  x\n"), ["v": " x"])
        XCTAssertEqual(try yaml("v: |-2\n   y\n"), ["v": " y"])
        XCTAssertEqual(try yaml("|2\n   top\n"), " top\n")
    }

    func testHeaderComment() throws {
        XCTAssertEqual(try yaml("v: | # a comment\n  text\n"), ["v": "text\n"])
    }

    func testEmptyBlockScalars() throws {
        XCTAssertEqual(try yaml("v: |\nw: 1"), ["v": "", "w": 1])
        XCTAssertEqual(try yaml("v: >-\n\nw: 1"), ["v": "", "w": 1])
        XCTAssertEqual(try yaml("v: |+\n\n\nw: 1"), ["v": "\n\n", "w": 1])
        XCTAssertEqual(try yaml("|"), "")
    }

    func testBlockScalarsInSequences() throws {
        XCTAssertEqual(try yaml("- |\n  one\n  two\n- >\n  three\n  four\n- end"), ["one\ntwo\n", "three four\n", "end"])
    }

    func testBlockScalarEndsAtLessIndentedKey() throws {
        XCTAssertEqual(try yaml("a:\n  b: |\n    deep\n  c: 2\nd: 3"), ["a": ["b": "deep\n", "c": 2], "d": 3])
    }

    func testTopLevelBlockScalarAndDocumentEnd() throws {
        XCTAssertEqual(try YAML.parseAll("--- |\n  doc one\n--- |\n  doc two\n").map { try $0.resolved() },
                       ["doc one\n", "doc two\n"])
        XCTAssertEqual(try YAML.parseAll("--- |\ntext at column 0\n...\n").map { try $0.resolved() }, ["text at column 0\n"])
    }

    func testPreservesSpecialCharacters() throws {
        XCTAssertEqual(try yaml("v: |\n  # not a comment\n  key: value\n  - item\n  \"quotes\" 'and' \\backslash\n"),
                       ["v": "# not a comment\nkey: value\n- item\n\"quotes\" 'and' \\backslash\n"])
    }

    func testInvalidHeaders() {
        assertSyntaxError("v: |x\n  a", contains: "block scalar header")
        assertSyntaxError("v: |0\n  a", contains: "indentation indicator")
        assertSyntaxError("v: |--\n  a", contains: "chomping")
    }

    func testLeadingEmptyLinesMoreIndented() {
        assertSyntaxError("v: |\n      \n  text\n", contains: "more indented")
    }
}
