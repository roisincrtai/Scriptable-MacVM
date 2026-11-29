import Foundation

/// Errors from parsing, resolving, encoding or decoding YAML.
public enum YAMLError: Error, Equatable, CustomStringConvertible {
    /// Malformed input, with 1-based line and column.
    case syntax(String, line: Int, column: Int)
    /// A scalar that does not match its explicit tag.
    case resolution(String)

    public var description: String {
        switch self {
        case .syntax(let m, let line, let column): return "YAML syntax error at line \(line), column \(column): \(m)"
        case .resolution(let m): return "YAML resolution error: \(m)"
        }
    }
}

/// Recursive-descent YAML 1.2 parser.
///
/// Supported: block mappings / sequences (including compact nested forms
/// and sequences indented at their key's level), explicit `?` keys, flow
/// mappings / sequences (nested, multi-line, trailing commas, single-pair
/// mappings inside sequences), plain / single-quoted / double-quoted scalars
/// with line folding and every YAML escape, literal and folded block scalars
/// with chomping and indentation indicators, comments, `%YAML` / `%TAG`
/// directives, multiple documents (`---` / `...`), anchors and aliases,
/// tags (`!local`, `!!core`, `!handle!suffix`, `!<verbatim>`).
/// Rejected with a positioned error: tab indentation, inconsistent
/// indentation, duplicate keys, unterminated quotes or flow collections,
/// bad escapes, undefined aliases, stray content.
final class YAMLParser {
    private static let empty = YAMLNode.scalar(YAMLScalar("", style: .plain))
    private let c: [Character]
    private var i = 0
    private var anchors: [String: YAMLNode] = [:]
    private var tagHandles: [String: String] = [:]

    init(_ text: String) {
        var t = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        c = Array(t)
    }

    // MARK: Character helpers

    private var atEnd: Bool { i >= c.count }
    private func ch(_ k: Int = 0) -> Character? {
        let j = i + k
        return j >= 0 && j < c.count ? c[j] : nil
    }
    private func isBlank(_ x: Character?) -> Bool { x == " " || x == "\t" }
    private func isBlankOrBreak(_ x: Character?) -> Bool { x == nil || x == " " || x == "\t" || x == "\n" }
    private func isFlowIndicator(_ x: Character?) -> Bool { x == "," || x == "[" || x == "]" || x == "{" || x == "}" }

    private func lineStart(_ idx: Int) -> Int {
        var j = min(idx, c.count)
        while j > 0 && c[j - 1] != "\n" { j -= 1 }
        return j
    }
    private var column: Int { i - lineStart(i) }

    private func error(_ message: String, at index: Int? = nil) -> YAMLError {
        let idx = min(index ?? i, c.count)
        var line = 1
        var start = 0
        for k in 0..<idx where c[k] == "\n" {
            line += 1
            start = k + 1
        }
        return .syntax(message, line: line, column: idx - start + 1)
    }

    private func skipBlanks() {
        while isBlank(ch()) { i += 1 }
    }

    /// Skips a comment ("#" at line start or after whitespace) to end of line.
    private func skipComment() {
        if ch() == "#" && (i == 0 || isBlankOrBreak(c[i - 1])) {
            while let x = ch(), x != "\n" { i += 1 }
        }
    }

    private var atLineEndOrComment: Bool {
        ch() == nil || ch() == "\n" || (ch() == "#" && (i == 0 || isBlankOrBreak(c[i - 1])))
    }

    /// Moves to the next content character, across blank lines and comments.
    private func skipToContent() {
        while true {
            skipBlanks()
            skipComment()
            if ch() == "\n" { i += 1; continue }
            return
        }
    }

    /// After a node: only blanks and a comment may remain on the line.
    private func expectLineEnd() throws {
        skipBlanks()
        skipComment()
        guard ch() == nil || ch() == "\n" else { throw error("unexpected content after the value") }
    }

    private func isDocumentMarker(_ marker: String) -> Bool {
        guard column == 0, i + 3 <= c.count else { return false }
        return String(c[i..<(i + 3)]) == marker && isBlankOrBreak(ch(3))
    }

    private var atDocumentBoundary: Bool {
        atEnd || isDocumentMarker("---") || isDocumentMarker("...")
    }

