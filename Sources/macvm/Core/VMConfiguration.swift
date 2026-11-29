import Foundation
import Virtualization

/// A host folder exposed to the guest.  macOS 13+ guests auto-mount every
/// share under "/Volumes/My Shared Files/<name>".
struct SharedFolder: Hashable {
    let name: String
    let url: URL
    let readOnly: Bool

    static let toolsShareName = "macvm-tools"

    var record: ShareRecord { ShareRecord(name: name, path: url.path, readOnly: readOnly) }
    var guestPath: String { "/Volumes/My Shared Files/\(name)" }

    /// Parses NAME=PATH or NAME=PATH:ro.
    static func parse(_ spec: String) throws -> SharedFolder {
        guard let eq = spec.firstIndex(of: "="), eq != spec.startIndex else {
            throw MacVMError("--share expects NAME=PATH[:ro], got \(spec)")
        }
        let name = String(spec[..<eq])
        var path = String(spec[spec.index(after: eq)...])
        var readOnly = false
        if path.hasSuffix(":ro") {
            readOnly = true
            path.removeLast(3)
        }
        return try SharedFolder(record: ShareRecord(name: name, path: path, readOnly: readOnly))
    }

    init(name: String, url: URL, readOnly: Bool) {
        self.name = name
        self.url = url
        self.readOnly = readOnly
    }

    init(record: ShareRecord) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- "))
        guard !record.name.isEmpty, record.name != SharedFolder.toolsShareName,
              record.name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MacVMError("invalid share name \"\(record.name)\"")
        }
        let url = URL(fileURLWithPath: (record.path as NSString).expandingTildeInPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw MacVMError("share \(record.name): \(url.path) is not a directory")
        }
        self.init(name: record.name, url: url, readOnly: record.readOnly)
    }
}

/// vsock port the guest agent listens on (see macvm-guest-agent).
let guestAgentPort: UInt32 = 7219

/// Shares for a boot: the persisted ones, any extra ones for this run, and
/// the read-only tools share that carries the guest agent installer.
/// Missing host folders are skipped with a warning rather than failing boot.
func effectiveShares(bundle: VMBundle, settings: VMSettings, extra: [SharedFolder] = []) -> [SharedFolder] {
    var result: [SharedFolder] = []
    var names = Set<String>()
    for record in settings.shares ?? [] {
        do {
            let share = try SharedFolder(record: record)
            if names.insert(share.name).inserted { result.append(share) }
        } catch {
            log("warning: skipping share: \(error)")
        }
    }
    for share in extra where names.insert(share.name).inserted {
        result.append(share)
    }
    result.append(SharedFolder(name: SharedFolder.toolsShareName, url: bundle.guestToolsURL, readOnly: true))
    return result
}

/// Builds the guest's virtual hardware.  Same hardware for install and run,
/// so the installed system always sees the devices it was set up with.
func makeConfiguration(bundle: VMBundle,
                       settings: VMSettings,
                       shares: [SharedFolder],
                       storage: [VZStorageDeviceConfiguration]) throws -> VZVirtualMachineConfiguration {
    let config = VZVirtualMachineConfiguration()

    let platform = VZMacPlatformConfiguration()
    platform.hardwareModel = try bundle.loadHardwareModel(settings)
    platform.machineIdentifier = try bundle.loadMachineIdentifier(settings)
    platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.auxStorageURL)
    config.platform = platform
    config.bootLoader = VZMacOSBootLoader()

    config.cpuCount = settings.cpuCount
    config.memorySize = settings.memoryBytes

    let graphics = VZMacGraphicsDeviceConfiguration()
    graphics.displays = [
        VZMacGraphicsDisplayConfiguration(widthInPixels: settings.displayWidth,
                                          heightInPixels: settings.displayHeight,
                                          pixelsPerInch: 144),
    ]
    config.graphicsDevices = [graphics]

    // qcow2 disks served by macvm's own engine (see DiskSet / NBDServer).
    config.storageDevices = storage

    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    guard let mac = VZMACAddress(string: settings.macAddress) else {
        throw MacVMError("settings.json has an invalid macAddress: \(settings.macAddress)")
    }
    net.macAddress = mac
    config.networkDevices = [net]

    config.pointingDevices = [VZMacTrackpadConfiguration()]
    config.keyboards = [VZMacKeyboardConfiguration()]
    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

    // Host <-> guest agent channel (no networking or SSH needed).
    config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

    if !shares.isEmpty {
        var dirs: [String: VZSharedDirectory] = [:]
        for share in shares {
            dirs[share.name] = VZSharedDirectory(url: share.url, readOnly: share.readOnly)
        }
        let fs = VZVirtioFileSystemDeviceConfiguration(tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        fs.share = VZMultipleDirectoryShare(directories: dirs)
        config.directorySharingDevices = [fs]
    }

    // Serial console captured to <vm>/console.log for kernel / boot debugging.
    if let handle = consoleLogHandle(bundle) {
        let port = VZVirtioConsoleDeviceSerialPortConfiguration()
        port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: handle)
        config.serialPorts = [port]
        do {
            try config.validate()
            return config
        } catch {
            log("serial console not available for this guest (\(error)); continuing without it")
            config.serialPorts = []
        }
    }
    try config.validate()
    return config
}

/// Appends to <vm>/console.log, keeping the previous boot as console.log.1.
private func consoleLogHandle(_ bundle: VMBundle) -> FileHandle? {
    let fm = FileManager.default
    let log = bundle.url.appendingPathComponent("console.log")
    let previous = bundle.url.appendingPathComponent("console.log.1")
    if fm.fileExists(atPath: log.path) {
        try? fm.removeItem(at: previous)
        try? fm.moveItem(at: log, to: previous)
    }
    guard fm.createFile(atPath: log.path, contents: nil) else { return nil }
    return try? FileHandle(forWritingTo: log)
}
