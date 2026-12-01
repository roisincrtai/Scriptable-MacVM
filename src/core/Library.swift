import Foundation

/// Where VMs live: $MACVM_HOME, or ~/Documents/macvm.
enum Library {
    static var root: URL {
        if let custom = ProcessInfo.processInfo.environment["MACVM_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("macvm", isDirectory: true)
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

    /// <root>/lazy_cache: everything a disposable clone has on disk.
    static func lazyCache(in root: URL) -> URL { root.appendingPathComponent("lazy_cache", isDirectory: true) }
    /// Definitions of disposable clones: <root>/lazy_cache/clones/<name>.yaml.
    static func definitions(in root: URL) -> URL { lazyCache(in: root).appendingPathComponent("clones", isDirectory: true) }

    /// The VM folder <root>/<name>/, or else the disposable clone <name>.
    static func bundle(named name: String, in root: URL) -> VMBundle {
        let folder = VMBundle(url: root.appendingPathComponent(name, isDirectory: true))
        if !folder.exists, FileManager.default.fileExists(atPath: definitions(in: root).appendingPathComponent(name + ".yaml").path) {
            return disposableBundle(named: name, in: root)
        }
        return folder
    }

    static func disposableBundle(named name: String, in root: URL) -> VMBundle {
        VMBundle(url: lazyCache(in: root).appendingPathComponent(name, isDirectory: true),
                 definitionURL: definitions(in: root).appendingPathComponent(name + ".yaml"))
    }

    /// Names that would clash with lazy_cache's own entries.
    static func validateDisposable(name: String) throws {
        try validate(name: name)
        guard name != "clones", !name.hasPrefix("cache-") else {
            throw MacVMError("\"\(name)\" is reserved for disposable clones' cache")
        }
    }

    /// Removes lazy_cache/clones (and lazy_cache) once nothing is left in them.
    static func removeEmptyDefinitions(in root: URL) {
        rmdir(definitions(in: root).path)
        rmdir(lazyCache(in: root).path)
    }

    /// A VM folder (or anything else) or a disposable clone has this name.
    static func nameTaken(_ name: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
            || FileManager.default.fileExists(atPath: definitions(in: root).appendingPathComponent(name + ".yaml").path)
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
        let defs = ((try? FileManager.default.contentsOfDirectory(atPath: definitions(in: root).path)) ?? [])
            .filter { $0.hasSuffix(".yaml") && !$0.hasPrefix(".") }
            .map { String($0.dropLast(5)) }
            .filter { !names.contains($0) }
            .map { disposableBundle(named: $0, in: root) }
        return (folders + defs).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
