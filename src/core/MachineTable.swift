import Foundation

/// The guest OS family of a VM, from vm.yaml's `os` (nil means macOS).
enum GuestFamily {
    case macOS, linux, bsd, other

    init(os: String?) {
        switch os?.lowercased() {
        case nil, "macos": self = .macOS
        case "linux": self = .linux
        case let s? where s.hasSuffix("bsd"): self = .bsd
        default: self = .other
        }
    }

    /// macvm's own glyphs (drawn by the app), named like SF Symbols.
    static let linuxIcon = "macvm.os.linux"
    static let bsdIcon = "macvm.os.bsd"

    /// The icon name for a base VM of this family: an SF Symbol or one of
    /// the names above.
    var iconName: String {
        switch self {
        case .macOS: return "apple.logo"
        case .linux: return Self.linuxIcon
        case .bsd: return Self.bsdIcon
        case .other: return "desktopcomputer"
        }
    }
}

/// The library as one table: every VM and snapshot, in tree order (a VM,
/// clones whose snapshot is gone, then each snapshot followed by the VMs
/// made from it).  Shown by the app's Virtual Machines page and
/// `macvm machines`.
enum MachineTable {
    struct Row: Codable, Identifiable {
        /// A VM's folder path, or "snapshot\u{1F}<VM folder path>\u{1F}<snapshot>".
        var id: String
        var order: Int
        /// The VM's name, or "VM › snapshot".
        var name: String
        /// base, snapshot, clone, disposable clone
        var type: String
        var cpus: Int?
        var disks: Int?
        /// Host bytes used (a VM's folder; a snapshot's side files); nil: unknown.
        var storageBytes: UInt64?
        var state: String
        /// For a clone: the VM and snapshot it was made from.
        var parent: String?
        var snapshot: String?
        /// Guest OS family from vm.yaml (nil: macOS).
        var os: String?

        var icon: String {
            switch type {
            case "disposable clone": return "flame"
            case "linked clone": return "link"
            case "snapshot": return state.contains("live") ? "camera.fill" : "camera"
            case "base": return GuestFamily(os: os).iconName
            default: return "desktopcomputer"
            }
        }
    }

    static func snapshotID(_ bundle: VMBundle, _ snapshot: String) -> String {
        "snapshot\u{1F}\(bundle.url.path)\u{1F}\(snapshot)"
    }

    /// - Parameters:
    ///   - size: host bytes used by these files/folders (nil: unknown / not measured).
    ///   - state: a VM's state ("running", "stopped", …).
    ///   - load: a VM's settings (default: read its vm.yaml).
    static func rows(_ bundles: [VMBundle], size: ([URL]) -> UInt64?, state: (VMBundle) -> String,
                     load: (VMBundle) -> VMSettings? = { try? $0.loadSettings() }) -> [Row] {
        let settings = Dictionary(bundles.map { ($0.name, load($0)) }, uniquingKeysWith: { a, _ in a })
        let names = Set(bundles.map(\.name))
        var out: [Row] = []
        var visited = Set<String>()
        func add(_ b: VMBundle) {
            guard visited.insert(b.name).inserted else { return }
            let s = settings[b.name] ?? nil
            let origin = s?.origin
            out.append(Row(id: b.url.path, order: out.count + 1, name: b.name,
                           type: s?.disposable != nil ? "disposable clone" : s?.linked != nil ? "linked clone" : "base",
                           cpus: s?.cpuCount, disks: s.map { $0.guestDiskCount },
                           storageBytes: size(b.footprintURLs), state: state(b),
                           parent: origin?.parent, snapshot: origin?.snapshot, os: s?.os))
            let snaps = (s?.snapshots ?? []).sorted { $0.created < $1.created }
            let children = bundles.filter { (settings[$0.name] ?? nil)?.origin?.parent == b.name }
            let snapNames = Set(snaps.map(\.name))
            for c in children where !snapNames.contains((settings[c.name] ?? nil)?.origin?.snapshot ?? "") { add(c) }
            let store = SnapshotStore(bundle: b)
            for snap in snaps {
                let dir = store.directory(snap.name)
                out.append(Row(id: snapshotID(b, snap.name), order: out.count + 1, name: "\(b.name) › \(snap.name)",
                               type: "snapshot", cpus: snap.cpuCount, disks: snap.diskCount ?? s?.diskSizes.count,
                               storageBytes: FileManager.default.fileExists(atPath: dir.path) ? size([dir]) : nil,
                               state: snap.live ? "saved (live)" : "saved", parent: b.name, snapshot: snap.name))
                for c in children where (settings[c.name] ?? nil)?.origin?.snapshot == snap.name { add(c) }
            }
        }
        for b in bundles where (settings[b.name] ?? nil)?.origin.map({ !names.contains($0.parent) }) ?? true { add(b) }
        for b in bundles { add(b) }                  // anything left (cycles cannot happen, but be safe)
        return out
    }

    /// A VM's state as seen from any process: who holds its lock.
    static func lockState(_ b: VMBundle) -> String {
        if let h = BundleLock.holder(b) { return h.purpose == "run" ? "running" : h.purpose }
        if b.isSuspended { return "suspended" }
        return b.isInstalled ? "stopped" : "not installed"
    }
}
