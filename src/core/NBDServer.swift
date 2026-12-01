import Darwin
import Foundation

/// A disk the NBD server can export: a qcow2 disk, or a disposable
/// clone's cached snapshot.
protocol BlockDevice: AnyObject {
    var size: UInt64 { get }
    var readOnly: Bool { get }
    var clusterSize: Int { get }
    func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws
    func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws
    func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws
    func flush() throws
}

extension QCOW2Disk: BlockDevice {}

/// Minimal in-process NBD server that exposes qcow2 images to
/// Virtualization.framework's NBD client over a private Unix socket.
/// (The framework boots only RAW images, host block devices, or NBD; this
/// is how macvm's own qcow2 engine becomes the guest's disk.)
///
/// Protocol: fixed newstyle negotiation (NBD_OPT_GO / INFO / EXPORT_NAME /
/// LIST / ABORT), simple replies, commands READ, WRITE (+FUA), DISC, FLUSH,
/// TRIM, WRITE_ZEROES.  https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md
final class NBDServer {
    private static let nbdMagic: UInt64 = 0x4E42_444D_4147_4943          // "NBDMAGIC"
    private static let optMagic: UInt64 = 0x4948_4156_454F_5054          // "IHAVEOPT"
    private static let replyMagic: UInt64 = 0x0003_E889_0455_65A9
    private static let requestMagic: UInt32 = 0x2560_9513
    private static let simpleReplyMagic: UInt32 = 0x6744_6698
    private static let maxRequest = 32 << 20

    // Linux errno values, as the protocol requires.
    private static let EIO_: UInt32 = 5, EINVAL_: UInt32 = 22, ENOSPC_: UInt32 = 28, ENOTSUP_: UInt32 = 95

    let path: String
    private let exports: [String: BlockDevice]
    private let defaultExport: String
    private var server: UnixServer?
    /// Called (on a server thread) for unexpected I/O errors.
    var onError: ((String) -> Void)?

    init(path: String, exports: [String: BlockDevice], defaultExport: String) {
        self.path = path
        self.exports = exports
        self.defaultExport = defaultExport
    }

    func url(for export: String) -> URL {
        URL(string: "nbd+unix:///\(export)?socket=\(path)")!
    }

    func start() throws {
        let server = UnixServer(path: path) { [weak self] fd in self?.serve(fd) }
        try server.start()
        self.server = server
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // MARK: Connection

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let io = NBDIO(fd: fd)
        do {
            guard let image = try negotiate(io) else { return }
            try transmit(io, image)
        } catch let error as NBDIO.Closed {
            _ = error                                  // client went away: normal
        } catch {
            onError?("NBD connection: \(error)")
        }
    }

    private func transmissionFlags(_ image: BlockDevice) -> UInt16 {
        // HAS_FLAGS | SEND_FLUSH | SEND_FUA | SEND_TRIM | SEND_WRITE_ZEROES | CAN_MULTI_CONN
        var flags: UInt16 = 1 | 4 | 8 | 32 | 64 | 256
        if image.readOnly { flags |= 2 }
        return flags
    }

    /// Returns the export to serve, or nil if the client aborted.
    private func negotiate(_ io: NBDIO) throws -> BlockDevice? {
        try io.write64(NBDServer.nbdMagic)
        try io.write64(NBDServer.optMagic)
        try io.write16(1 | 2)                          // FIXED_NEWSTYLE | NO_ZEROES
        let clientFlags = try io.read32()
        let noZeroes = clientFlags & 2 != 0

        while true {
            guard try io.read64() == NBDServer.optMagic else { throw MacVMError("bad NBD option magic") }
            let option = try io.read32()
            let length = Int(try io.read32())
            guard length <= 1 << 20 else { throw MacVMError("NBD option too long") }
            let data = try io.read(length)

            switch option {
            case 1:                                    // EXPORT_NAME (no reply on failure: just close)
                let name = String(decoding: data, as: UTF8.self)
                guard let image = exports[name.isEmpty ? defaultExport : name] else { return nil }
                try io.write64(image.size)
                try io.write16(transmissionFlags(image))
                if !noZeroes { try io.write(Data(count: 124)) }
                return image

            case 2:                                    // ABORT
                try reply(io, option, 1, Data())
                return nil

            case 3:                                    // LIST
                for name in exports.keys.sorted() {
                    var d = Data()
                    d.appendBE32(UInt32(name.utf8.count))
                    d.append(Data(name.utf8))
                    try reply(io, option, 2, d)
                }
                try reply(io, option, 1, Data())

            case 6, 7:                                 // INFO, GO
                guard data.count >= 6 else { try reply(io, option, 0x8000_0003, Data()); continue }
                let nameLen = Int(data.be32(at: 0))
                guard data.count >= 4 + nameLen + 2 else { try reply(io, option, 0x8000_0003, Data()); continue }
                let name = String(decoding: data[(data.startIndex + 4)..<(data.startIndex + 4 + nameLen)], as: UTF8.self)
                guard let image = exports[name.isEmpty ? defaultExport : name] else {
                    try reply(io, option, 0x8000_0006, Data("no export named \(name)".utf8))
                    continue
                }
                var export = Data()
                export.appendBE16(0)                   // NBD_INFO_EXPORT
                export.appendBE64(image.size)
                export.appendBE16(transmissionFlags(image))
                try reply(io, option, 3, export)
                var block = Data()
                block.appendBE16(3)                    // NBD_INFO_BLOCK_SIZE
                block.appendBE32(512)
                block.appendBE32(UInt32(image.clusterSize))
                block.appendBE32(UInt32(NBDServer.maxRequest))
                try reply(io, option, 3, block)
                try reply(io, option, 1, Data())
                if option == 7 { return image }

            default:                                   // STARTTLS, STRUCTURED_REPLY, META_CONTEXT, …
                try reply(io, option, 0x8000_0001, Data())
            }
        }
    }

