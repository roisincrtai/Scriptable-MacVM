import Foundation

/// Entry points.
///
///     let node = try YAML.parse(text)            // first document (nil if empty)
///     let docs = try YAML.parseAll(text)         // every document
///     let value = try YAML.load(text)            // resolved with the core schema
///     let text = YAML.emit(node)
///     let config = try YAMLDecoder().decode(Config.self, from: text)
///     let out = try YAMLEncoder().encode(config)
public enum YAML {
    /// Parses a single-document stream.  Returns nil for an empty stream;
    /// throws if there is more than one document.
    public static func parse(_ text: String) throws -> YAMLNode? {
        let docs = try parseAll(text)
        guard docs.count <= 1 else {
            throw YAMLError.syntax("expected one document, found \(docs.count)", line: 1, column: 1)
        }
        return docs.first
    }

    public static func parseAll(_ text: String) throws -> [YAMLNode] {
        try YAMLParser(text).parseStream()
    }

    /// Parses and resolves a single document (empty stream → `.null`).
    public static func load(_ text: String) throws -> YAMLValue {
        try parse(text)?.resolved() ?? .null
    }

    public static func emit(_ node: YAMLNode, indent: Int = 2) -> String {
        YAMLEmitter(indent: indent).emit(node)
    }

    public static func emit(_ value: YAMLValue, indent: Int = 2) -> String {
        YAMLEmitter(indent: indent).emit(value.node)
    }
}
