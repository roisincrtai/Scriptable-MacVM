import Foundation
import SystemConfiguration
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
            // zsh reads "$DIR:ro" as $DIR with the :r modifier plus "o".
            var hint = ""
            if url.path.hasSuffix("o"), FileManager.default.fileExists(atPath: String(url.path.dropLast())) {
                hint = " (did the shell eat \":r\"? zsh reads $VAR:ro as a modifier: write \"${VAR}:ro\" or use --ro)"
            }
            throw MacVMError("share \(record.name): \(url.path) is not a directory\(hint)")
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

    if settings.usesGenericPlatform {
        // Generic platform, UEFI, virtio GPU, USB input (see LinuxGuest).
        try LinuxGuest.configure(config, bundle: bundle, settings: settings)
    } else {
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = try bundle.loadHardwareModel(settings)
        platform.machineIdentifier = try bundle.loadMachineIdentifier(settings)
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.auxStorageURL)
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()

        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(widthInPixels: settings.displayWidth,
                                              heightInPixels: settings.displayHeight,
                                              pixelsPerInch: 144),
        ]
        config.graphicsDevices = [graphics]
        config.pointingDevices = [VZMacTrackpadConfiguration()]
        config.keyboards = [VZMacKeyboardConfiguration()]
    }

    config.cpuCount = settings.cpuCount
    config.memorySize = settings.memoryBytes

    // qcow2 disks served by macvm's own engine (see DiskSet / NBDServer);
    // a Linux guest also gets its cloud-init seed, read-only, last.
    config.storageDevices = storage
    if settings.usesGenericPlatform, let seed = try LinuxGuest.seedDevice(bundle) { config.storageDevices.append(seed) }

    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = try networkAttachment(bundle: bundle, settings: settings)
    guard let mac = VZMACAddress(string: settings.macAddress) else {
        throw MacVMError("settings.json has an invalid macAddress: \(settings.macAddress)")
    }
    net.macAddress = mac
    config.networkDevices = [net]

    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

    // Host <-> guest agent channel (no networking or SSH needed).
    config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

    if !shares.isEmpty {
        var dirs: [String: VZSharedDirectory] = [:]
        for share in shares {
            dirs[share.name] = VZSharedDirectory(url: share.url, readOnly: share.readOnly)
        }
        // macOS guests mount the automount tag under "/Volumes/My Shared Files";
        // Linux guests mount linuxShareTag at /mnt/macvm (fstab from the seed).
        let tag = settings.usesGenericPlatform ? linuxShareTag : VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
        let fs = VZVirtioFileSystemDeviceConfiguration(tag: tag)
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


/// The global mode (network.yaml): every VM on the private NAT network, or
/// every VM bridged onto the same host interface.
func networkAttachment(bundle: VMBundle, settings: VMSettings) throws -> VZNetworkDeviceAttachment {
    let config = PrivateNetworkConfig.load()
    guard config.mode == "bridged" else {
        do {
            return try PrivateNetwork.shared.attachment(bundle: bundle, settings: settings)
        } catch where PrivateNetwork.frameworkNATFallback {
            // One process owns the private network (vmnet refuses a second
            // network on the same subnet, also for a while after a crash).
            log("\(error): the app or another `macvm run` has it; this run uses the framework's NAT "
                + "instead (its own DHCP, not the fixed address, no port forwards)")
            return VZNATNetworkDeviceAttachment()
        }
    }
    let interfaces = VZBridgedNetworkInterface.networkInterfaces
    if interfaces.isEmpty {
        throw MacVMError("the network is set to Bridged, but this build of macvm cannot bridge (it needs Apple's "
                         + "com.apple.vm.networking entitlement); set it to NAT")
    }
    let wanted = config.bridgeInterface
    guard let iface = interfaces.first(where: { $0.identifier == wanted }) ?? (wanted == nil ? interfaces.first : nil) else {
        throw MacVMError("no host interface \(wanted ?? "") to bridge to; available: "
                         + interfaces.map(\.identifier).joined(separator: ", "))
    }
    return VZBridgedNetworkDeviceAttachment(interface: iface)
}

/// Host interfaces a VM can be bridged to.  Virtualization lists them only
/// for a build with the com.apple.vm.networking entitlement; otherwise the
/// system's Ethernet and Wi-Fi interfaces are listed, so Bridged can still
/// be configured (the VM then cannot start until the build can bridge).
func bridgeableInterfaces() -> [(id: String, name: String)] {
    let vz = VZBridgedNetworkInterface.networkInterfaces
    if !vz.isEmpty { return vz.map { ($0.identifier, $0.localizedDisplayName ?? $0.identifier) } }
    guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
    return all.compactMap { iface in
        guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?, bsd.hasPrefix("en") else { return nil }
        return (bsd, (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?) ?? bsd)
    }
}

/// This build can attach VMs to a host interface (it has Apple's
/// com.apple.vm.networking entitlement).
var bridgingAvailable: Bool { !VZBridgedNetworkInterface.networkInterfaces.isEmpty }

/// A start that failed because macOS allows only two macOS guests at once
/// gets an explanation naming the macOS VMs that are running.
func explainStartError(_ error: Error, bundle: VMBundle) -> String {
    let ns = error as NSError
    let limit = (ns.domain == VZErrorDomain && ns.code == VZError.Code.virtualMachineLimitExceeded.rawValue)
        || "\(error)".contains("maximum supported number of active virtual machines")
    guard limit else { return "\(error)" }
    let running = Library.all(in: bundle.libraryRoot).filter { b in
        b.name != bundle.name && BundleLock.holder(b) != nil && (try? b.loadSettings())?.usesGenericPlatform == false
    }.map { b -> String in
        let h = BundleLock.holder(b)
        return h.map { "\(b.name) (\($0.purpose == "run" ? "pid \($0.pid)" : $0.purpose))" } ?? b.name
    }
    return "macOS runs at most 2 macOS guests at a time"
        + (running.isEmpty ? " (other processes or libraries may be running them)" : "; running now: " + running.joined(separator: ", "))
        + ". Stop one first. (\(error))"
}
