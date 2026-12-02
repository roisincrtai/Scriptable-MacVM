import Darwin
import Foundation

/// macvm's log files, all under <library>/logs:
///
///     app.log              the app's messages (`log(_:)`)
///     run.log              `macvm run` processes' messages
///     <vm>/console.log     the VM's serial console (previous boots: .1, .2)
///     <vm>/activity.log    the VM's activity log, as shown in the app
///
/// Every file is capped at 10 MB: when full it becomes NAME.1 (NAME.1
/// becomes NAME.2, and so on; three generations are kept).  A disposable
/// clone writes nothing outside lazy_cache: its console log is in its
/// runtime folder there, and its activity log only in the app's memory.
enum LogFiles {
    static let cap: UInt64 = 10 << 20
    static let generations = 3
    private static let lock = NSLock()
    /// The process's own log file (the app or `macvm run`), if any.
    private static var processLogURL: URL?

    static func setProcessLog(_ url: URL?) {
        lock.lock(); processLogURL = url; lock.unlock()
    }

    static var processLog: URL? {
        lock.lock(); defer { lock.unlock() }
        return processLogURL
    }

    /// Shifts NAME → NAME.1 → NAME.2 …, dropping the oldest.
    static func rotate(_ url: URL) {
        let fm = FileManager.default
        let path = url.path
        try? fm.removeItem(atPath: "\(path).\(generations - 1)")
        if generations > 2 {
            for i in stride(from: generations - 2, through: 1, by: -1) {
                if fm.fileExists(atPath: "\(path).\(i)") { rename("\(path).\(i)", "\(path).\(i + 1)") }
            }
        }
        if fm.fileExists(atPath: path) { rename(path, "\(path).1") }
    }

    /// Appends, rotating first when the file would pass the cap.
    static func append(_ data: Data, to url: URL) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64) ?? 0
        if size > 0 && size + UInt64(data.count) > cap { rotate(url) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        writeFD(fd, data)
        close(fd)
    }

    static func appendLine(_ text: String, to url: URL) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        append(Data("\(stamp) \(text)\n".utf8), to: url)
    }
}

extension VMBundle {
    /// Where this VM's log files are: <library>/logs/<name>, or, for a
    /// disposable clone, its runtime folder in lazy_cache.
    var logsURL: URL {
        isDisposableClone ? url : Library.logsDirectory.appendingPathComponent(name, isDirectory: true)
    }
    var consoleLogURL: URL { logsURL.appendingPathComponent("console.log") }
    var activityLogURL: URL { logsURL.appendingPathComponent("activity.log") }
}

/// Carries a VM's serial console into its console.log through a pipe, so
/// the file can be capped and rotated while the VM runs.  One per running
/// VM; `finish` closes the pipe when the VM stops.
final class ConsoleRelay {
    private static let lock = NSLock()
    private static var active: [String: ConsoleRelay] = [:]

    private let writer: FileHandle

    private init(writer: FileHandle) { self.writer = writer }

    /// The handle the VM writes its console to.  The previous boots' logs
    /// move to console.log.1, .2.
    static func start(for bundle: VMBundle) -> FileHandle? {
        let url = bundle.consoleLogURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Console logs of earlier versions sat in the VM folder.
        if !bundle.isDisposableClone {
            for old in ["console.log.1", "console.log"] {
                let from = bundle.url.appendingPathComponent(old)
                if fm.fileExists(atPath: from.path) {
                    let to = url.deletingLastPathComponent().appendingPathComponent(old)
                    if !fm.fileExists(atPath: to.path) { rename(from.path, to.path) } else { try? fm.removeItem(at: from) }
                }
            }
        }
        if fm.fileExists(atPath: url.path) { LogFiles.rotate(url) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        let readFD = fds[0]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        let writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: false)
        let relay = ConsoleRelay(writer: writer)
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = buf.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
                if n > 0 { LogFiles.append(Data(buf[0..<n]), to: url); continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
            Darwin.close(readFD)
        }
        lock.lock()
        let old = active.updateValue(relay, forKey: bundle.url.path)
        lock.unlock()
        old?.close()
        return writer
    }

    /// The VM stopped: end its relay.
    static func finish(for bundle: VMBundle) {
        lock.lock()
        let r = active.removeValue(forKey: bundle.url.path)
        lock.unlock()
        r?.close()
    }

    private func close() {
        Darwin.close(writer.fileDescriptor)
    }
}

extension Library {
    /// Removes what macvm left in tmp/macvm (only there; downloads in
    /// progress are kept, they resume).  Called when the app launches.
    static func cleanTmp() {
        let fm = FileManager.default
        let dir = tmpDirectory
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name != "downloads" {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
