import Foundation

// MARK: - Encoder

/// Encodes `Encodable` values as YAML.  Keys keep their encoding order
/// (struct property order), nil optionals are omitted, Dates are ISO 8601
/// (or seconds), Data is base64, URLs are strings.
public final class YAMLEncoder {
    public enum DateStrategy { case iso8601, secondsSince1970, deferredToDate }
    public enum DataStrategy { case base64, deferredToData }

    public var dateEncodingStrategy: DateStrategy = .iso8601
    public var dataEncodingStrategy: DataStrategy = .base64
    public var indent = 2
    /// Comment lines written before the document (without "# ").
    public var headerComment: String?
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> String {
        let node = try encodeToNode(value)
        var text = YAMLEmitter(indent: indent).emit(node)
        if let headerComment {
            let comment = headerComment.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.isEmpty ? "#" : "# \($0)" }.joined(separator: "\n")
            text = comment + "\n" + text
        }
        return text
    }

    public func encodeToNode<T: Encodable>(_ value: T) throws -> YAMLNode {
        let enc = _YAMLEncoder(options: self, codingPath: [])
        try enc.encodeValue(value)
        return enc.box.node()
    }
}

/// Mutable tree built while encoding.
final class _Box {
    enum Kind {
        case empty
        case scalar(YAMLScalar)
        case sequence([_Box])
        case mapping([(String, _Box)])
    }
    var kind: Kind = .empty

    func node() -> YAMLNode {
        switch kind {
        case .empty: return .mapping([])
        case .scalar(let s): return .scalar(s)
        case .sequence(let items): return .sequence(items.map { $0.node() })
        case .mapping(let pairs): return .mapping(pairs.map { YAMLPair(.string($0.0), $0.1.node()) })
        }
    }

    func child(forKey key: String) -> _Box {
        var pairs: [(String, _Box)]
        if case .mapping(let p) = kind { pairs = p } else { pairs = [] }
        if let existing = pairs.first(where: { $0.0 == key }) { return existing.1 }
        let box = _Box()
        pairs.append((key, box))
        kind = .mapping(pairs)
        return box
    }

    func appendChild() -> _Box {
        var items: [_Box]
        if case .sequence(let s) = kind { items = s } else { items = [] }
        let box = _Box()
        items.append(box)
        kind = .sequence(items)
        return box
    }

    func ensureMapping() {
        if case .mapping = kind { return }
        kind = .mapping([])
    }

    func ensureSequence() {
        if case .sequence = kind { return }
        kind = .sequence([])
    }

    var count: Int {
        switch kind {
        case .sequence(let s): return s.count
        case .mapping(let m): return m.count
        default: return 0
        }
    }
}

struct _YAMLKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init(intValue: Int) { stringValue = "\(intValue)"; self.intValue = intValue }
    init(index: Int) { stringValue = "Index \(index)"; intValue = index }
    static let `super` = _YAMLKey(stringValue: "super")
}

final class _YAMLEncoder: Encoder {
    let options: YAMLEncoder
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { options.userInfo }
    let box: _Box

    init(options: YAMLEncoder, codingPath: [CodingKey], box: _Box = _Box()) {
        self.options = options
        self.codingPath = codingPath
        self.box = box
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        box.ensureMapping()
        return KeyedEncodingContainer(_KeyedEncoding<Key>(encoder: self, box: box, codingPath: codingPath))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        box.ensureSequence()
        return _UnkeyedEncoding(encoder: self, box: box, codingPath: codingPath)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        _SingleEncoding(encoder: self, box: box, codingPath: codingPath)
    }

    /// Encodes with special handling for Date / Data / URL / Decimal.
    func encodeValue<T: Encodable>(_ value: T, into target: _Box? = nil, path: [CodingKey]? = nil) throws {
        let box = target ?? self.box
        let path = path ?? codingPath
        switch value {
        case let date as Date:
            switch options.dateEncodingStrategy {
            case .iso8601:
                box.kind = .scalar(YAMLScalar(_YAMLEncoder.iso8601.string(from: date), style: .any))
                return
            case .secondsSince1970:
                box.kind = .scalar(YAMLScalar(YAMLValue.format(date.timeIntervalSince1970), style: .plain))
                return
            case .deferredToDate:
                break
            }
        case let data as Data:
            if options.dataEncodingStrategy == .base64 {
                box.kind = .scalar(YAMLScalar(data.base64EncodedString(), style: .any))
                return
            }
        case let url as URL:
            box.kind = .scalar(YAMLScalar(url.absoluteString, style: .any))
            return
        case let decimal as Decimal:
            box.kind = .scalar(YAMLScalar("\(decimal)", style: .plain))
            return
        default:
            break
        }
        let sub = _YAMLEncoder(options: options, codingPath: path, box: box)
        try value.encode(to: sub)
    }

