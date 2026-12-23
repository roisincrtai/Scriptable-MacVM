import Darwin
import Foundation
import Virtualization

/// One queue per external hardware provider. All socket operations run on
/// the device's serial queue. Only the VM host opens the local socket.
@available(macOS 27, *)
final class HardwarePlugin: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate {
    struct Spec: Decodable {
        let deviceID: UInt16
        let pciClassID: UInt8
        let pciSubclassID: UInt8
        let socket: String
        let configuration: [UInt8]
    }
    private let path: String
    private var fd: Int32 = -1
    private let limit = 1 << 20

    private init(path: String) { self.path = path }

    static func install(_ manifest: URL, on config: VZVirtualMachineConfiguration) throws -> [HardwarePlugin] {
        let data = try Data(contentsOf: manifest)
        let specs = try JSONDecoder().decode([Spec].self, from: data)
        var plugins: [HardwarePlugin] = []
        guard specs.count <= 16 else { throw MacVMError("Hardware.json supports up to 16 devices") }
        var sockets = Set<String>()
        for spec in specs {
            guard spec.socket.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil,
                  sockets.insert(spec.socket).inserted, spec.configuration.count <= 256,
                  (0xb0...0xbf).contains(spec.deviceID)
            else { throw MacVMError("Expected a unique hardware socket, at most 256 config bytes and experimental Virtio ID 176–191") }
            let path = NSHomeDirectory() + "/Library/Caches/ScriptableMacVM/Hardware/" + spec.socket + ".sock"
            guard path.utf8.count < 104 else { throw MacVMError("Hardware socket path too long") }
            let delegate = HardwarePlugin(path: path)
            let device = VZCustomVirtioDeviceConfiguration()
            device.deviceID = spec.deviceID
            device.pciClassID = spec.pciClassID
            device.pciSubclassID = spec.pciSubclassID
            device.virtioQueueCount = 1
            if !spec.configuration.isEmpty {
                device.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: Data(spec.configuration))
            }
            device.provider = VZCustomVirtioDeviceDelegateProvider(
                deviceQueue: DispatchQueue(label: "macvm.hardware." + spec.socket), delegate: delegate)
            config.customVirtioDevices.append(device)
            plugins.append(delegate)
        }
        try config.validate()
        return plugins
    }

    private func disconnect() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
    deinit { disconnect() }
    func customVirtioConfiguration(_ configuration: VZCustomVirtioDeviceConfiguration, didCreateDevice device: VZCustomVirtioDevice) {
        device.delegate = self
    }
    func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) { disconnect() }
    func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) { disconnect() }
    func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        while let element = queue.nextElement() {
            defer { element.returnToQueue() }
            do {
                let input = element.readBuffersByteCount
                let capacity = element.writeBuffersByteCount
                guard input <= limit, capacity <= limit else { throw Failure.frame }
                var header = [UInt32(input).littleEndian, UInt32(capacity).littleEndian]
                if fd < 0 { try connect() }
                try header.withUnsafeMutableBytes { try transfer($0, write: true) }
                if input > 0 {
                    var bytes = try element.readBytes(withExactLength: input)
                    try bytes.withUnsafeMutableBytes { try transfer($0, write: true) }
                }
                var count: UInt32 = 0
                try withUnsafeMutableBytes(of: &count) { try transfer($0, write: false) }
                let length = Int(UInt32(littleEndian: count))
                guard length <= capacity else { throw Failure.frame }
                if length > 0 {
                    var reply = Data(count: length)
                    try reply.withUnsafeMutableBytes { try transfer($0, write: false) }
                    try element.write(reply)
                }
            } catch {
                disconnect()
                NSLog("Hardware provider %@ unavailable or invalid response: %@", path, String(describing: error))
            }
        }
    }

    private enum Failure: Error { case connection, frame }
    private func connect() throws {
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.connection }
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let status = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd,$0,length) }
        }
        guard status == 0 else { throw Failure.connection }
    }

    private func transfer(_ buffer: UnsafeMutableRawBufferPointer, write: Bool) throws {
        var offset = 0
        while offset < buffer.count {
            let p = buffer.baseAddress!.advanced(by: offset)
            let n = write ? Darwin.write(fd, p, buffer.count-offset) : Darwin.read(fd, p, buffer.count-offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure.connection }
            offset += n
        }
    }
}