    /// Tabs may separate tokens but never indent block structure.
    private func checkIndentation() throws {
        let start = lineStart(i)
        if c[start..<i].contains("\t") {
            throw error("tabs are not allowed for indentation", at: start + (c[start..<i].firstIndex(of: "\t")! - start))
        }
    }

    // MARK: Stream / documents

    func parseStream() throws -> [YAMLNode] {
        var documents: [YAMLNode] = []
        while true {
            skipToContent()
            if atEnd { break }
            var sawDirective = false
            while column == 0 && ch() == "%" {
                try parseDirective()
                sawDirective = true
                skipToContent()
            }
            var explicitStart = false
            if isDocumentMarker("---") {
                i += 3
                explicitStart = true
            } else if sawDirective {
                throw error("directives must be followed by a --- document marker")
            }
            anchors = [:]
            skipBlanks()
            skipComment()
            let node: YAMLNode
            if explicitStart && !atLineEndOrComment {
                node = try parseBlockNode(parentIndent: -1, sameLine: true)
            } else {
                skipToContent()
                if atDocumentBoundary {
                    if !explicitStart && !isDocumentMarker("...") { break }
                    node = YAMLParser.empty
                } else {
                    node = try parseBlockNode(parentIndent: -1)
                }
            }
            documents.append(node)
            skipToContent()
            if atEnd { break }
            if isDocumentMarker("...") {
                i += 3
                try expectLineEnd()
                tagHandles = [:]
                continue
            }
            if isDocumentMarker("---") { continue }
            throw error("unexpected content after the end of the document")
        }
        return documents
    }

    private func parseDirective() throws {
        i += 1
        var name = ""
        while let x = ch(), !isBlankOrBreak(x) { name.append(x); i += 1 }
        var args: [String] = []
        while true {
            skipBlanks()
            if atLineEndOrComment { break }
            var a = ""
            while let x = ch(), !isBlankOrBreak(x) { a.append(x); i += 1 }
            args.append(a)
        }
        skipComment()
        switch name {
        case "YAML":
            guard args.count == 1, args[0].hasPrefix("1.") else { throw error("unsupported %YAML version") }
        case "TAG":
            guard args.count == 2 else { throw error("%TAG needs a handle and a prefix") }
            tagHandles[args[0]] = args[1]
        default:
            break                                   // reserved directives are ignored
        }
    }

    // MARK: Block nodes

    /// Parses the node that starts at the next content position.
    ///  - parentIndent: indentation of the enclosing block collection (-1 at top level)
    ///  - seqMayMatchParent: a block sequence may sit at the parent's indent (mapping values)
    ///  - sameLine: the node starts at the current position (after "- ", "key: ", "? ", "---")
    ///  - inlineOnly: a block mapping may not start here (value on the key's line)
    private func parseBlockNode(parentIndent: Int, seqMayMatchParent: Bool = false,
                                sameLine: Bool = false, inlineOnly: Bool = false) throws -> YAMLNode {
        if !sameLine {
            skipToContent()
            if atDocumentBoundary { return YAMLParser.empty }
            let col = column
            let startsSequence = ch() == "-" && isBlankOrBreak(ch(1))
            if col < parentIndent || (col == parentIndent && !(seqMayMatchParent && startsSequence)) {
                return YAMLParser.empty                        // empty node: the parent continues
            }
            try checkIndentation()
        }

        let propsStart = i
        let (anchor, tag) = try parseProperties()
        let hadProperties = i != propsStart

        if hadProperties && atLineEndOrComment {
            // Properties on their own line describe the node below.
            skipComment()
            let node = try parseBlockNode(parentIndent: parentIndent, seqMayMatchParent: seqMayMatchParent)
            return try finish(node, anchor: anchor, tag: tag)
        }

        if !inlineOnly && ch() == "-" && isBlankOrBreak(ch(1)) {
            if hadProperties { throw error("properties cannot precede a block sequence on the same line") }
            return try finish(try parseBlockSequence(indent: column), anchor: anchor, tag: tag)
        }
        if !inlineOnly && ch() == "?" && isBlankOrBreak(ch(1)) {
            return try finish(try parseBlockMapping(indent: column), anchor: anchor, tag: tag)
        }
        if lookingAtImplicitKey() {
            if inlineOnly { throw error("unexpected mapping: a mapping cannot start on the same line as its key") }
            // Properties on the key's line belong to the first key.
            return try parseBlockMapping(indent: propsStart - lineStart(propsStart),
                                         firstKeyAnchor: anchor, firstKeyTag: tag)
        }
        let node = try parseInlineNode(parentIndent: parentIndent)
        return try finish(node, anchor: anchor, tag: tag)
    }