    static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

struct _KeyedEncoding<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: _YAMLEncoder
    let box: _Box
    var codingPath: [CodingKey]

    private func child(_ key: Key) -> _Box { box.child(forKey: key.stringValue) }
    private func plain(_ text: String, _ key: Key) { child(key).kind = .scalar(YAMLScalar(text, style: .plain)) }

    mutating func encodeNil(forKey key: Key) throws { plain("null", key) }
    mutating func encode(_ v: Bool, forKey key: Key) throws { plain(v ? "true" : "false", key) }
    mutating func encode(_ v: String, forKey key: Key) throws { child(key).kind = .scalar(YAMLScalar(v, style: .any)) }
    mutating func encode(_ v: Double, forKey key: Key) throws { plain(YAMLValue.format(v), key) }
    mutating func encode(_ v: Float, forKey key: Key) throws { plain(YAMLValue.format(Double(v)), key) }
    mutating func encode(_ v: Int, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: Int8, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: Int16, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: Int32, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: Int64, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: UInt, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: UInt8, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: UInt16, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: UInt32, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode(_ v: UInt64, forKey key: Key) throws { plain(String(v), key) }
    mutating func encode<T: Encodable>(_ v: T, forKey key: Key) throws {
        try encoder.encodeValue(v, into: child(key), path: codingPath + [key])
    }
    mutating func nestedContainer<NK: CodingKey>(keyedBy type: NK.Type, forKey key: Key) -> KeyedEncodingContainer<NK> {
        let c = child(key)
        c.ensureMapping()
        return KeyedEncodingContainer(_KeyedEncoding<NK>(encoder: encoder, box: c, codingPath: codingPath + [key]))
    }
    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let c = child(key)
        c.ensureSequence()
        return _UnkeyedEncoding(encoder: encoder, box: c, codingPath: codingPath + [key])
    }
    mutating func superEncoder() -> Encoder {
        _YAMLEncoder(options: encoder.options, codingPath: codingPath + [_YAMLKey.super], box: box.child(forKey: "super"))
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        _YAMLEncoder(options: encoder.options, codingPath: codingPath + [key], box: child(key))
    }
}

struct _UnkeyedEncoding: UnkeyedEncodingContainer {
    let encoder: _YAMLEncoder
    let box: _Box
    var codingPath: [CodingKey]
    var count: Int { box.count }

    private func plain(_ text: String) { box.appendChild().kind = .scalar(YAMLScalar(text, style: .plain)) }

    mutating func encodeNil() throws { plain("null") }
    mutating func encode(_ v: Bool) throws { plain(v ? "true" : "false") }
    mutating func encode(_ v: String) throws { box.appendChild().kind = .scalar(YAMLScalar(v, style: .any)) }
    mutating func encode(_ v: Double) throws { plain(YAMLValue.format(v)) }
    mutating func encode(_ v: Float) throws { plain(YAMLValue.format(Double(v))) }
    mutating func encode(_ v: Int) throws { plain(String(v)) }
    mutating func encode(_ v: Int8) throws { plain(String(v)) }
    mutating func encode(_ v: Int16) throws { plain(String(v)) }
    mutating func encode(_ v: Int32) throws { plain(String(v)) }
    mutating func encode(_ v: Int64) throws { plain(String(v)) }
    mutating func encode(_ v: UInt) throws { plain(String(v)) }
    mutating func encode(_ v: UInt8) throws { plain(String(v)) }
    mutating func encode(_ v: UInt16) throws { plain(String(v)) }
    mutating func encode(_ v: UInt32) throws { plain(String(v)) }
    mutating func encode(_ v: UInt64) throws { plain(String(v)) }
    mutating func encode<T: Encodable>(_ v: T) throws {
        let index = count
        try encoder.encodeValue(v, into: box.appendChild(), path: codingPath + [_YAMLKey(index: index)])
    }
    mutating func nestedContainer<NK: CodingKey>(keyedBy type: NK.Type) -> KeyedEncodingContainer<NK> {
        let index = count
        let c = box.appendChild()
        c.ensureMapping()
        return KeyedEncodingContainer(_KeyedEncoding<NK>(encoder: encoder, box: c, codingPath: codingPath + [_YAMLKey(index: index)]))
    }
    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let index = count
        let c = box.appendChild()
        c.ensureSequence()
        return _UnkeyedEncoding(encoder: encoder, box: c, codingPath: codingPath + [_YAMLKey(index: index)])
    }
    mutating func superEncoder() -> Encoder {
        let index = count
        return _YAMLEncoder(options: encoder.options, codingPath: codingPath + [_YAMLKey(index: index)], box: box.appendChild())
    }
}

