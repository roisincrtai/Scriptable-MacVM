import XCTest
@testable import MacVMYAML

final class ScalarResolutionTests: XCTestCase {
    func testNullForms() throws {
        for text in ["~", "null", "Null", "NULL", ""] {
            XCTAssertEqual(try yaml("v: \(text)"), ["v": nil], text)
        }
        XCTAssertEqual(try yaml("~"), nil)
        XCTAssertEqual(try yaml(""), nil)
    }

    func testBooleans() throws {
        for (text, expected) in [("true", true), ("True", true), ("TRUE", true),
                                 ("false", false), ("False", false), ("FALSE", false)] {
            XCTAssertEqual(try yaml(text), .bool(expected), text)
        }
        // YAML 1.1 booleans are plain strings in 1.2.
        for text in ["yes", "no", "on", "off", "y", "n", "tRUE"] {
            XCTAssertEqual(try yaml(text), .string(text), text)
        }
    }

    func testIntegers() throws {
        XCTAssertEqual(try yaml("0"), 0)
        XCTAssertEqual(try yaml("42"), 42)
        XCTAssertEqual(try yaml("-17"), -17)
        XCTAssertEqual(try yaml("+8"), 8)
        XCTAssertEqual(try yaml("0o17"), 15)
        XCTAssertEqual(try yaml("0x1F"), 31)
        XCTAssertEqual(try yaml("0xff"), 255)
        XCTAssertEqual(try yaml("007"), 7)
        XCTAssertEqual(try yaml("9223372036854775807"), .int(Int.max))
        XCTAssertEqual(try yaml("-9223372036854775808"), .int(Int.min))
        // Too large for Int: matches the float pattern instead.
        XCTAssertEqual(try yaml("9223372036854775808"), .double(9223372036854775808))
        XCTAssertEqual(try yaml("0x"), "0x")
        XCTAssertEqual(try yaml("0o8"), "0o8")
        XCTAssertEqual(try yaml("1_000"), "1_000")
    }

    func testFloats() throws {
        XCTAssertEqual(try yaml("1.5"), 1.5)
        XCTAssertEqual(try yaml("-2.25"), -2.25)
        XCTAssertEqual(try yaml(".5"), 0.5)
        XCTAssertEqual(try yaml("1."), 1.0)
        XCTAssertEqual(try yaml("2e3"), 2000.0)
        XCTAssertEqual(try yaml("6.02E+23"), 6.02e23)
        XCTAssertEqual(try yaml("1e-05"), 1e-05)
        XCTAssertEqual(try yaml(".inf"), .double(.infinity))
        XCTAssertEqual(try yaml("-.Inf"), .double(-.infinity))
        XCTAssertEqual(try yaml("+.INF"), .double(.infinity))
        guard case .double(let nan) = try yaml(".nan") else { return XCTFail("expected .nan") }
        XCTAssertTrue(nan.isNaN)
        XCTAssertEqual(try yaml(".NaN"), .double(.nan))
        for text in ["1.2.3", "e5", "1e", ".", "-.", "inf", "nan", "1,5"] {
            XCTAssertEqual(try yaml(text), .string(text), text)
        }
    }

    func testPlainStrings() throws {
        XCTAssertEqual(try yaml("hello world"), "hello world")
        XCTAssertEqual(try yaml("a:b"), "a:b")
        XCTAssertEqual(try yaml("a#b"), "a#b")
        XCTAssertEqual(try yaml("-x"), "-x")
        XCTAssertEqual(try yaml("?x"), "?x")
        XCTAssertEqual(try yaml(":x"), ":x")
        XCTAssertEqual(try yaml("http://example.com/a?b=c#frag"), "http://example.com/a?b=c#frag")
        XCTAssertEqual(try yaml("v: héllo wörld ✓"), ["v": "héllo wörld ✓"])
        XCTAssertEqual(try yaml("v: 😀 emoji"), ["v": "😀 emoji"])
        XCTAssertEqual(try yaml("v: trailing spaces   "), ["v": "trailing spaces"])
        XCTAssertEqual(try yaml("v: value # comment"), ["v": "value"])
    }

