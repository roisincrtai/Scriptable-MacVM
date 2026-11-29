import Foundation

// MacVMYAML — a self-contained YAML 1.2 implementation: parser, emitter,
// core-schema resolution and Codable support.  See YAML.swift for the entry
// points.

/// How a scalar was (or should be) written.
public enum YAMLScalarStyle: Equatable, Sendable {
    /// Unquoted.  Resolved with the core schema (null/bool/int/float/string).
    case plain
    case singleQuoted
    case doubleQuoted
    /// `|` block scalar.
    case literal
    /// `>` block scalar.
    case folded
    /// Emitter's choice — used for strings produced by the encoder; always a string.
    case any
}

public struct YAMLScalar: Equatable, Sendable {
    public var value: String
    public var style: YAMLScalarStyle
    /// Resolved tag, e.g. "tag:yaml.org,2002:str", "!local", or nil (none).
    public var tag: String?

    public init(_ value: String, style: YAMLScalarStyle = .plain, tag: String? = nil) {
        self.value = value
        self.style = style
        self.tag = tag
    }
}

/// A parsed (or to-be-emitted) YAML node.  Aliases are resolved while
/// parsing, so a node that was referenced twice appears twice.
public indirect enum YAMLNode: Equatable, Sendable {
    case scalar(YAMLScalar)
    case sequence([YAMLNode], tag: String? = nil)
    case mapping([YAMLPair], tag: String? = nil)

    public static func string(_ s: String) -> YAMLNode { .scalar(YAMLScalar(s, style: .any)) }
    public static func plain(_ s: String) -> YAMLNode { .scalar(YAMLScalar(s, style: .plain)) }
    public static var null: YAMLNode { .scalar(YAMLScalar("null", style: .plain)) }

    /// The scalar's text, if this is a scalar.
    public var scalarValue: String? {
        if case .scalar(let s) = self { return s.value }
        return nil
    }

    /// Value for `key` (compared as resolved strings) in a mapping.
    public subscript(key: String) -> YAMLNode? {
        guard case .mapping(let pairs, _) = self else { return nil }
        return pairs.first { $0.key.keyString == key }?.value
    }

    public subscript(index: Int) -> YAMLNode? {
        guard case .sequence(let items, _) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }

    /// A scalar key's text (nil for collection keys).
    var keyString: String? {
        if case .scalar(let s) = self { return s.value }
        return nil
    }
}

public struct YAMLPair: Equatable, Sendable {
    public var key: YAMLNode
    public var value: YAMLNode

    public init(_ key: YAMLNode, _ value: YAMLNode) {
        self.key = key
        self.value = value
    }
}

/// A node resolved with the YAML 1.2 core schema.
public indirect enum YAMLValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([YAMLValue])
    case mapping([YAMLValuePair])

    public subscript(key: String) -> YAMLValue? {
        guard case .mapping(let pairs) = self else { return nil }
        return pairs.first { $0.key == .string(key) }?.value
    }

    public subscript(index: Int) -> YAMLValue? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }

    public static func == (a: YAMLValue, b: YAMLValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.int(let x), .int(let y)): return x == y
        case (.double(let x), .double(let y)): return x == y || (x.isNaN && y.isNaN)
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.mapping(let x), .mapping(let y)): return x == y
        default: return false
        }
    }

    public func hash(into h: inout Hasher) {
        switch self {
        case .null: h.combine(0)
        case .bool(let b): h.combine(1); h.combine(b)
        case .int(let i): h.combine(2); h.combine(i)
        case .double(let d): h.combine(3); h.combine(d.isNaN ? Double.nan.bitPattern : d.bitPattern)
        case .string(let s): h.combine(4); h.combine(s)
        case .array(let a): h.combine(5); h.combine(a)
        case .mapping(let m): h.combine(6); h.combine(m)
        }
    }
}

public struct YAMLValuePair: Hashable, Sendable {
    public var key: YAMLValue
    public var value: YAMLValue

    public init(_ key: YAMLValue, _ value: YAMLValue) {
        self.key = key
        self.value = value
    }
}

public enum YAMLTag {
    public static let prefix = "tag:yaml.org,2002:"
    public static let str = prefix + "str"
    public static let int = prefix + "int"
    public static let float = prefix + "float"
    public static let bool = prefix + "bool"
    public static let null = prefix + "null"
    public static let binary = prefix + "binary"
    public static let seq = prefix + "seq"
    public static let map = prefix + "map"
}

// MARK: - Core schema

enum CoreSchema {
    static func isNull(_ s: String) -> Bool {
        s.isEmpty || s == "~" || s == "null" || s == "Null" || s == "NULL"
    }

    static func bool(_ s: String) -> Bool? {
        switch s {
        case "true", "True", "TRUE": return true
        case "false", "False", "FALSE": return false
        default: return nil
        }
    }

