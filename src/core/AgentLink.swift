import Darwin
import Foundation
import Virtualization

/// A connection to a guest agent: virtio-vsock for macOS and Linux guests,
/// TCP on the private network for FreeBSD guests (no stock vsock there).
final class AgentLink {
    let fileDescriptor: Int32
    private var vsock: VZVirtioSocketConnection?
    private var ownedFD: Int32 = -1

    init(vsock connection: VZVirtioSocketConnection) {
        vsock = connection
        fileDescriptor = connection.fileDescriptor
    }

    private init(tcpFD fd: Int32) {
        ownedFD = fd
        fileDescriptor = fd
    }

    func close() {
        vsock?.close()
        vsock = nil
        if ownedFD >= 0 {
            Darwin.close(ownedFD)
            ownedFD = -1
        }
    }

    deinit { close() }

    /// Blocking TCP connect with a timeout (IPv4 address).
    static func connectTCP(host: String, port: UInt16, timeout: Int) -> Result<AgentLink, Error> {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            return .failure(MacVMError("bad guest address \(host)"))
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(MacVMError("socket: \(String(cString: strerror(errno)))")) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else {
            let msg = String(cString: strerror(errno))
            Darwin.close(fd)
            return .failure(MacVMError("guest agent not reachable at \(host):\(port) (\(msg))"))
        }
        return .success(AgentLink(tcpFD: fd))
    }
}
