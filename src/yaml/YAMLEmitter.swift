import Foundation

/// Writes nodes as block-style YAML that parses back to the same values.
///
/// Strings are written plain when that is unambiguous, as literal block
/// scalars (`|`, `|-`, `|+`) when they span lines and can be, and
/// double-quoted with escapes otherwise.  Non-string scalars (style
/// `.plain`) are written as-is.  Empty collections become `[]` / `{}`.
public struct YAMLEmitter {
    public var indent: Int

    public init(indent: Int = 2) {
        self.indent = max(1, indent)
    }

    public func emit(_ node: YAMLNode) -> String {
        var out = ""
        switch node {
        case .scalar(let s):
            out = scalarText(s, isKey: false, blockIndent: "") + "\n"
        case .sequence(let items, let tag):
            if items.isEmpty { return tagPrefix(tag) + "[]\n" }
            if let tag { out += "--- \(tagText(tag))\n" }
            emitSequence(items, pad: "", into: &out)
        case .mapping(let pairs, let tag):
            if pairs.isEmpty { return tagPrefix(tag) + "{}\n" }
            if let tag { out += "--- \(tagText(tag))\n" }
            emitMapping(pairs, pad: "", into: &out)
        }
        return out
    }

    public func emit(documents: [YAMLNode]) -> String {
        documents.map { "---\n" + emit($0) }.joined()
    }

    // MARK: Collections

    private func emitMapping(_ pairs: [YAMLPair], pad: String, into out: inout String) {
        let child = pad + String(repeating: " ", count: indent)
        for pair in pairs {
            switch pair.key {
            case .scalar(let k):
                out += pad + scalarText(k, isKey: true, blockIndent: child) + ":"
            case .sequence(let items, _) where !items.isEmpty:
                var nested = ""
                emitSequence(items, pad: child, into: &nested)
                out += pad + "? " + nested.dropFirst(child.count) + pad + ":"
            case .mapping(let keyPairs, _) where !keyPairs.isEmpty:
                var nested = ""
                emitMapping(keyPairs, pad: child, into: &nested)
                out += pad + "? " + nested.dropFirst(child.count) + pad + ":"
            default:
                out += pad + "?"
                emitInlineValue(pair.key, pad: pad, child: child, into: &out)
                out += pad + ":"
            }
            emitInlineValue(pair.value, pad: pad, child: child, into: &out)
        }
    }

    /// Writes " value" after "key:" / "?" / ":" (including the newline).
    private func emitInlineValue(_ value: YAMLNode, pad: String, child: String, into out: inout String) {
        switch value {
        case .scalar(let s):
            out += " " + scalarText(s, isKey: false, blockIndent: child) + "\n"
        case .sequence(let items, let tag):
            if items.isEmpty { out += " " + tagPrefix(tag) + "[]\n"; return }
            out += (tag.map { " " + tagText($0) } ?? "") + "\n"
            emitSequence(items, pad: child, into: &out)
        case .mapping(let pairs, let tag):
            if pairs.isEmpty { out += " " + tagPrefix(tag) + "{}\n"; return }
            out += (tag.map { " " + tagText($0) } ?? "") + "\n"
            emitMapping(pairs, pad: child, into: &out)
        }
    }

    private func emitSequence(_ items: [YAMLNode], pad: String, into out: inout String) {
        let child = pad + String(repeating: " ", count: max(2, indent))
        for item in items {
            switch item {
            case .scalar(let s):
                out += pad + "- " + scalarText(s, isKey: false, blockIndent: child) + "\n"
            case .sequence(let inner, let tag):
                if inner.isEmpty { out += pad + "- " + tagPrefix(tag) + "[]\n"; continue }
                if let tag {
                    out += pad + "- " + tagText(tag) + "\n"
                    emitSequence(inner, pad: child, into: &out)
                    continue
                }
                var nested = ""
                emitSequence(inner, pad: child, into: &nested)
                out += pad + "- " + nested.dropFirst(child.count)
            case .mapping(let pairs, let tag):
                if pairs.isEmpty { out += pad + "- " + tagPrefix(tag) + "{}\n"; continue }
                if let tag {
                    out += pad + "- " + tagText(tag) + "\n"
                    emitMapping(pairs, pad: child, into: &out)
                    continue
                }
                var nested = ""
                emitMapping(pairs, pad: child, into: &nested)
                out += pad + "- " + nested.dropFirst(child.count)
            }
        }
    }

    private func tagText(_ tag: String) -> String {
        if tag.hasPrefix(YAMLTag.prefix) { return "!!" + tag.dropFirst(YAMLTag.prefix.count) }
        if tag.hasPrefix("!") { return tag }
        return "!<\(tag)>"
    }

    private func tagPrefix(_ tag: String?) -> String {
        tag.map { tagText($0) + " " } ?? ""
    }