    func testQuotedScalarsAreAlwaysStrings() throws {
        XCTAssertEqual(try yaml("'123'"), "123")
        XCTAssertEqual(try yaml("\"true\""), "true")
        XCTAssertEqual(try yaml("\"null\""), "null")
        XCTAssertEqual(try yaml("''"), "")
        XCTAssertEqual(try yaml("\"\""), "")
        XCTAssertEqual(try yaml("v: |\n  42\n"), ["v": "42\n"])
    }

    func testCoreTags() throws {
        XCTAssertEqual(try yaml("!!str 123"), "123")
        XCTAssertEqual(try yaml("!!str"), "")
        XCTAssertEqual(try yaml("!!int \"42\""), 42)
        XCTAssertEqual(try yaml("!!float 3"), 3.0)
        XCTAssertEqual(try yaml("!!float '2.5'"), 2.5)
        XCTAssertEqual(try yaml("!!bool 'true'"), true)
        XCTAssertEqual(try yaml("!!null ''"), nil)
        XCTAssertEqual(try yaml("! 12"), "12")
        XCTAssertEqual(try yaml("!<tag:yaml.org,2002:str> 7"), "7")
    }

    func testInvalidCoreTagValues() {
        assertSyntaxError("!!int abc", contains: "!!int")
        XCTAssertThrowsError(try yaml("v: !!bool maybe"))
        XCTAssertThrowsError(try yaml("!!null x"))
    }

    func testLocalTagsArePreserved() throws {
        let node = try XCTUnwrap(YAML.parse("v: !point 1,2"))
        guard case .scalar(let s) = node["v"] else { return XCTFail("expected scalar") }
        XCTAssertEqual(s.tag, "!point")
        XCTAssertEqual(s.value, "1,2")
        XCTAssertEqual(try node.resolved(), ["v": "1,2"])
        let seq = try XCTUnwrap(YAML.parse("!!seq [1]"))
        guard case .sequence(_, let tag) = seq else { return XCTFail("expected sequence") }
        XCTAssertEqual(tag, YAMLTag.seq)
    }

    func testScalarStylesRecorded() throws {
        let node = try XCTUnwrap(YAML.parse("a: plain\nb: 'single'\nc: \"double\"\nd: |\n  lit\ne: >\n  fold\n"))
        func style(_ k: String) -> YAMLScalarStyle? {
            if case .scalar(let s) = node[k] { return s.style }
            return nil
        }
        XCTAssertEqual(style("a"), .plain)
        XCTAssertEqual(style("b"), .singleQuoted)
        XCTAssertEqual(style("c"), .doubleQuoted)
        XCTAssertEqual(style("d"), .literal)
        XCTAssertEqual(style("e"), .folded)
    }

    func testCRLFAndBOM() throws {
        XCTAssertEqual(try yaml("\u{FEFF}a: 1\r\nb: 2\r\n"), ["a": 1, "b": 2])
        XCTAssertEqual(try yaml("a: 1\rb: 2"), ["a": 1, "b": 2])
    }
}

final class QuotedScalarTests: XCTestCase {
    func testDoubleQuotedEscapes() throws {
        let text = "\"\\0\\a\\b\\t\\\t\\n\\v\\f\\r\\e\\ \\\"\\/\\\\\\N\\_\\L\\P\""
        let expected = "\0\u{07}\u{08}\t\t\n\u{0B}\u{0C}\r\u{1B} \"/\\\u{85}\u{A0}\u{2028}\u{2029}"
        XCTAssertEqual(try yaml(text), .string(expected))
    }