    private func reply(_ io: NBDIO, _ option: UInt32, _ type: UInt32, _ data: Data) throws {
        var d = Data()
        d.appendBE64(NBDServer.replyMagic)
        d.appendBE32(option)
        d.appendBE32(type)
        d.appendBE32(UInt32(data.count))
        d.append(data)
        try io.write(d)
    }

    // MARK: Transmission

    private func transmit(_ io: NBDIO, _ image: BlockDevice) throws {
        var buffer = Data(count: NBDServer.maxRequest)
        while true {
            let header = try io.read(28)
            guard header.be32(at: 0) == NBDServer.requestMagic else { throw MacVMError("bad NBD request magic") }
            let flags = header.be16(at: 4)
            let type = header.be16(at: 6)
            let handle = header.be64(at: 8)
            let offset = header.be64(at: 16)
            let length = Int(header.be32(at: 24))

            switch type {
            case 0:                                    // READ
                guard length <= NBDServer.maxRequest else { try simple(io, handle, NBDServer.EINVAL_); continue }
                do {
                    try buffer.withUnsafeMutableBytes { raw in
                        try image.read(into: raw.baseAddress!, offset: offset, length: length)
                    }
                } catch {
                    onError?("NBD read \(offset)+\(length): \(error)")
                    // EINVAL for out-of-range, EIO otherwise
                    let message = "\(error)"
                    let errno32 = message.contains("beyond the end") ? NBDServer.EINVAL_ : NBDServer.EIO_
                    try simple(io, handle, errno32)
                    continue
                }
                var d = Data()
                d.appendBE32(NBDServer.simpleReplyMagic)
                d.appendBE32(0)
                d.appendBE64(handle)
                try io.write(d)
                try buffer.withUnsafeBytes { raw in
                    try io.writeRaw(raw.baseAddress!, count: length)
                }

            case 1:                                    // WRITE
                guard length <= NBDServer.maxRequest else {
                    throw MacVMError("NBD write of \(length) bytes exceeds the advertised maximum")
                }
                try buffer.withUnsafeMutableBytes { raw in
                    try io.readRaw(into: raw.baseAddress!, count: length)
                }
                do {
                    try buffer.withUnsafeBytes { raw in
                        try image.write(from: raw.baseAddress!, offset: offset, length: length)
                    }
                    if flags & 1 != 0 { try image.flush() }          // FUA
                    try simple(io, handle, 0)
                } catch {
                    onError?("NBD write \(offset)+\(length): \(error)")
                    let message = "\(error)"
                    try simple(io, handle, message.contains("full") ? NBDServer.ENOSPC_
                               : message.contains("beyond the end") ? NBDServer.EINVAL_ : NBDServer.EIO_)
                }

            case 2:                                    // DISC
                try? image.flush()
                return

            case 3:                                    // FLUSH
                do {
                    try image.flush()
                    try simple(io, handle, 0)
                } catch {
                    onError?("NBD flush: \(error)")
                    try simple(io, handle, NBDServer.EIO_)
                }

            case 4, 6:                                 // TRIM, WRITE_ZEROES
                do {
                    try image.discard(offset: offset, length: UInt64(length), zeroPartial: type == 6)
                    if flags & 1 != 0 { try image.flush() }
                    try simple(io, handle, 0)
                } catch {
                    onError?("NBD \(type == 4 ? "trim" : "write-zeroes") \(offset)+\(length): \(error)")
                    try simple(io, handle, NBDServer.EIO_)
                }

            default:                                   // CACHE, BLOCK_STATUS, …
                try simple(io, handle, NBDServer.ENOTSUP_)
            }
        }
    }

    private func simple(_ io: NBDIO, _ handle: UInt64, _ error: UInt32) throws {
        var d = Data()
        d.appendBE32(NBDServer.simpleReplyMagic)
        d.appendBE32(error)
        d.appendBE64(handle)
        try io.write(d)
    }
}

/// Blocking exact reads/writes on a socket.
private struct NBDIO {
    struct Closed: Error {}
    let fd: Int32

    func readRaw(into dst: UnsafeMutableRawPointer, count: Int) throws {
        var got = 0
        while got < count {
            let n = Darwin.read(fd, dst + got, count - got)
            if n < 0 {
                if errno == EINTR { continue }
                throw Closed()
            }
            if n == 0 { throw Closed() }
            got += n
        }
    }

    func read(_ count: Int) throws -> Data {
        var d = Data(count: count)
        if count > 0 {
            try d.withUnsafeMutableBytes { raw in try readRaw(into: raw.baseAddress!, count: count) }
        }
        return d
    }

    func read32() throws -> UInt32 { try read(4).be32(at: 0) }
    func read64() throws -> UInt64 { try read(8).be64(at: 0) }

    func writeRaw(_ src: UnsafeRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let n = Darwin.write(fd, src + done, count - done)
            if n < 0 {
                if errno == EINTR { continue }
                throw Closed()
            }
            done += n
        }
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in try writeRaw(raw.baseAddress!, count: raw.count) }
    }

    func write16(_ v: UInt16) throws { var d = Data(); d.appendBE16(v); try write(d) }
    func write64(_ v: UInt64) throws { var d = Data(); d.appendBE64(v); try write(d) }
}

extension Data {
    mutating func appendBE16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xFF)) }
    mutating func appendBE32(_ v: UInt32) { for k in 0..<4 { append(UInt8((v >> UInt32(24 - 8 * k)) & 0xFF)) } }
    mutating func appendBE64(_ v: UInt64) { for k in 0..<8 { append(UInt8((v >> UInt64(56 - 8 * k)) & 0xFF)) } }
}
