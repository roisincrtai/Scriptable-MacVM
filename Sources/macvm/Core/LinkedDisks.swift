import Darwin
import Foundation

/// One VM's view of a qcow2 image: the image's own (active) disk, or a
/// linked clone's head inside its base VM's image.  Snapshot names are the
/// VM's own; a clone's are stored in the image as "<head>@<name>".
final class QCOW2Disk {
    let image: QCOW2Image
    /// nil: the image's active disk; otherwise the linked clone's head.
    let head: String?

    init(image: QCOW2Image, head: String?) {
        self.image = image
        self.head = head
    }

    var url: URL { image.url }
    var size: UInt64 { image.size }
    var readOnly: Bool { image.readOnly }
    var clusterSize: Int { image.clusterSize }

    func read(into buffer: UnsafeMutableRawPointer, offset: UInt64, length: Int) throws {
        try image.read(into: buffer, offset: offset, length: length, head: head)
    }

    func write(from buffer: UnsafeRawPointer, offset: UInt64, length: Int) throws {
        try image.write(from: buffer, offset: offset, length: length, head: head)
    }

    func discard(offset: UInt64, length: UInt64, zeroPartial: Bool) throws {
        try image.discard(offset: offset, length: length, zeroPartial: zeroPartial, head: head)
    }

    func flush() throws { try image.flush() }

    /// The image's entry name for this VM's snapshot `name`.
    func entryName(_ name: String) -> String { head.map { "\($0)@\(name)" } ?? name }

    func hasSnapshot(_ name: String) -> Bool { image.hasEntry(entryName(name)) }
    func createSnapshot(_ name: String) throws { try image.createSnapshot(name: entryName(name), head: head) }
    func revert(to name: String) throws { try image.revert(to: entryName(name), head: head) }
    func deleteSnapshot(_ name: String) throws { try image.deleteSnapshot(name: entryName(name)) }
    func renameSnapshot(_ old: String, to new: String) throws { try image.renameEntry(entryName(old), to: entryName(new)) }
}

/// One QCOW2Image per image file per process.  A base VM and its running
/// linked clones all write the same file, so they must share one instance
/// (one set of refcounts and allocation state).  A lock file next to the
/// image keeps a second process from opening it at the same time.
enum DiskRegistry {
    private final class Weak { weak var image: QCOW2Image?; init(_ i: QCOW2Image) { image = i } }
    private static let lock = NSLock()
    private static var instances: [String: Weak] = [:]

    static func image(_ url: URL) throws -> QCOW2Image {
        lock.lock(); defer { lock.unlock() }
        let path = url.standardizedFileURL.path
        if let existing = instances[path]?.image { return existing }
        let lockPath = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw MacVMError("cannot open \(lockPath): \(String(cString: strerror(errno)))") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let pid = (try? String(contentsOfFile: lockPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
            close(fd)
            throw MacVMError("\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent) is in use by another process (pid \(pid))")
        }
        ftruncate(fd, 0)
        let text = "\(getpid())\n"
        _ = text.withCString { write(fd, $0, strlen($0)) }
        let image: QCOW2Image
        do { image = try QCOW2Image(url: url) } catch {
            close(fd)
            throw error
        }
        image.registryLockFD = fd
        instances[path] = Weak(image)
        return image
    }
}
