import Darwin
import Foundation

/// Unix-domain sockets are limited to 103 bytes of path.  Use the preferred
/// location when it fits, otherwise a short, stable path in /tmp derived from
/// it — server and client compute the same one.
func socketPath(for preferred: URL) -> String {
    let path = preferred.path
    if path.utf8.count < 100 { return path }
    var hash: UInt64 = 0xcbf29ce484222325           // FNV-1a 64
    for byte in path.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    let name = "macvm-\(getuid())-\(String(hash, radix: 16)).sock"
    let run = Library.runDirectory.appendingPathComponent(name).path
    if run.utf8.count < 100 {
        try? FileManager.default.createDirectory(at: Library.runDirectory, withIntermediateDirectories: true)
        return run
    }
    return "/tmp/" + name
}

private func makeAddress(_ path: String) throws -> sockaddr_un {
    guard path.utf8.count < 104 else { throw MacVMError("socket path too long: \(path)") }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        path.utf8CString.withUnsafeBytes { src in
            raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(raw.count)))
        }
    }
    return addr
}

/// Binds and listens on `path` (replacing a stale socket file), mode 0600.
func unixListen(_ path: String) throws -> Int32 {
    var addr = try makeAddress(path)
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw MacVMError("socket: \(String(cString: strerror(errno)))") }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard bound == 0, listen(fd, 16) == 0 else {
        let err = String(cString: strerror(errno))
        close(fd)
        throw MacVMError("cannot listen on \(path): \(err)")
    }
    chmod(path, 0o600)
    return fd
}

func unixConnect(_ path: String) throws -> Int32 {
    var addr = try makeAddress(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw MacVMError("socket: \(String(cString: strerror(errno)))") }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
    }
    guard rc == 0 else {
        let err = String(cString: strerror(errno))
        close(fd)
        throw MacVMError(err)
    }
    return fd
}

/// Accept loop on a background thread; each client is served on its own
/// thread.  `stop()` closes the listener and removes the socket file.
final class UnixServer {
    private let path: String
    private let handler: (Int32) -> Void
    private let lock = NSLock()
    private var fd: Int32 = -1

    init(path: String, handler: @escaping (Int32) -> Void) {
        self.path = path
        self.handler = handler
    }

    func start() throws {
        let fd = try unixListen(path)
        lock.lock()
        self.fd = fd
        lock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "macvm.accept"
        thread.start()
    }

    func stop() {
        lock.lock()
        let fd = self.fd
        self.fd = -1
        lock.unlock()
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            // A client that hangs up before its reply (a script's timeout,
            // ^C) must not take the whole process down with SIGPIPE.
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let handler = self.handler
            Thread.detachNewThread { handler(client) }
        }
    }
}
