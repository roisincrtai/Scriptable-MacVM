import Foundation
import MacVMWire

// App control socket: <library>/run/macvm-app.sock (or a short /tmp fallback),
// served by MacVM.app.  Everything a human can do in the app can be done
// here, and the app's UI shows the result live.  The CLI routes library-
// level commands through it whenever the app is running (and `start` /
// `install` launch the app first).  Per-VM commands on a running guest
// (exec, screenshot, input, live snapshot, status) use that VM's own control
// socket, which the app serves too.
//
// One request per connection, newline-delimited JSON:
//   {"cmd":"list"}
//   {"cmd":"create","name":"test","install":{"cpus":4,"memoryGB":8,"diskGB":80}}
//   {"cmd":"start","name":"test","recovery":false,"snapshot":"live-1"}
//   {"cmd":"snapshotSave","name":"test","snapshot":"clean","live":false}
//   …

struct InstallSpec: Codable {
    var cpus: Int?
    var memoryGB: Int?
    var diskGB: Int?
    var ipsw: String?
    var force: Bool?
}

struct AppRequest: Codable {
    enum Command: String, Codable {
        case ping, list, create, start, stop, show
        case snapshotSave, snapshotRestore, snapshotDelete
        case set, addDisk, shareAdd, shareRemove
        case compact, setNetwork, discardState
        case clone, delete, rename, snapshotRename
        case networkShow, networkSet
        case disposables, diskAddExtra, diskRemoveExtra
        case diskAttach, diskDetach, quit
    }
    var cmd: Command
    var name: String?
    var snapshot: String?
    var live: Bool?
    var force: Bool?
    var recovery: Bool?
    var install: InstallSpec?
    var hardware: VMOps.HardwareChange?
    var diskGB: Int?
    var share: String?
    var network: NetworkSettings?
    /// start: begin in debug mode (human input locked).  CLI default: true.
    var debug: Bool?
    /// clone: the new VM's name and its guest's computer name.
    var newName: String?
    var hostname: String?
    /// networkSet: the private network's new settings.
    var networkConfig: PrivateNetworkConfig?
    /// clone: make a disposable clone (it lives in the app's memory).
    var disposable: Bool?
    /// diskAddExtra / diskRemoveExtra: the disk (an empty label: automatic).
    var extraDisk: ExtraDisk?
    /// diskAttach: the disk (url already canonical; no label: automatic).
    var attach: NBDDiskRecord?
    /// diskDetach: the attached disk's label, canonical path or URL.
    var detach: String?
}

struct InstallProgress: Codable {
    var phase: String
    var fraction: Double?
    var detail: String?
    var done: Bool
    var error: String?
}

struct VMSummary: Codable {
    var name: String
    var path: String
    var installed: Bool
    var state: String
    var runningInApp: Bool
    var owner: String?
    var install: InstallProgress?
    var ip: String?
    var lastError: String?
    var snapshots: [String]
    var cpus: Int?
    var memoryBytes: UInt64?
    var disks: [UInt64]
}

struct AppReply: Codable {
    var ok: Bool
    var message: String?
    var vms: [VMSummary]?
    /// disposables: the app's in-memory disposable clones.
    var disposables: [DisposableRegistry.Entry]?
}

extension Library {
    static var appSocketPath: String {
        _ = root   // the layout migration (it clears a stale socket of the old layout)
        try? FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        return socketPath(for: runDirectory.appendingPathComponent("macvm-app.sock"))
    }
}

enum AppClient {
    static var isAppRunning: Bool {
        guard let fd = try? unixConnect(Library.appSocketPath) else { return false }
        close(fd)
        return true
    }

    static func request(_ request: AppRequest) throws -> AppReply {
        let fd: Int32
        do { fd = try unixConnect(Library.appSocketPath) } catch {
            throw MacVMError("MacVM app is not running (\(error))")
        }
        let channel = LineChannel(fd: fd)
        try channel.send(request)
        guard let reply = try channel.receive(AppReply.self) else { throw MacVMError("no reply from the MacVM app") }
        return reply
    }
}