struct _SingleEncoding: SingleValueEncodingContainer {
    let encoder: _YAMLEncoder
    let box: _Box
    var codingPath: [CodingKey]

    private func plain(_ text: String) { box.kind = .scalar(YAMLScalar(text, style: .plain)) }

    mutating func encodeNil() throws { plain("null") }
    mutating func encode(_ v: Bool) throws { plain(v ? "true" : "false") }
    mutating func encode(_ v: String) throws { box.kind = .scalar(YAMLScalar(v, style: .any)) }
    mutating func encode(_ v: Double) throws { plain(YAMLValue.format(v)) }
    mutating func encode(_ v: Float) throws { plain(YAMLValue.format(Double(v))) }
    mutating func encode(_ v: Int) throws { plain(String(v)) }
    mutating func encode(_ v: Int8) throws { plain(String(v)) }
    mutating func encode(_ v: Int16) throws { plain(String(v)) }
    mutating func encode(_ v: Int32) throws { plain(String(v)) }
    mutating func encode(_ v: Int64) throws { plain(String(v)) }
    mutating func encode(_ v: UInt) throws { plain(String(v)) }
    mutating func encode(_ v: UInt8) throws { plain(String(v)) }
    mutating func encode(_ v: UInt16) throws { plain(String(v)) }
    mutating func encode(_ v: UInt32) throws { plain(String(v)) }
    mutating func encode(_ v: UInt64) throws { plain(String(v)) }
    mutating func encode<T: Encodable>(_ v: T) throws {
        try encoder.encodeValue(v, into: box, path: codingPath)
    }
}

// MARK: - Decoder

/// Decodes `Decodable` values from YAML (first document).
public final class YAMLDecoder {
    public enum DateStrategy { case iso8601, secondsSince1970, deferredToDate }
    public enum DataStrategy { case base64, deferredToData }

    public var dateDecodingStrategy: DateStrategy = .iso8601
    public var dataDecodingStrategy: DataStrategy = .base64
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        let node = try YAML.parse(text) ?? .null
        return try decode(type, from: node)
    }

    public func decode<T: Decodable>(_ type: T.Type, from node: YAMLNode) throws -> T {
        let dec = _YAMLDecoder(node: node, options: self, codingPath: [])
        return try dec.decodeValue(type)
    }
}

final class _YAMLDecoder: Decoder {
    let node: YAMLNode
    let options: YAMLDecoder
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { options.userInfo }

    init(node: YAMLNode, options: YAMLDecoder, codingPath: [CodingKey]) {
        self.node = node
        self.options = options
        self.codingPath = codingPath
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        switch node {
        case .mapping(let pairs, _):
            return KeyedDecodingContainer(try _KeyedDecoding<Key>(decoder: self, pairs: pairs, codingPath: codingPath))
        case .scalar(let s) where s.style == .plain && CoreSchema.isNull(s.value):
            return KeyedDecodingContainer(try _KeyedDecoding<Key>(decoder: self, pairs: [], codingPath: codingPath))
        default:
            throw DecodingError.typeMismatch([String: Any].self, .init(codingPath: codingPath,
                debugDescription: "expected a mapping, found \(node.kindName)"))
        }
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        switch node {
        case .sequence(let items, _):
            return _UnkeyedDecoding(decoder: self, items: items, codingPath: codingPath)
        case .scalar(let s) where s.style == .plain && CoreSchema.isNull(s.value):
            return _UnkeyedDecoding(decoder: self, items: [], codingPath: codingPath)
        default:
            throw DecodingError.typeMismatch([Any].self, .init(codingPath: codingPath,
                debugDescription: "expected a sequence, found \(node.kindName)"))
        }
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        _SingleDecoding(decoder: self, codingPath: codingPath)
    }

    func child(_ node: YAMLNode, key: CodingKey) -> _YAMLDecoder {
        _YAMLDecoder(node: node, options: options, codingPath: codingPath + [key])
    }

    // Primitive extraction from a scalar node.

    func scalar<T>(_ type: T.Type) throws -> YAMLScalar {
        guard case .scalar(let s) = node else {
            throw DecodingError.typeMismatch(type, .init(codingPath: codingPath,
                debugDescription: "expected a scalar, found \(node.kindName)"))
        }
        return s
    }