    private func finish(_ node: YAMLNode, anchor: String?, tag: String?) throws -> YAMLNode {
        var result = node
        if let tag {
            switch node {
            case .scalar(var s):
                s.tag = tag
                if tag == YAMLTag.null || tag == YAMLTag.bool || tag == YAMLTag.int || tag == YAMLTag.float {
                    do { _ = try s.resolved() } catch let YAMLError.resolution(message) {
                        throw error(message)         // validate now, with a position
                    }
                }
                result = .scalar(s)
            case .sequence(let items, _):
                if tag == YAMLTag.map { throw error("!!map tag on a sequence") }
                result = .sequence(items, tag: tag)
            case .mapping(let pairs, _):
                if tag == YAMLTag.seq { throw error("!!seq tag on a mapping") }
                result = .mapping(pairs, tag: tag)
            }
        }
        if let anchor { anchors[anchor] = result }
        return result
    }

    private func parseBlockSequence(indent n: Int) throws -> YAMLNode {
        var items: [YAMLNode] = []
        while true {
            i += 1                                  // "-"
            skipBlanks()
            if atLineEndOrComment {
                skipComment()
                items.append(try parseBlockNode(parentIndent: n))
            } else {
                items.append(try parseBlockNode(parentIndent: n, sameLine: true))
            }
            skipToContent()
            if atDocumentBoundary { break }
            let col = column
            if col == n && ch() == "-" && isBlankOrBreak(ch(1)) { continue }
            if col > n { throw error("bad indentation of a sequence entry") }
            break
        }
        return .sequence(items)
    }

    private func parseBlockMapping(indent n: Int, firstKeyAnchor: String? = nil,
                                   firstKeyTag: String? = nil) throws -> YAMLNode {
        var pairs: [YAMLPair] = []
        var seen = Set<YAMLValue>()
        var firstProps: (String?, String?)? = (firstKeyAnchor, firstKeyTag)
        while true {
            let keyStart = i
            let key: YAMLNode
            let value: YAMLNode
            if ch() == "?" && isBlankOrBreak(ch(1)) {
                i += 1
                skipBlanks()
                if atLineEndOrComment {
                    skipComment()
                    key = try parseBlockNode(parentIndent: n)
                } else {
                    key = try parseBlockNode(parentIndent: n, sameLine: true)
                }
                skipToContent()
                if !atDocumentBoundary && column == n && ch() == ":" && isBlankOrBreak(ch(1)) {
                    i += 1
                    value = try parseMappingValue(indent: n)
                } else {
                    value = YAMLParser.empty
                }
            } else {
                var (anchor, tag) = try parseProperties()
                if let props = firstProps {
                    anchor = anchor ?? props.0
                    tag = tag ?? props.1
                }
                let rawKey = try parseImplicitKey()
                key = try finish(rawKey, anchor: anchor, tag: tag)
                skipBlanks()
                guard ch() == ":" else { throw error("expected ':' after a mapping key") }
                i += 1
                value = try parseMappingValue(indent: n)
            }
            firstProps = nil
            let identity = try key.resolved()
            if !seen.insert(identity).inserted {
                throw error("duplicate mapping key", at: keyStart)
            }
            pairs.append(YAMLPair(key, value))

            skipToContent()
            if atDocumentBoundary { break }
            let col = column
            if col == n {
                if ch() == "-" && isBlankOrBreak(ch(1)) {
                    throw error("a sequence entry is not allowed here (expected a mapping key)")
                }
                try checkIndentation()
                continue
            }
            if col > n { throw error("bad indentation of a mapping entry") }
            break
        }
        return .mapping(pairs)
    }

    private func parseMappingValue(indent n: Int) throws -> YAMLNode {
        skipBlanks()
        if atLineEndOrComment {
            skipComment()
            return try parseBlockNode(parentIndent: n, seqMayMatchParent: true)
        }
        return try parseBlockNode(parentIndent: n, seqMayMatchParent: true, sameLine: true, inlineOnly: true)
    }