    static func int(_ s: String) -> Int? {
        var body = Substring(s)
        var negative = false
        if body.hasPrefix("0o") { return Int(body.dropFirst(2), radix: 8) }
        if body.hasPrefix("0x") { return Int(body.dropFirst(2), radix: 16) }
        if body.first == "-" || body.first == "+" {
            negative = body.first == "-"
            body = body.dropFirst()
        }
        guard !body.isEmpty, body.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let magnitude = UInt64(body) else { return nil }
        if negative {
            guard magnitude <= UInt64(Int.max) + 1 else { return nil }
            return magnitude == UInt64(Int.max) + 1 ? Int.min : -Int(magnitude)
        }
        return magnitude <= UInt64(Int.max) ? Int(magnitude) : nil
    }

    static func double(_ s: String) -> Double? {
        switch s {
        case ".inf", ".Inf", ".INF", "+.inf", "+.Inf", "+.INF": return .infinity
        case "-.inf", "-.Inf", "-.INF": return -.infinity
        case ".nan", ".NaN", ".NAN": return .nan
        default: break
        }
        // [-+]? ( \. [0-9]+ | [0-9]+ ( \. [0-9]* )? ) ( [eE] [-+]? [0-9]+ )?
        let chars = Array(s.utf8)
        var i = 0
        func digits() -> Int {
            let start = i
            while i < chars.count, chars[i] >= 48, chars[i] <= 57 { i += 1 }
            return i - start
        }
        if i < chars.count, chars[i] == 43 || chars[i] == 45 { i += 1 }
        if i < chars.count, chars[i] == 46 {
            i += 1
            guard digits() > 0 else { return nil }
        } else {
            guard digits() > 0 else { return nil }
            if i < chars.count, chars[i] == 46 { i += 1; _ = digits() }
        }
        if i < chars.count, chars[i] == 101 || chars[i] == 69 {
            i += 1
            if i < chars.count, chars[i] == 43 || chars[i] == 45 { i += 1 }
            guard digits() > 0 else { return nil }
        }
        guard i == chars.count else { return nil }
        return Double(s)
    }

    /// Would `s`, written plain, resolve to something other than a string?
    static func plainIsNotString(_ s: String) -> Bool {
        isNull(s) || bool(s) != nil || int(s) != nil || double(s) != nil
    }
}

extension YAMLScalar {
    /// Core-schema resolution, honouring explicit tags.
    public func resolved() throws -> YAMLValue {
        if let tag {
            switch tag {
            case YAMLTag.str, "!": return .string(value)
            case YAMLTag.null:
                guard CoreSchema.isNull(value) else { throw YAMLError.resolution("\"\(value)\" is not a valid !!null") }
                return .null
            case YAMLTag.bool:
                guard let b = CoreSchema.bool(value) else { throw YAMLError.resolution("\"\(value)\" is not a valid !!bool") }
                return .bool(b)
            case YAMLTag.int:
                guard let n = CoreSchema.int(value) else { throw YAMLError.resolution("\"\(value)\" is not a valid !!int") }
                return .int(n)
            case YAMLTag.float:
                if let d = CoreSchema.double(value) { return .double(d) }
                if let n = CoreSchema.int(value) { return .double(Double(n)) }
                throw YAMLError.resolution("\"\(value)\" is not a valid !!float")
            default:
                return .string(value)               // binary, timestamp, local tags: text
            }
        }
        guard style == .plain else { return .string(value) }
        if CoreSchema.isNull(value) { return .null }
        if let b = CoreSchema.bool(value) { return .bool(b) }
        if let n = CoreSchema.int(value) { return .int(n) }
        if let d = CoreSchema.double(value) { return .double(d) }
        return .string(value)
    }
}

extension YAMLNode {
    /// Resolves the whole tree with the core schema.
    public func resolved() throws -> YAMLValue {
        switch self {
        case .scalar(let s): return try s.resolved()
        case .sequence(let items, _): return .array(try items.map { try $0.resolved() })
        case .mapping(let pairs, _):
            return .mapping(try pairs.map { YAMLValuePair(try $0.key.resolved(), try $0.value.resolved()) })
        }
    }
}

extension YAMLValue {
    /// The equivalent node (for emitting).
    public var node: YAMLNode {
        switch self {
        case .null: return .null
        case .bool(let b): return .plain(b ? "true" : "false")
        case .int(let i): return .plain(String(i))
        case .double(let d): return .plain(YAMLValue.format(d))
        case .string(let s): return .string(s)
        case .array(let a): return .sequence(a.map(\.node))
        case .mapping(let m): return .mapping(m.map { YAMLPair($0.key.node, $0.value.node) })
        }
    }

    static func format(_ d: Double) -> String {
        if d.isNaN { return ".nan" }
        if d.isInfinite { return d < 0 ? "-.inf" : ".inf" }
        let text = "\(d)"
        // Always re-parses as a float: Swift prints 1.0, 1e-05, 1e+16.
        return text
    }
}