    var isNull: Bool {
        if case .scalar(let s) = node, s.tag == nil || s.tag == YAMLTag.null {
            return (s.style == .plain && CoreSchema.isNull(s.value)) || s.tag == YAMLTag.null
        }
        return false
    }

    func resolvedScalar<T>(_ type: T.Type) throws -> YAMLValue {
        let s = try scalar(type)
        do { return try s.resolved() } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "\(error)", underlyingError: error))
        }
    }

    func decodeBool() throws -> Bool {
        guard case .bool(let b) = try resolvedScalar(Bool.self) else {
            throw mismatch(Bool.self)
        }
        return b
    }

    func decodeString() throws -> String {
        let s = try scalar(String.self)
        if s.tag == YAMLTag.null || (s.style == .plain && CoreSchema.isNull(s.value) && s.tag == nil) {
            throw DecodingError.valueNotFound(String.self, .init(codingPath: codingPath,
                debugDescription: "expected a string, found null"))
        }
        return s.value                               // any scalar's text is a valid string
    }

    func decodeInteger<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let raw = try scalar(type)
        if raw.tag == nil || raw.tag == YAMLTag.int, raw.style == .plain || raw.tag == YAMLTag.int,
           let exact = T(raw.value) {
            return exact                             // also covers values beyond Int's range
        }
        switch try resolvedScalar(type) {
        case .int(let n):
            guard let v = T(exactly: n) else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath,
                    debugDescription: "\(n) does not fit in \(T.self)"))
            }
            return v
        case .double(let d):
            guard d.rounded() == d, let v = T(exactly: d) else { throw mismatch(type) }
            return v
        case .string(let s):
            // Large unsigned values beyond Int.max.
            if let v = T(s) { return v }
            throw mismatch(type)
        default:
            throw mismatch(type)
        }
    }

    func decodeDouble() throws -> Double {
        switch try resolvedScalar(Double.self) {
        case .double(let d): return d
        case .int(let n): return Double(n)
        default: throw mismatch(Double.self)
        }
    }

    func mismatch<T>(_ type: T.Type) -> DecodingError {
        let text = node.scalarValue.map { "\"\($0)\"" } ?? node.kindName
        return DecodingError.typeMismatch(type, .init(codingPath: codingPath,
            debugDescription: "expected \(type), found \(text)"))
    }

    func decodeValue<T: Decodable>(_ type: T.Type) throws -> T {
        if type == Date.self {
            switch options.dateDecodingStrategy {
            case .iso8601:
                let text = try decodeString()
                if let d = _YAMLEncoder.iso8601.date(from: text) ?? ISO8601DateFormatter().date(from: text) {
                    return d as! T
                }
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath,
                    debugDescription: "\"\(text)\" is not an ISO 8601 date"))
            case .secondsSince1970:
                return Date(timeIntervalSince1970: try decodeDouble()) as! T
            case .deferredToDate:
                break
            }
        }
        if type == Data.self, options.dataDecodingStrategy == .base64 {
            let text = try decodeString().filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "invalid base64"))
            }
            return data as! T
        }
        if type == URL.self {
            let text = try decodeString()
            guard let url = URL(string: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "invalid URL \"\(text)\""))
            }
            return url as! T
        }
        if type == Decimal.self {
            let text = try scalar(Decimal.self).value
            guard let d = Decimal(string: text) else { throw mismatch(Decimal.self) }
            return d as! T
        }
        return try T(from: self)
    }
}

extension YAMLNode {
    var kindName: String {
        switch self {
        case .scalar: return "a scalar"
        case .sequence: return "a sequence"
        case .mapping: return "a mapping"
        }
    }
}

