import Darwin
import Foundation

// Wire protocol shared by the host (macvm) and the guest agent.
//
// Every message is one line of JSON terminated by "\n".  Binary payloads
// (stdin, stdout, stderr) are `Data`, which JSONEncoder writes as base64.
//
// Host -> agent, one request per vsock connection:
//     AgentRequest
// Agent -> host:
//     ping: one Frame(kind: .hello)
//     exec: any number of .stdout / .stderr frames, then exactly one
//           .exit or .error frame; the agent then closes the connection.
//
// The control socket (CLI -> process running the VM) reuses LineChannel and
// relays exec frames unchanged, so `macvm exec` sees the agent's frames.

public let macvmWireVersion = 1

public struct ExecRequest: Codable {
    public var argv: [String]
    /// Working directory in the guest (default "/").
    public var cwd: String?
    /// Extra environment variables (PATH is set to a sane default).
    public var env: [String: String]?
    /// Run as this guest user inside their login session
    /// (launchctl asuser + sudo -u) instead of as root.
    public var user: String?
    /// Seconds before the agent kills the command (nil = no limit).
    public var timeout: Double?
    /// Bytes written to the command's stdin, which is then closed.
    public var stdin: Data?

    public init(argv: [String], cwd: String? = nil, env: [String: String]? = nil,
                user: String? = nil, timeout: Double? = nil, stdin: Data? = nil) {
        self.argv = argv
        self.cwd = cwd
        self.env = env
        self.user = user
        self.timeout = timeout
        self.stdin = stdin
    }
}

public struct AgentRequest: Codable {
    /// `stackshot`: the agent takes a kernel stackshot (all threads, kernel
    /// and user stacks, wait info) in-process and returns the raw kcdata.
    /// `ioreg`: properties of every IORegistry service matching the class in
    /// `message` (XML plist), read in-process — works while the guest is unresponsive.
    public enum Op: String, Codable { case ping, exec, stackshot, ioreg }
    public var op: Op
    public var exec: ExecRequest?
    /// `ioreg`: the IORegistry class name.
    public var message: String?

    public init(op: Op, exec: ExecRequest? = nil, message: String? = nil) {
        self.op = op
        self.exec = exec
        self.message = message
    }
}

public struct Frame: Codable {
    public enum Kind: String, Codable {
        case hello, stdout, stderr, exit, error
    }
    public var kind: Kind
    public var data: Data?
    public var code: Int32?
    public var message: String?

    public init(kind: Kind, data: Data? = nil, code: Int32? = nil, message: String? = nil) {
        self.kind = kind
        self.data = data
        self.code = code
        self.message = message
    }
}

public struct WireError: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String) { description = message }
}

/// Blocking, newline-delimited JSON over a file descriptor (Unix socket,
/// vsock or pipe).  One reader and one writer at a time.
public final class LineChannel {
    public let fd: Int32
    private var buffer = Data()
    private let ownsDescriptor: Bool
    private static let maxLine = 64 << 20

    public init(fd: Int32, ownsDescriptor: Bool = true) {
        self.fd = fd
        self.ownsDescriptor = ownsDescriptor
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        if ownsDescriptor { Darwin.close(fd) }
    }

    public func send<T: Encodable>(_ value: T) throws {
        var line = try JSONEncoder().encode(value)
        line.append(0x0A)
        try writeAll(line)
    }

    /// Sends an already-encoded line (used when relaying frames).
    public func sendRaw(_ line: Data) throws {
        var line = line
        if line.last != 0x0A { line.append(0x0A) }
        try writeAll(line)
    }

    /// Returns nil at end of stream.
    public func receive<T: Decodable>(_ type: T.Type) throws -> T? {
        guard let line = try receiveRaw() else { return nil }
        return try JSONDecoder().decode(T.self, from: line)
    }

    /// One raw line without its terminator, or nil at end of stream.
    public func receiveRaw() throws -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            guard buffer.count < LineChannel.maxLine else {
                throw WireError("line exceeds \(LineChannel.maxLine) bytes")
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n == 0 {
                if buffer.isEmpty { return nil }
                throw WireError("connection closed mid-message")
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw WireError("read: \(String(cString: strerror(errno)))")
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WireError("write: \(String(cString: strerror(errno)))")
                }
                offset += n
            }
        }
    }

    /// Stop further reads and writes (wakes a blocked reader on another thread).
    public func shutdownBoth() {
        Darwin.shutdown(fd, SHUT_RDWR)
    }
}