    /// Is there `key:` (implicit key followed by ": ") on the current line?
    private func lookingAtImplicitKey() -> Bool {
        var j = i
        func at(_ k: Int) -> Character? { k < c.count ? c[k] : nil }
        guard let first = at(j), first != "\n" else { return false }
        switch first {
        case "\"", "'":
            j += 1
            while let x = at(j), x != "\n" {
                if first == "\"" && x == "\\" { j += 2; continue }
                if x == first {
                    if first == "'" && at(j + 1) == "'" { j += 2; continue }
                    break
                }
                j += 1
            }
            guard at(j) == first else { return false }
            j += 1
        case "[", "{":
            var depth = 0
            var quote: Character? = nil
            while let x = at(j), x != "\n" {
                if let q = quote {
                    if q == "\"" && x == "\\" { j += 2; continue }
                    if x == q { quote = nil }
                } else if x == "\"" || x == "'" {
                    quote = x
                } else if x == "[" || x == "{" {
                    depth += 1
                } else if x == "]" || x == "}" {
                    depth -= 1
                    if depth == 0 { j += 1; break }
                }
                j += 1
            }
            guard depth == 0 else { return false }
        case "*":
            while let x = at(j), !isBlankOrBreak(x) {
                if x == ":" && isBlankOrBreak(at(j + 1)) { break }
                j += 1
            }
        default:
            if "#|>'\"%@`".contains(first) { return false }
            if first == "-" && isBlankOrBreak(at(j + 1)) { return false }
            if first == "?" && isBlankOrBreak(at(j + 1)) { return false }
            while let x = at(j), x != "\n" {
                if x == ":" && isBlankOrBreak(at(j + 1)) { return true }
                if x == "#" && j > 0 && isBlank(c[j - 1]) { return false }
                j += 1
            }
            return false
        }
        while let x = at(j), isBlank(x) { j += 1 }
        return at(j) == ":" && isBlankOrBreak(at(j + 1))
    }

    /// A key on a single line: alias, quoted, flow collection or plain.
    private func parseImplicitKey() throws -> YAMLNode {
        switch ch() {
        case "*": return try parseAlias()
        case "\"": return .scalar(YAMLScalar(try parseDoubleQuoted(singleLine: true), style: .doubleQuoted))
        case "'": return .scalar(YAMLScalar(try parseSingleQuoted(singleLine: true), style: .singleQuoted))
        case "[", "{": return try parseFlowNode()
        default:
            var s = ""
            while let x = ch(), x != "\n" {
                if x == ":" && isBlankOrBreak(ch(1)) { break }
                s.append(x)
                i += 1
            }
            while let last = s.last, isBlank(last) { s.removeLast() }
            return .scalar(YAMLScalar(s, style: .plain))
        }
    }

    /// A node that lives on the current line (possibly continuing below):
    /// alias, flow collection, block scalar, quoted or plain scalar.
    private func parseInlineNode(parentIndent: Int) throws -> YAMLNode {
        let node: YAMLNode
        switch ch() {
        case "*":
            node = try parseAlias()
        case "[", "{":
            node = try parseFlowNode()
        case "|", ">":
            node = .scalar(try parseBlockScalar(parentIndent: parentIndent))
            return node                              // positioned at the end of its last line
        case "\"":
            node = .scalar(YAMLScalar(try parseDoubleQuoted(singleLine: false), style: .doubleQuoted))
        case "'":
            node = .scalar(YAMLScalar(try parseSingleQuoted(singleLine: false), style: .singleQuoted))
        default:
            if let x = ch(), "%@`".contains(x) { throw error("a plain scalar cannot start with '\(x)'") }
            if ch() == "#" { return YAMLParser.empty }
            node = .scalar(YAMLScalar(try parsePlainBlock(parentIndent: parentIndent), style: .plain))
        }
        try expectLineEnd()
        return node
    }

    // MARK: Properties and aliases

    private func parseProperties() throws -> (anchor: String?, tag: String?) {
        var anchor: String?
        var tag: String?
        while true {
            if ch() == "&" {
                guard anchor == nil else { throw error("a node can have only one anchor") }
                i += 1
                let name = readAnchorName()
                guard !name.isEmpty else { throw error("empty anchor name") }
                anchor = name
            } else if ch() == "!" {
                guard tag == nil else { throw error("a node can have only one tag") }
                tag = try readTag()
            } else {
                break
            }
            skipBlanks()
        }
        return (anchor, tag)
    }

