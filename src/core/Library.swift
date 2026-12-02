import Foundation

/// The library: $MACVM_HOME, or ~/Documents/macvm, laid out as
///   config/      network.yaml, cache.yaml
///   lazy_cache/  what running disposable clones need on disk
///   logs/        log files
///   run/         sockets, pid files and locks of the running app
///   tmp/         transient files (macvm's own under tmp/macvm/)
///   vms/<name>/  the VM folders
enum Library {
    /// The library folder itself.
    static var home: URL {
        if let custom = ProcessInfo.processInfo.environment["MACVM_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("macvm", isDirectory: true)
    }

    /// Where VM folders live: <home>/vms.  The first use in a process moves
    /// a library of the old layout (VM folders and config at the top) into
    /// place.
    static var root: URL {
        _ = migration
        return home.appendingPathComponent("vms", isDirectory: true)
    }

    static var configDirectory: URL { home.appendingPathComponent("config", isDirectory: true) }
    static var runDirectory: URL { home.appendingPathComponent("run", isDirectory: true) }
    static var logsDirectory: URL { home.appendingPathComponent("logs", isDirectory: true) }
    /// macvm's own transient files; the rest of <home>/tmp is not macvm's.
    static var tmpDirectory: URL { home.appendingPathComponent("tmp", isDirectory: true).appendingPathComponent("macvm", isDirectory: true) }

    private static let migration: Void = { migrateLayout() }()

    /// Old layout → new: every top-level folder holding a vm.yaml moves into
    /// vms/, network.yaml and cache.yaml into config/, and a stale app
    /// socket goes.  Renames only (same volume, atomic); a name already in
    /// vms/ or config/ is left where it is and reported, never overwritten.
    /// Nothing moves while any VM folder is in use.  A second run finds
    /// nothing to do.
    static func migrateLayout() {
        let fm = FileManager.default
        let home = Library.home
        guard fm.fileExists(atPath: home.path) else { return }
        let vms = home.appendingPathComponent("vms", isDirectory: true)
        let reserved: Set<String> = ["vms", "config", "lazy_cache", "logs", "run", "tmp", "work"]
        let entries = (try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let oldVMs = entries.filter {
            !reserved.contains($0.lastPathComponent)
                && fm.fileExists(atPath: $0.appendingPathComponent("vm.yaml").path)
        }
        let oldConfig = ["network.yaml", "cache.yaml"].map { home.appendingPathComponent($0) }
            .filter { fm.fileExists(atPath: $0.path) }
        let oldSocket = home.appendingPathComponent(".macvm-app.sock")
        if fm.fileExists(atPath: oldSocket.path), (try? unixConnect(oldSocket.path)).map({ close($0); return false }) ?? true {
            unlink(oldSocket.path)
        }
        guard !oldVMs.isEmpty || !oldConfig.isEmpty else { return }
        for url in oldVMs {
            if let h = BundleLock.holder(VMBundle(url: url)) {
                log("library layout: not migrating yet: \(url.lastPathComponent) is in use (pid \(h.pid), \(h.purpose))")
                return
            }
        }
        for dir in [vms, configDirectory, runDirectory, logsDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var moved = 0
        for url in oldVMs {
            let dest = vms.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            if fm.fileExists(atPath: dest.path) {
                log("library layout: \(dest.path) already exists; \(url.path) left in place")
            } else if rename(url.path, dest.path) == 0 {
                moved += 1
            } else {
                log("library layout: cannot move \(url.path): \(String(cString: strerror(errno)))")
            }
        }
        for url in oldConfig {
            let dest = configDirectory.appendingPathComponent(url.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                log("library layout: \(dest.path) already exists; \(url.path) left in place")
            } else if rename(url.path, dest.path) != 0 {
                log("library layout: cannot move \(url.path): \(String(cString: strerror(errno)))")
            }
        }
        log("library layout: moved \(moved) VM folder(s) into \(vms.path) and \(oldConfig.count) config file(s) into \(configDirectory.path)")
    }

    /// A name ("test") maps to <root>/test/, or to the disposable clone of
    /// that name; anything containing "/" is a path.
    static func bundle(_ nameOrPath: String) -> VMBundle {
        if nameOrPath.contains("/") {
            return VMBundle(url: URL(fileURLWithPath: (nameOrPath as NSString).expandingTildeInPath,
                                     isDirectory: true).standardizedFileURL)
        }
        return bundle(named: nameOrPath, in: root)
    }

    /// What running disposable clones need on disk: <home>/lazy_cache for the
    /// library, <root>/lazy_cache for any other folder of VMs.
    static func lazyCache(in root: URL) -> URL {
        if root.standardizedFileURL == Library.root.standardizedFileURL {
            return home.appendingPathComponent("lazy_cache", isDirectory: true)
        }
        return root.appendingPathComponent("lazy_cache", isDirectory: true)
    }

    /// The VM folder <root>/<name>/, or else the disposable clone <name>.
    static func bundle(named name: String, in root: URL) -> VMBundle {
        let folder = VMBundle(url: root.appendingPathComponent(name, isDirectory: true))
        if !folder.exists, root.standardizedFileURL == Library.root.standardizedFileURL,
           DisposableRegistry.shared.settings(name) != nil {
            return disposableBundle(named: name, in: root)
        }
        return folder
    }

    static func disposableBundle(named name: String, in root: URL) -> VMBundle {
        VMBundle(url: lazyCache(in: root).appendingPathComponent(name, isDirectory: true), isDisposableClone: true)
    }

    /// Names that would clash with lazy_cache's own entries.
    static func validateDisposable(name: String) throws {
        try validate(name: name)
        guard name != "clones", !name.hasPrefix("cache-") else {
            throw MacVMError("\"\(name)\" is reserved for disposable clones' cache")
        }
    }

    /// A VM folder (or anything else) or a disposable clone has this name.
    static func nameTaken(_ name: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
            || (root.standardizedFileURL == Library.root.standardizedFileURL && DisposableRegistry.shared.settings(name) != nil)
    }

    static func validate(name: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !name.isEmpty, !name.hasPrefix("."), name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MacVMError("VM names may use letters, digits, '.', '_' and '-' (got \"\(name)\")")
        }
    }

    static func all() -> [VMBundle] { all(in: root) }

    /// VM folders and disposable clones, by name.
    static func all(in root: URL) -> [VMBundle] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { VMBundle(url: $0) }
            .filter { $0.exists }
        let names = Set(folders.map(\.name))
        let defs = root.standardizedFileURL != Library.root.standardizedFileURL ? [] : DisposableRegistry.shared.names()
            .filter { !names.contains($0) }
            .map { disposableBundle(named: $0, in: root) }
        return (folders + defs).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
