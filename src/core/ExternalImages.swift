import Darwin
import Foundation

/// Raw disk images on the host that a VM uses but macvm does not own
/// (`disk attach PATH`).  macvm never creates, empties or deletes them: not
/// when the VM stops, not when it is deleted, not when the app quits.  Only
/// the attachment record goes (with the VM, or with a disposable clone when
/// it stops).
enum ExternalImages {
    /// The canonical path of an image for `disk attach`: an existing regular
    /// file (symbolic links resolved) whose size is a non-zero multiple of
    /// 512, outside every VM folder and outside lazy_cache.
    static func resolve(_ path: String, library: URL = Library.root) throws -> URL {
        let url = try canonicalExisting(path)
        try check(url, library: library)
        return url
    }

    /// `path` (~ expanded, relative to the current directory) with every
    /// symbolic link resolved; it must exist.
    static func canonicalExisting(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
        guard let real = realpath(absolute, nil) else {
            throw MacVMError("\(absolute): \(String(cString: strerror(errno))) (create an image with mkfile -n SIZE PATH)")
        }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real))
    }

    /// Checks an image (attach, and again before every start): a regular
    /// file, sized for a block device, not inside a VM folder or lazy_cache.
    static func check(_ url: URL, library: URL = Library.root) throws {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            throw MacVMError("disk image \(url.path): \(String(cString: strerror(errno)))")
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            throw MacVMError("\(url.path) is not a regular file (create an image with mkfile -n SIZE PATH)")
        }
        guard st.st_size > 0, st.st_size % 512 == 0 else {
            throw MacVMError("\(url.path): size must be a non-zero multiple of 512 bytes")
        }
        if let place = protectedPlace(of: url, library: library) {
            throw MacVMError("\(url.path) is inside \(place), where macvm keeps (and deletes) its own files: use an image outside the VM folders and lazy_cache")
        }
    }

    /// The VM folder or lazy_cache that holds `url` (canonical), if any.
    static func protectedPlace(of url: URL, library: URL) -> String? {
        let cacheURL = Library.lazyCache(in: library)
        let cache = ((try? canonicalExisting(cacheURL.path)) ?? cacheURL.standardizedFileURL).path
        var dir = url.deletingLastPathComponent()
        while dir.path != "/" && !dir.path.isEmpty {
            if dir.path == cache { return "lazy_cache (\(cache))" }
            if VMBundle(url: dir).exists { return "the VM folder \(dir.path)" }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// The file a disk record refers to, if it is an image (not NBD).
    static func fileURL(_ record: NBDDiskRecord) -> URL? {
        guard let u = URL(string: record.url), u.isFileURL else { return nil }
        return u
    }

    struct FileID: Hashable {
        var device: Int32
        var inode: UInt64

        init?(_ url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            device = st.st_dev
            inode = st.st_ino
        }
    }
}

/// The attached images of one run, claimed before the VM starts: an image
/// in use read-write by a running VM cannot be used by another one, and an
/// image in use read-only can be shared read-only only.  Within this
/// process (normally the app, which runs every VM) the claims say exactly
/// which VM has the image; for other processes, the lock the
/// Virtualization framework holds on an open image file shows it is in use.
final class ExternalImageClaims {
    private struct Claim {
        var token: UUID
        var owner: String
        var path: String
        var readOnly: Bool
    }

    private static let lock = NSLock()
    private static var claims: [ExternalImages.FileID: [Claim]] = [:]

    private let token = UUID()
    private var held: [ExternalImages.FileID] = []

    init(bundle: VMBundle, records: [NBDDiskRecord]) throws {
        do {
            for r in records {
                guard let url = ExternalImages.fileURL(r) else { continue }
                try ExternalImages.check(url, library: bundle.libraryRoot)
                guard let id = ExternalImages.FileID(url) else { throw MacVMError("disk image \(url.path) is missing") }
                try claim(id, url: url, owner: bundle.name, readOnly: r.readOnly)
            }
        } catch {
            release()
            throw error
        }
    }

    deinit { release() }

    private func claim(_ id: ExternalImages.FileID, url: URL, owner: String, readOnly: Bool) throws {
        ExternalImageClaims.lock.lock()
        defer { ExternalImageClaims.lock.unlock() }
        let others = ExternalImageClaims.claims[id] ?? []
        if let c = others.first(where: { !readOnly || !$0.readOnly }) {
            let who = c.token == token ? "\(owner) itself (attached twice)" : c.owner
            throw MacVMError("disk image \(url.path) is in use by \(who) (\(c.readOnly ? "read-only" : "read-write")): "
                + "an image can be attached read-write to only one running VM at a time (read-only to several); stop \(c.owner) first")
        }
        // Another process (a `macvm run`) may have it open: the framework
        // locks an image file while a VM uses it (shared when read-only).
        if !ExternalImageClaims.lockIsFree(url, readOnly: readOnly) {
            throw MacVMError("disk image \(url.path) is in use by a VM running in another process: "
                + "an image can be attached read-write to only one running VM at a time (read-only to several)")
        }
        ExternalImageClaims.claims[id, default: []].append(Claim(token: token, owner: owner, path: url.path, readOnly: readOnly))
        held.append(id)
    }

    /// Whether the lock this VM's use would need can be had now.  Retried
    /// briefly: a VM that has just stopped may not have closed it yet.
    private static func lockIsFree(_ url: URL, readOnly: Bool) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return true }          // check() reported real problems already
        defer { close(fd) }
        for attempt in 0..<10 {
            if flock(fd, (readOnly ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
                return true
            }
            if attempt < 9 { usleep(300_000) }
        }
        return false
    }

    /// Gives the claims back (the VM stopped).
    func release() {
        ExternalImageClaims.lock.lock()
        defer { ExternalImageClaims.lock.unlock() }
        for id in held {
            ExternalImageClaims.claims[id]?.removeAll { $0.token == token }
            if ExternalImageClaims.claims[id]?.isEmpty == true { ExternalImageClaims.claims[id] = nil }
        }
        held = []
    }
}