    private func readAnchorName() -> String {
        var s = ""
        while let x = ch(), !isBlankOrBreak(x), !isFlowIndicator(x) { s.append(x); i += 1 }
        return s
    }

    private func readTag() throws -> String {
        let start = i
        i += 1                                      // "!"
        if ch() == "<" {
            i += 1
            var uri = ""
            while let x = ch(), x != ">" {
                guard x != "\n" else { throw error("unterminated verbatim tag", at: start) }
                uri.append(x)
                i += 1
            }
            guard ch() == ">" else { throw error("unterminated verbatim tag", at: start) }
            i += 1
            return uri
        }
        var text = "!"
        while let x = ch(), !isBlankOrBreak(x), !isFlowIndicator(x) { text.append(x); i += 1 }
        if text == "!" { return "!" }               // non-specific: resolve as string
        if text.hasPrefix("!!") {
            let suffix = String(text.dropFirst(2))
            return (tagHandles["!!"] ?? YAMLTag.prefix) + suffix
        }
        let rest = text.dropFirst()
        if let bang = rest.firstIndex(of: "!") {
            let handle = "!" + rest[..<bang] + "!"
            guard let prefix = tagHandles[String(handle)] else { throw error("undefined tag handle \(handle)", at: start) }
            return prefix + rest[rest.index(after: bang)...]
        }
        if let prefix = tagHandles["!"] { return prefix + rest }
        return text
    }

    private func parseAlias() throws -> YAMLNode {
        let start = i
        i += 1
        let name = readAnchorName()
        guard !name.isEmpty else { throw error("empty alias name", at: start) }
        guard let node = anchors[name] else { throw error("undefined alias *\(name)", at: start) }
        return node
    }

    // MARK: Plain scalars

    /// One line of a plain scalar; stops before ": ", " #", flow indicators
    /// (in flow context) and the end of the line.  Trailing blanks dropped.
    private func readPlainLine(flow: Bool) -> String {
        var s = ""
        while let x = ch(), x != "\n" {
            if x == ":" {
                let next = ch(1)
                if isBlankOrBreak(next) || (flow && isFlowIndicator(next)) { break }
            }
            if x == "#" && i > 0 && isBlank(c[i - 1]) { break }
            if flow && isFlowIndicator(x) { break }
            s.append(x)
            i += 1
        }
        while let last = s.last, isBlank(last) { s.removeLast() }
        return s
    }

    private func parsePlainBlock(parentIndent: Int) throws -> String {
        var result = readPlainLine(flow: false)
        while true {
            let save = i
            skipBlanks()
            guard ch() == "\n" else { i = save; break }      // ": " or comment ended it
            var emptyLines = 0
            var j = i
            var continued = false
            while j < c.count && c[j] == "\n" {
                var k = j + 1
                while k < c.count && (c[k] == " " || c[k] == "\t") { k += 1 }
                if k < c.count && c[k] == "\n" { emptyLines += 1; j = k; continue }
                if k >= c.count { break }
                let col = k - (j + 1)
                if col <= parentIndent || c[k] == "#" { break }
                if col == 0 {
                    let marker = k + 3 <= c.count ? String(c[k..<(k + 3)]) : ""
                    if (marker == "---" || marker == "...") && (k + 3 >= c.count || isBlankOrBreak(c[k + 3])) { break }
                }
                i = k
                let line = readPlainLine(flow: false)
                if line.isEmpty { i = save; break }
                if ch() == ":" && isBlankOrBreak(ch(1)) {
                    throw error("bad indentation of a mapping entry (or ': ' inside a plain value)", at: k)
                }
                result += emptyLines == 0 ? " " : String(repeating: "\n", count: emptyLines)
                result += line
                continued = true
                break
            }
            if !continued { i = save; break }
        }
        return result
    }

    private func parsePlainFlow() throws -> String {
        var result = readPlainLine(flow: true)
        while true {
            let save = i
            skipBlanks()
            guard ch() == "\n" else { i = save; break }
            var emptyLines = 0
            var j = i
            var next: String?
            while j < c.count && c[j] == "\n" {
                var k = j + 1
                while k < c.count && isBlank(c[k]) { k += 1 }
                if k < c.count && c[k] == "\n" { emptyLines += 1; j = k; continue }
                if k >= c.count || c[k] == "#" || isFlowIndicator(c[k]) || (c[k] == ":" && (k + 1 >= c.count || isBlankOrBreak(c[k + 1]) || isFlowIndicator(c[k + 1]))) { break }
                i = k
                let line = readPlainLine(flow: true)
                if line.isEmpty { break }
                next = line
                break
            }
            guard let line = next else { i = save; break }
            result += emptyLines == 0 ? " " : String(repeating: "\n", count: emptyLines)
            result += line
        }
        return result
    }