struct _KeyedDecoding<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoder: _YAMLDecoder
    let values: [String: YAMLNode]
    let order: [String]
    var codingPath: [CodingKey]

    init(decoder: _YAMLDecoder, pairs: [YAMLPair], codingPath: [CodingKey]) throws {
        self.decoder = decoder
        self.codingPath = codingPath
        var values: [String: YAMLNode] = [:]
        var order: [String] = []
        for pair in pairs {
            guard case .scalar(let k) = pair.key else {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath,
                    debugDescription: "mapping keys must be scalars to decode"))
            }
            values[k.value] = pair.value
            order.append(k.value)
        }
        self.values = values
        self.order = order
    }

    var allKeys: [Key] { order.compactMap { Key(stringValue: $0) } }
    func contains(_ key: Key) -> Bool { values[key.stringValue] != nil }

    private func node(_ key: Key) throws -> _YAMLDecoder {
        guard let n = values[key.stringValue] else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath,
                debugDescription: "no value for key \"\(key.stringValue)\""))
        }
        return decoder.child(n, key: key)
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let n = values[key.stringValue] else { return true }
        return decoder.child(n, key: key).isNull
    }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try node(key).decodeBool() }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try node(key).decodeString() }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try node(key).decodeDouble() }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { Float(try node(key).decodeDouble()) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try node(key).decodeInteger(type) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try node(key).decodeInteger(type) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try node(key).decodeInteger(type) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try node(key).decodeInteger(type) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try node(key).decodeInteger(type) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try node(key).decodeInteger(type) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try node(key).decodeInteger(type) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try node(key).decodeInteger(type) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try node(key).decodeInteger(type) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try node(key).decodeInteger(type) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let child = try node(key)
        if child.isNull && !(T.self is ExpressibleByNilLiteral.Type) {
            throw DecodingError.valueNotFound(type, .init(codingPath: codingPath + [key],
                debugDescription: "expected \(type), found null"))
        }
        return try child.decodeValue(type)
    }
    func nestedContainer<NK: CodingKey>(keyedBy type: NK.Type, forKey key: Key) throws -> KeyedDecodingContainer<NK> {
        try node(key).container(keyedBy: type)
    }
    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try node(key).unkeyedContainer()
    }
    func superDecoder() throws -> Decoder {
        decoder.child(values["super"] ?? .null, key: _YAMLKey.super)
    }
    func superDecoder(forKey key: Key) throws -> Decoder {
        decoder.child(values[key.stringValue] ?? .null, key: key)
    }
}

struct _UnkeyedDecoding: UnkeyedDecodingContainer {
    let decoder: _YAMLDecoder
    let items: [YAMLNode]
    var codingPath: [CodingKey]
    var currentIndex = 0
    var count: Int? { items.count }
    var isAtEnd: Bool { currentIndex >= items.count }

    init(decoder: _YAMLDecoder, items: [YAMLNode], codingPath: [CodingKey]) {
        self.decoder = decoder
        self.items = items
        self.codingPath = codingPath
    }

    private mutating func next<T>(_ type: T.Type) throws -> _YAMLDecoder {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(type, .init(codingPath: codingPath + [_YAMLKey(index: currentIndex)],
                debugDescription: "unkeyed container is at end"))
        }
        let d = decoder.child(items[currentIndex], key: _YAMLKey(index: currentIndex))
        currentIndex += 1
        return d
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { return false }
        if decoder.child(items[currentIndex], key: _YAMLKey(index: currentIndex)).isNull {
            currentIndex += 1
            return true
        }
        return false
    }
    mutating func decode(_ type: Bool.Type) throws -> Bool { try next(type).decodeBool() }
    mutating func decode(_ type: String.Type) throws -> String { try next(type).decodeString() }
    mutating func decode(_ type: Double.Type) throws -> Double { try next(type).decodeDouble() }
    mutating func decode(_ type: Float.Type) throws -> Float { Float(try next(type).decodeDouble()) }
    mutating func decode(_ type: Int.Type) throws -> Int { try next(type).decodeInteger(type) }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try next(type).decodeInteger(type) }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try next(type).decodeInteger(type) }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next(type).decodeInteger(type) }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next(type).decodeValue(type) }
    mutating func nestedContainer<NK: CodingKey>(keyedBy type: NK.Type) throws -> KeyedDecodingContainer<NK> {
        try next([String: Any].self).container(keyedBy: type)
    }
    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try next([Any].self).unkeyedContainer()
    }
    mutating func superDecoder() throws -> Decoder {
        try next(Any.self)
    }
}

struct _SingleDecoding: SingleValueDecodingContainer {
    let decoder: _YAMLDecoder
    var codingPath: [CodingKey]

    func decodeNil() -> Bool { decoder.isNull }
    func decode(_ type: Bool.Type) throws -> Bool { try decoder.decodeBool() }
    func decode(_ type: String.Type) throws -> String { try decoder.decodeString() }
    func decode(_ type: Double.Type) throws -> Double { try decoder.decodeDouble() }
    func decode(_ type: Float.Type) throws -> Float { Float(try decoder.decodeDouble()) }
    func decode(_ type: Int.Type) throws -> Int { try decoder.decodeInteger(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try decoder.decodeInteger(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try decoder.decodeInteger(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try decoder.decodeInteger(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try decoder.decodeInteger(type) }
    func decode(_ type: UInt.Type) throws -> UInt { try decoder.decodeInteger(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try decoder.decodeInteger(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try decoder.decodeInteger(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try decoder.decodeInteger(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try decoder.decodeInteger(type) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try decoder.decodeValue(type) }
}
