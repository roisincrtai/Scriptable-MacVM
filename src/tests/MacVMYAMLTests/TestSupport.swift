import XCTest
@testable import MacVMYAML

// Literal conveniences so expectations read like YAML.
extension YAMLValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(arrayLiteral elements: YAMLValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (YAMLValue, YAMLValue)...) {
        self = .mapping(elements.map { YAMLValuePair($0.0, $0.1) })
    }
    public init(nilLiteral: ()) { self = .null }
}

func yaml(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> YAMLValue {
    try YAML.load(text)
}

/// Asserts that parsing fails with a syntax error at the given position.
func assertSyntaxError(_ text: String, line: Int? = nil, column: Int? = nil, contains: String? = nil,
                       file: StaticString = #filePath, testLine: UInt = #line) {
    do {
        _ = try YAML.parseAll(text)
        XCTFail("expected a syntax error for:\n\(text)", file: file, line: testLine)
    } catch let YAMLError.syntax(message, l, c) {
        if let line { XCTAssertEqual(l, line, "line for \(message)", file: file, line: testLine) }
        if let column { XCTAssertEqual(c, column, "column for \(message)", file: file, line: testLine) }
        if let contains {
            XCTAssertTrue(message.contains(contains), "\"\(message)\" should mention \"\(contains)\"", file: file, line: testLine)
        }
    } catch {
        XCTFail("unexpected error \(error)", file: file, line: testLine)
    }
}

/// emit → parse → resolve must give back the same value.
func assertRoundTrip(_ value: YAMLValue, file: StaticString = #filePath, line: UInt = #line) {
    let text = YAML.emit(value)
    do {
        let back = try YAML.load(text)
        XCTAssertEqual(back, value, "round trip changed the value; emitted:\n\(text)", file: file, line: line)
    } catch {
        XCTFail("emitted YAML does not parse (\(error)):\n\(text)", file: file, line: line)
    }
}