    // MARK: Quoted scalars

    /// Folds a line break inside a quoted scalar: the break becomes a space,
    /// or "\n" per empty line.  Positioned at the "\n"; consumes it and the
    /// next line's leading blanks.
    private func foldQuotedBreak(into out: inout String) throws {
        var empty = 0
        i += 1
        skipBlanks()
        while ch() == "\n" {
            empty += 1
            i += 1
            skipBlanks()
        }
        if isDocumentMarker("---") || isDocumentMarker("...") {
            throw error("document marker inside a quoted scalar")
        }
        out += empty == 0 ? " " : String(repeating: "\n", count: empty)
    }

    private func parseDoubleQuoted(singleLine: Bool) throws -> String {
        let start = i
        i += 1
        var out = ""
        while true {
            guard let x = ch() else { throw error("unterminated double-quoted scalar", at: start) }
            if x == "\"" { i += 1; return out }
            if x == "\\" {
                guard let e = ch(1) else { throw error("unterminated double-quoted scalar", at: start) }
                i += 2
                switch e {
                case "0": out.append("\0")
                case "a": out.append("\u{07}")
                case "b": out.append("\u{08}")
                case "t", "\t": out.append("\t")
                case "n": out.append("\n")
                case "v": out.append("\u{0B}")
                case "f": out.append("\u{0C}")
                case "r": out.append("\r")
                case "e": out.append("\u{1B}")
                case " ": out.append(" ")
                case "\"": out.append("\"")
                case "/": out.append("/")
                case "\\": out.append("\\")
                case "N": out.append("\u{85}")
                case "_": out.append("\u{A0}")
                case "L": out.append("\u{2028}")
                case "P": out.append("\u{2029}")
                case "x", "u", "U":
                    let count = e == "x" ? 2 : (e == "u" ? 4 : 8)
                    guard i + count <= c.count,
                          let code = UInt32(String(c[i..<(i + count)]), radix: 16),
                          let scalar = Unicode.Scalar(code) else {
                        throw error("invalid \\\(e) escape", at: i - 2)
                    }
                    out.unicodeScalars.append(scalar)
                    i += count
                case "\n":
                    if singleLine { throw error("line break in a single-line key", at: i - 1) }
                    skipBlanks()                     // escaped break: join without a space
                default:
                    throw error("invalid escape \\\(e)", at: i - 2)
                }
                continue
            }
            if isBlank(x) {
                var j = i
                while j < c.count && isBlank(c[j]) { j += 1 }
                if j < c.count && c[j] == "\n" { i = j; continue }   // trailing blanks are folded away
                out.append(x)
                i += 1
                continue
            }
            if x == "\n" {
                if singleLine { throw error("line break in a single-line key") }
                try foldQuotedBreak(into: &out)
                continue
            }
            out.append(x)
            i += 1
        }
    }

    private func parseSingleQuoted(singleLine: Bool) throws -> String {
        let start = i
        i += 1
        var out = ""
        while true {
            guard let x = ch() else { throw error("unterminated single-quoted scalar", at: start) }
            if x == "'" {
                if ch(1) == "'" { out.append("'"); i += 2; continue }
                i += 1
                return out
            }
            if isBlank(x) {
                var j = i
                while j < c.count && isBlank(c[j]) { j += 1 }
                if j < c.count && c[j] == "\n" { i = j; continue }
                out.append(x)
                i += 1
                continue
            }
            if x == "\n" {
                if singleLine { throw error("line break in a single-line key") }
                try foldQuotedBreak(into: &out)
                continue
            }
            out.append(x)
            i += 1
        }
    }

    // MARK: Block scalars