    func testHexAndUnicodeEscapes() throws {
        XCTAssertEqual(try yaml(#""\x41\x7a""#), "Az")
        XCTAssertEqual(try yaml(#""☺ é""#), "☺ é")
        XCTAssertEqual(try yaml(#""\U0001F600""#), "😀")
    }

    func testInvalidEscapes() {
        assertSyntaxError(#"v: "\q""#, line: 1, column: 5, contains: "invalid escape")
        assertSyntaxError(#""\xZZ""#, contains: "\\x")
        assertSyntaxError(#""\u12""#, contains: "\\u")
        assertSyntaxError(#""\UFFFFFFFF""#, contains: "\\U")
    }

    func testDoubleQuotedFolding() throws {
        XCTAssertEqual(try yaml("\"a\n  b\""), "a b")
        XCTAssertEqual(try yaml("\"a   \n   b\""), "a b")
        XCTAssertEqual(try yaml("\"a\n\n  b\""), "a\nb")
        XCTAssertEqual(try yaml("\"a\n\n\n  b\""), "a\n\nb")
        XCTAssertEqual(try yaml("\"a\\\n   b\""), "ab")
        XCTAssertEqual(try yaml("\"keep \\\n  space\""), "keep space")
        XCTAssertEqual(try yaml("\"a\\t\n b\""), "a\t b")
        XCTAssertEqual(try yaml("v: \"one\n  two\n  three\"\nw: 1"), ["v": "one two three", "w": 1])
    }

    func testSingleQuoted() throws {
        XCTAssertEqual(try yaml("'it''s'"), "it's")
        XCTAssertEqual(try yaml("''''"), "'")
        XCTAssertEqual(try yaml(#"'no \n escapes'"#), #"no \n escapes"#)
        XCTAssertEqual(try yaml("'a\n  b'"), "a b")
        XCTAssertEqual(try yaml("'a\n\n  b'"), "a\nb")
        XCTAssertEqual(try yaml("'# not a comment'"), "# not a comment")
        XCTAssertEqual(try yaml("' padded '"), " padded ")
    }

    func testUnterminatedQuotes() {
        assertSyntaxError("v: \"open", line: 1, column: 4, contains: "unterminated double-quoted")
        assertSyntaxError("v: 'open\nmore", line: 1, column: 4, contains: "unterminated single-quoted")
    }

    func testDocumentMarkerInsideQuotes() {
        assertSyntaxError("\"a\n---\nb\"", contains: "document marker")
    }

    func testQuotedKeys() throws {
        XCTAssertEqual(try yaml("\"a b\": 1\n'c: d': 2\n\"\": 3"), ["a b": 1, "c: d": 2, "": 3])
        XCTAssertEqual(try yaml("\"123\": x"), ["123": "x"])
        XCTAssertEqual(try yaml("123: x"), [123: "x"])
    }
}

final class PlainMultilineTests: XCTestCase {
    func testTopLevelContinuation() throws {
        XCTAssertEqual(try yaml("one\ntwo\n  three"), "one two three")
        XCTAssertEqual(try yaml("one\n\ntwo"), "one\ntwo")
    }

    func testValueContinuation() throws {
        XCTAssertEqual(try yaml("key: first\n  second\n  third\nnext: 1"), ["key": "first second third", "next": 1])
        XCTAssertEqual(try yaml("key: first\n\n  second\n"), ["key": "first\nsecond"])
        XCTAssertEqual(try yaml("- a\n  b\n- c"), ["a b", "c"])
    }

    func testCommentEndsPlainScalar() throws {
        XCTAssertEqual(try yaml("key: value # note\n  # indented comment\nother: 2"), ["key": "value", "other": 2])
    }

    func testColonInsideValueIsAnError() {
        assertSyntaxError("a: b: c", line: 1, column: 4)
    }

    func testContinuationMayLookLikeSequenceEntry() throws {
        XCTAssertEqual(try yaml("key: a\n  - b"), ["key": "a - b"])
    }
}
