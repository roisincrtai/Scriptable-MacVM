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

    /// A name ("test") maps to <root>/test/; anything containing "/" is a path.
    static func bundle(_ nameOrPath: String) -> VMBundle {
        if nameOrPath.contains("/") {
            return VMBundle(url: URL(fileURLWithPath: (nameOrPath as NSString).expandingTildeInPath,
                                     isDirectory: true).standardizedFileURL)
        }
        return VMBundle(url: root.appendingPathComponent(nameOrPath, isDirectory: true))
    }

    static func validate(name: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !name.isEmpty, !name.hasPrefix("."), name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MacVMError("VM names may use letters, digits, '.', '_' and '-' (got \"\(name)\")")
        }
    }

    static func all() -> [VMBundle] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { VMBundle(url: $0) }
            .filter { $0.exists }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