    private func parseBlockScalar(parentIndent: Int) throws -> YAMLScalar {
        let headerStart = i
        let literal = ch() == "|"
        i += 1
        var chomp: Character? = nil
        var indicator: Int? = nil
        for _ in 0..<2 {
            if let x = ch(), x == "+" || x == "-" {
                guard chomp == nil else { throw error("duplicate chomping indicator") }
                chomp = x
                i += 1
            } else if let x = ch(), let d = x.wholeNumberValue, x.isASCII {
                guard d >= 1, indicator == nil else { throw error("invalid indentation indicator") }
                indicator = d
                i += 1
            }
        }
        skipBlanks()
        skipComment()
        guard ch() == nil || ch() == "\n" else { throw error("invalid block scalar header", at: headerStart) }

        var endIndex = i                             // the "\n" ending the last consumed line
        if !atEnd { i += 1 }
        let base = max(parentIndent, 0)
        var contentIndent: Int
        if let indicator {
            contentIndent = (parentIndent < 0 ? 0 : base) + indicator
        } else {
            // Detect from the first non-empty line.
            var j = i
            var detected = -1
            var maxEmpty = 0
            while j < c.count {
                var k = j
                while k < c.count && c[k] == " " { k += 1 }
                if k < c.count && c[k] == "\n" { maxEmpty = max(maxEmpty, k - j); j = k + 1; continue }
                if k >= c.count { break }
                detected = k - j
                break
            }
            if detected < 0 {
                detected = max(maxEmpty, parentIndent + 1)
            } else if maxEmpty > detected {
                throw error("leading empty lines are more indented than the content", at: j)
            }
            contentIndent = max(detected, parentIndent + 1)
        }

        var lines: [String] = []                     // content lines, "" for empty
        var lineIsEmpty: [Bool] = []
        while i < c.count {
            let ls = i
            var k = i
            while k < c.count && c[k] == " " { k += 1 }
            let spaces = k - ls
            let lineEnd = c[k...].firstIndex(of: "\n") ?? c.count
            let blank = k >= c.count || c[k] == "\n"
            if blank && spaces <= contentIndent {
                lines.append("")
                lineIsEmpty.append(true)
            } else if spaces >= contentIndent {
                if contentIndent == 0 {
                    let marker = ls + 3 <= c.count ? String(c[ls..<(ls + 3)]) : ""
                    if (marker == "---" || marker == "...") && (ls + 3 >= c.count || isBlankOrBreak(c[ls + 3])) { break }
                }
                lines.append(String(c[(ls + contentIndent)..<lineEnd]))
                lineIsEmpty.append(false)
            } else {
                if spaces > 0 && !blank && c[k] != "#" && spaces > parentIndent {
                    throw error("bad indentation in a block scalar", at: k)
                }
                break
            }
            endIndex = lineEnd
            i = lineEnd < c.count ? lineEnd + 1 : c.count
        }
        i = endIndex

        // Trailing empty lines are governed by chomping.
        var trailing = 0
        while let last = lineIsEmpty.last, last {
            lineIsEmpty.removeLast()
            lines.removeLast()
            trailing += 1
        }
        var body = ""
        if literal {
            body = lines.joined(separator: "\n")
        } else {
            var previousMoreIndented = false
            var pendingEmpty = 0
            var first = true
            for (idx, line) in lines.enumerated() {
                if lineIsEmpty[idx] { pendingEmpty += 1; continue }
                let moreIndented = line.first == " " || line.first == "\t"
                if first {
                    body += String(repeating: "\n", count: pendingEmpty)
                } else if moreIndented || previousMoreIndented {
                    body += String(repeating: "\n", count: pendingEmpty + 1)
                } else {
                    body += pendingEmpty == 0 ? " " : String(repeating: "\n", count: pendingEmpty)
                }
                body += line
                pendingEmpty = 0
                first = false
                previousMoreIndented = moreIndented
            }
        }
        let hasContent = !lines.isEmpty
        switch chomp {
        case "-":
            break
        case "+":
            body += String(repeating: "\n", count: (hasContent ? 1 : 0) + trailing)
        default:
            if hasContent { body += "\n" }
        }
        return YAMLScalar(body, style: literal ? .literal : .folded)
    }

    // MARK: Flow collections

    private func skipFlowSpace() {
        while true {
            while let x = ch(), x == " " || x == "\t" || x == "\n" { i += 1 }
            if ch() == "#" && (i == 0 || isBlankOrBreak(c[i - 1])) {
                while let x = ch(), x != "\n" { i += 1 }
                continue
            }
            return
        }
    }

