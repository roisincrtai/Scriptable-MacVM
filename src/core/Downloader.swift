import Foundation

/// macvm's own resumable HTTP downloader.
///
/// Streams the body straight to `<library>/tmp/macvm/downloads/NAME.download`,
/// resumes an interrupted download
/// with an HTTP Range request, verifies the final size against the server's
/// length, then renames the file into place.  Callbacks arrive on the main
/// queue.
final class Downloader: NSObject, URLSessionDataDelegate {
    let source: URL
    let destination: URL
    /// In progress in <library>/tmp/macvm/downloads (resumable), then moved into place.
    var partialURL: URL {
        let dir = Library.tmpDirectory.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(destination.lastPathComponent + ".download")
    }

    /// (bytes on disk, total bytes or -1 when unknown)
    var onProgress: ((Int64, Int64) -> Void)?
    var onFinish: ((Error?) -> Void)?

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var total: Int64 = -1
    private var resumedFrom: Int64 = 0
    private var failure: Error?
    private var lastReport = Date.distantPast
    private var retries = 0
    private var alreadyComplete = false
    private static let maxRetries = 5

    init(from source: URL, to destination: URL) {
        self.source = source
        self.destination = destination
    }

    func start() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        begin()
    }

    /// Stops; the partial file stays for a later resume.
    func cancel() {
        failure = MacVMError("download cancelled")
        task?.cancel()
    }

    private func begin() {
        failure = nil
        alreadyComplete = false
        let fm = FileManager.default
        if !fm.fileExists(atPath: partialURL.path) {
            fm.createFile(atPath: partialURL.path, contents: nil)
        }
        resumedFrom = (try? fm.attributesOfItem(atPath: partialURL.path)[.size] as? Int64) ?? 0
        written = resumedFrom
        var request = URLRequest(url: source)
        if resumedFrom > 0 {
            request.setValue("bytes=\(resumedFrom)-", forHTTPHeaderField: "Range")
        }
        let task = session!.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = MacVMError("not an HTTP response")
            return completionHandler(.cancel)
        }
        do {
            let fh = try FileHandle(forWritingTo: partialURL)
            switch http.statusCode {
            case 206:                                   // resuming
                try fh.seekToEnd()
                total = parseTotal(http) ?? (resumedFrom + http.expectedContentLength)
            case 200:                                   // full body (fresh, or server ignored Range)
                try fh.truncate(atOffset: 0)
                written = 0
                total = http.expectedContentLength
            case 416:                                   // already have it all
                total = resumedFrom
                alreadyComplete = true
                try fh.close()
                return completionHandler(.cancel)
            default:
                try fh.close()
                failure = MacVMError("download failed: HTTP \(http.statusCode)")
                return completionHandler(.cancel)
            }
            handle = fh
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        if Date().timeIntervalSince(lastReport) > 0.5 {
            lastReport = Date()
            onProgress?(written, total)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil

        if let failure {                               // our own decision: no retry
            session.invalidateAndCancel()
            return onFinish?(failure) ?? ()
        }
        if let error, !alreadyComplete {
            // Network hiccup: resume from what is on disk.
            if retries < Downloader.maxRetries {
                retries += 1
                log("download interrupted (\(error.localizedDescription)); resuming (\(retries)/\(Downloader.maxRetries))")
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(retries * 2)) { self.begin() }
                return
            }
            session.invalidateAndCancel()
            return onFinish?(error) ?? ()
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: partialURL.path)[.size] as? Int64) ?? -1
        if total > 0 && size != total {
            if retries < Downloader.maxRetries {
                retries += 1
                DispatchQueue.main.async { self.begin() }
                return
            }
            session.invalidateAndCancel()
            return onFinish?(MacVMError("download incomplete: \(size) of \(total) bytes")) ?? ()
        }
        onProgress?(size, size)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: partialURL, to: destination)
            session.finishTasksAndInvalidate()
            onFinish?(nil)
        } catch {
            session.invalidateAndCancel()
            onFinish?(error)
        }
    }

    /// Total length from "Content-Range: bytes a-b/total".
    private func parseTotal(_ http: HTTPURLResponse) -> Int64? {
        guard let range = http.value(forHTTPHeaderField: "Content-Range"),
              let slash = range.lastIndex(of: "/") else { return nil }
        return Int64(range[range.index(after: slash)...])
    }
}