    // MARK: Scalars

    private func scalarText(_ s: YAMLScalar, isKey: Bool, blockIndent: String) -> String {
        let prefix = s.tag.map { tagText($0) + " " } ?? ""
        switch s.style {
        case .plain:
            // Non-string values (numbers, bools, null) or plain text the
            // caller asserts is safe; quote anyway if it would not parse back.
            if s.value.isEmpty { return prefix + (s.tag == nil ? "null" : "\"\"") }
            if YAMLEmitter.isSafePlain(s.value, isKey: isKey) || CoreSchema.plainIsNotString(s.value) {
                return prefix + s.value
            }
            return prefix + YAMLEmitter.doubleQuoted(s.value)
        default:
            return prefix + stringText(s.value, isKey: isKey, blockIndent: blockIndent, mustBeString: s.tag == nil)
        }
    }

    private func stringText(_ value: String, isKey: Bool, blockIndent: String, mustBeString: Bool) -> String {
        if value.isEmpty { return "\"\"" }
        if !(mustBeString && CoreSchema.plainIsNotString(value)) && YAMLEmitter.isSafePlain(value, isKey: isKey) {
            return value
        }
        if !isKey, let literal = YAMLEmitter.literalBlock(value, indent: blockIndent) {
            return literal
        }
        return YAMLEmitter.doubleQuoted(value)
    }

    /// Can `s` be written unquoted and read back as the same string?
    static func isSafePlain(_ s: String, isKey: Bool) -> Bool {
        guard let first = s.first, let last = s.last else { return false }
        if first == " " || first == "\t" || last == " " || last == "\t" { return false }
        if "-?:,[]{}#&*!|>'\"%@`".contains(first) {
            // "-", "?", ":" may start a plain scalar when followed by a non-space.
            if "-?:".contains(first), s.count > 1, let second = s.dropFirst().first,
               second != " ", second != "\t", !(isKey && first == ":") {
                // still check the rest below
            } else {
                return false
            }
        }
        if s.hasPrefix("---") || s.hasPrefix("...") { return false }
        if s.contains(": ") || s.contains(" #") || s.hasSuffix(":") || s.contains(":\t") || s.contains("\t#") { return false }
        if isKey && (s.contains(",") || s.contains("[") || s.contains("]") || s.contains("{") || s.contains("}")) { return false }
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D, 0x09: return false
            case 0x00..<0x20, 0x7F, 0x85, 0x2028, 0x2029, 0xFEFF: return false
            case 0x80..<0xA0: return false
            default: continue
            }
        }
        return true
    }

    /// A `|` block scalar for multi-line text, when it round-trips.
    static func literalBlock(_ s: String, indent: String) -> String? {
        guard s.contains("\n") else { return nil }
        let pad = indent.isEmpty ? "  " : indent
        // Characters a block scalar cannot carry verbatim.
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x0D, 0x00..<0x09, 0x0B..<0x20, 0x7F, 0x85, 0x2028, 0x2029, 0xFEFF: return nil
            case 0x80..<0xA0: return nil
            default: continue
            }
        }
        var body = s
        var trailing = 0
        while body.hasSuffix("\n") { body.removeLast(); trailing += 1 }
        guard !body.isEmpty else { return nil }
        let lines = body.components(separatedBy: "\n")
        // A first line starting with a space would be mistaken for indentation.
        guard let firstNonEmpty = lines.first(where: { !$0.isEmpty }),
              !(firstNonEmpty.hasPrefix(" ") || firstNonEmpty.hasPrefix("\t")) else { return nil }
        // Lines that are only spaces are ambiguous with empty lines.
        if lines.contains(where: { !$0.isEmpty && $0.allSatisfy { $0 == " " } }) { return nil }
        let chomp = trailing == 0 ? "-" : (trailing == 1 ? "" : "+")
        var out = "|" + chomp
        for line in lines {
            out += "\n" + (line.isEmpty ? "" : pad + line)
        }
        if trailing > 1 {
            out += String(repeating: "\n", count: trailing - 1)
        }
        return out
    }

    static func doubleQuoted(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            case "\0": out += "\\0"
            case "\u{07}": out += "\\a"
            case "\u{08}": out += "\\b"
            case "\u{0B}": out += "\\v"
            case "\u{0C}": out += "\\f"
            case "\u{1B}": out += "\\e"
            case "\u{85}": out += "\\N"
            case "\u{A0}": out += "\\_"
            case "\u{2028}": out += "\\L"
            case "\u{2029}": out += "\\P"
            default:
                let v = scalar.value
                if v < 0x20 || v == 0x7F || (v >= 0x80 && v < 0xA0) {
                    out += String(format: "\\x%02X", v)
                } else if v == 0xFEFF {
                    out += "\\uFEFF"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