    private func parseFlowNode() throws -> YAMLNode {
        skipFlowSpace()
        let (anchor, tag) = try parseProperties()
        skipFlowSpace()
        let node: YAMLNode
        switch ch() {
        case "[": node = try parseFlowSequence()
        case "{": node = try parseFlowMapping()
        case "*": node = try parseAlias()
        case "\"": node = .scalar(YAMLScalar(try parseDoubleQuoted(singleLine: false), style: .doubleQuoted))
        case "'": node = .scalar(YAMLScalar(try parseSingleQuoted(singleLine: false), style: .singleQuoted))
        case nil: throw error("unexpected end of input in a flow collection")
        default:
            if let x = ch(), x == "]" || x == "}" || x == "," {
                node = .scalar(YAMLScalar("", style: .plain))      // empty node (properties only)
            } else {
                node = .scalar(YAMLScalar(try parsePlainFlow(), style: .plain))
            }
        }
        return try finish(node, anchor: anchor, tag: tag)
    }

    /// After a flow key: ':' starts a value.  JSON-style "key":value is
    /// allowed after quoted keys and collections.
    private func atFlowValueIndicator(afterQuotedOrCollection: Bool) -> Bool {
        guard ch() == ":" else { return false }
        return afterQuotedOrCollection || isBlankOrBreak(ch(1)) || isFlowIndicator(ch(1))
    }

    private func isQuotedOrCollection(_ node: YAMLNode) -> Bool {
        switch node {
        case .scalar(let s): return s.style == .doubleQuoted || s.style == .singleQuoted
        default: return true
        }
    }

    private func parseFlowSequence() throws -> YAMLNode {
        let start = i
        i += 1
        var items: [YAMLNode] = []
        while true {
            skipFlowSpace()
            guard let x = ch() else { throw error("unterminated flow sequence", at: start) }
            if x == "]" { i += 1; break }
            if x == "," { throw error("unexpected ',' in a flow sequence") }
            var item: YAMLNode
            if x == "?" && isBlankOrBreak(ch(1)) {
                i += 1
                let key = try parseFlowNode()
                skipFlowSpace()
                var value = YAMLParser.empty
                if ch() == ":" { i += 1; skipFlowSpace(); if ch() != "," && ch() != "]" { value = try parseFlowNode() } }
                item = .mapping([YAMLPair(key, value)])
            } else {
                item = try parseFlowNode()
                skipFlowSpace()
                if atFlowValueIndicator(afterQuotedOrCollection: isQuotedOrCollection(item)) {
                    i += 1
                    skipFlowSpace()
                    let value = (ch() == "," || ch() == "]") ? YAMLParser.empty : try parseFlowNode()
                    item = .mapping([YAMLPair(item, value)])
                }
            }
            items.append(item)
            skipFlowSpace()
            if ch() == "," { i += 1; continue }
            if ch() == "]" { i += 1; break }
            if ch() == nil { throw error("unterminated flow sequence", at: start) }
            throw error("expected ',' or ']' in a flow sequence")
        }
        return .sequence(items)
    }

    private func parseFlowMapping() throws -> YAMLNode {
        let start = i
        i += 1
        var pairs: [YAMLPair] = []
        var seen = Set<YAMLValue>()
        while true {
            skipFlowSpace()
            guard let x = ch() else { throw error("unterminated flow mapping", at: start) }
            if x == "}" { i += 1; break }
            if x == "," { throw error("unexpected ',' in a flow mapping") }
            let keyStart = i
            if x == "?" && isBlankOrBreak(ch(1)) { i += 1 }
            let key = try parseFlowNode()
            skipFlowSpace()
            var value = YAMLParser.empty
            if atFlowValueIndicator(afterQuotedOrCollection: isQuotedOrCollection(key)) {
                i += 1
                skipFlowSpace()
                if ch() != "," && ch() != "}" { value = try parseFlowNode() }
            }
            if !seen.insert(try key.resolved()).inserted { throw error("duplicate mapping key", at: keyStart) }
            pairs.append(YAMLPair(key, value))
            skipFlowSpace()
            if ch() == "," { i += 1; continue }
            if ch() == "}" { i += 1; break }
            if ch() == nil { throw error("unterminated flow mapping", at: start) }
            throw error("expected ',' or '}' in a flow mapping")
        }
        return .mapping(pairs)
    }
}
