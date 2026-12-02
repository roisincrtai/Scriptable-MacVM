import AppKit
import Foundation
import MacVMWire

/// Serves the app control socket (see AppProtocol.swift).  Requests run on
/// the main queue against the same LibraryModel/VMController objects the UI
/// uses, so every automated action shows up in the window immediately.
final class AppServer {
    private let library: LibraryModel
    private var server: UnixServer?

    init(library: LibraryModel) {
        self.library = library
    }

    func start() {
        let path = Library.appSocketPath
        if AppClient.isAppRunning {
            log("another MacVM instance already serves \(path); automation goes there")
            return
        }
        try? FileManager.default.createDirectory(at: Library.root, withIntermediateDirectories: true)
        let server = UnixServer(path: path) { [weak self] fd in self?.serve(fd) }
        do {
            try server.start()
            self.server = server
        } catch {
            log("app control socket: \(error)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    private func serve(_ fd: Int32) {
        let client = LineChannel(fd: fd)
        guard let request = try? client.receive(AppRequest.self) else { return }
        let done = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        DispatchQueue.main.async {
            self.handle(request) { reply in
                box.reply = reply
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + 3600)
        try? client.send(box.reply ?? AppReply(ok: false, message: "timed out"))
    }

    // MARK: Main-queue handlers

    private func handle(_ r: AppRequest, _ reply: @escaping (AppReply) -> Void) {
        func fail(_ error: Error) { reply(AppReply(ok: false, message: "\(error)")) }
        func ok(_ message: String) { reply(AppReply(ok: true, message: message, vms: library.summaries())) }

        library.refresh()
        if r.cmd == .ping { return reply(AppReply(ok: true, message: "MacVM app pid \(getpid())")) }
        if r.cmd == .list { return reply(AppReply(ok: true, vms: library.summaries())) }
        if r.cmd == .disposables { return reply(AppReply(ok: true, disposables: DisposableRegistry.shared.all)) }

        if r.cmd == .quit {
            // Refused while VMs run (other people's VMs may be among them),
            // unless forced: then they are powered off, as at any quit.
            let busy = library.controllers.filter { $0.isRunningHere || $0.isInstalling }
            if !busy.isEmpty && r.force != true {
                return fail(MacVMError("\(busy.count) VM\(busy.count == 1 ? " is" : "s are") running (\(busy.map(\.name).joined(separator: ", "))): "
                    + "stop \(busy.count == 1 ? "it" : "them") first, or quit with --force to power \(busy.count == 1 ? "it" : "them") off"))
            }
            reply(AppReply(ok: true, message: "quitting Scriptable MacVM (pid \(getpid()))"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                AppDelegate.quitWithoutAsking = true
                NSApp.terminate(nil)
            }
            return
        }
        if r.cmd == .networkShow { return reply(AppReply(ok: true, message: NetworkReport.text())) }
        if r.cmd == .networkSet {
            guard let config = r.networkConfig else { return fail(MacVMError("missing network settings")) }
            do { return ok(try library.applyNetwork(config)) } catch { return fail(error) }
        }

        guard let name = r.name, !name.isEmpty else { return fail(MacVMError("missing VM name")) }

        if r.cmd == .create {
            var options = InstallOptions()
            if let spec = r.install {
                if let v = spec.cpus { options.cpus = v }
                if let v = spec.memoryGB { options.memoryGB = UInt64(v) }
                if let v = spec.diskGB { options.diskGB = UInt64(v) }
                if let p = spec.ipsw { options.ipsw = URL(fileURLWithPath: (p as NSString).expandingTildeInPath) }
                options.force = spec.force ?? false
            }
            do {
                try library.create(name: name, options: options)
                return ok("installing \(name) — follow progress with `macvm list`")
            } catch { return fail(error) }
        }

        guard let c = library.controller(named: name) else {
            return fail(MacVMError("no VM named \(name) in \(Library.root.path)"))
        }
        library.selection = c.id

        switch r.cmd {
        case .clone:
            guard let snap = r.snapshot, let newName = r.newName else { return fail(MacVMError("clone needs a snapshot and a new name")) }
            do {
                let disposable = r.disposable ?? false
                try library.clone(c, snapshot: snap, name: newName, hostname: r.hostname, disposable: disposable)
                ok(disposable ? "disposable clone \(newName) of \(name) at \"\(snap)\" (in memory only)"
                              : "linked clone \(newName) of \(name) at \"\(snap)\"")
            } catch { fail(error) }
        case .diskAddExtra:
            guard let d = r.extraDisk else { return fail(MacVMError("missing disk")) }
            do {
                try c.addExtraDisk(kind: d.kind, bytes: d.bytes, label: d.label.isEmpty ? nil : d.label)
                let added = c.settings?.extraDiskList.last
                ok("added \(d.kind.rawValue) disk \(added?.label ?? d.label) (\(formatBytes(d.bytes))); in the guest from the next start"
                   + " (Linux: /dev/disk/by-id/virtio-\(added?.label ?? d.label))")
            } catch { fail(error) }
        case .diskAttach:
            guard let d = r.attach else { return fail(MacVMError("missing disk")) }
            do {
                let rec = try c.attachDisk(url: d.url, readOnly: d.readOnly, label: d.label)
                let what = URL(string: rec.url).map { $0.isFileURL ? $0.path : rec.url } ?? rec.url
                ok("attached \(what) as \(rec.label ?? "?")\(rec.readOnly ? " (read-only)" : ""); in the guest from the next start"
                   + " (Linux: /dev/disk/by-id/virtio-\(rec.label ?? "?"))"
                   + (c.bundle.isDisposableClone ? "; recorded in memory only, the image is never deleted" : ""))
            } catch { fail(error) }
        case .diskDetach:
            guard let spec = r.detach else { return fail(MacVMError("missing disk")) }
            do {
                let rec = try c.detachDisk(spec)
                ok("detached \(rec.label ?? URL(string: rec.url)?.path ?? rec.url)")
            } catch { fail(error) }
        case .diskRemoveExtra:
            guard let d = r.extraDisk else { return fail(MacVMError("missing disk")) }
            do { try c.removeExtraDisk(d.label); ok("removed disk \(d.label)") } catch { fail(error) }
        case .delete:
            do { try library.delete(c); ok("deleted \(name)") } catch { fail(error) }
        case .rename:
            guard let newName = r.newName else { return fail(MacVMError("missing new name")) }
            do { try library.rename(c, to: newName); ok("renamed \(name) to \(newName)") } catch { fail(error) }
        case .snapshotRename:
            guard let snap = r.snapshot, let newName = r.newName else { return fail(MacVMError("missing snapshot or new name")) }
            do { try c.renameSnapshot(snap, to: newName); ok("renamed snapshot \(snap) to \(newName)") } catch { fail(error) }
        case .start:
            c.note("automation: start\(r.recovery == true ? " (Recovery)" : "")\(r.snapshot.map { " resuming \($0)" } ?? "")")
            c.start(recovery: r.recovery ?? false, resumingSnapshot: r.snapshot, debug: r.debug ?? false) { error in
                if let error { fail(MacVMError(explainStartError(error, bundle: c.bundle))) } else { ok("\(name) started") }
            }
        case .stop:
            ok(c.stop(force: r.force ?? false))
        case .show:
            // Automation: open the display without taking the person's focus.
            if c.isRunningHere { c.showDisplay(activate: false) }
            ok("showing \(name)")
        case .snapshotSave:
            guard let snap = r.snapshot else { return fail(MacVMError("missing snapshot name")) }
            c.saveSnapshot(name: snap, live: r.live ?? c.isRunningHere, force: r.force ?? false) { result in
                switch result {
                case .success(let m): ok(m)
                case .failure(let e): fail(e)
                }
            }
        case .snapshotRestore:
            guard let snap = r.snapshot else { return fail(MacVMError("missing snapshot name")) }
            do { ok(try c.restoreSnapshot(snap)) } catch { fail(error) }
        case .snapshotDelete:
            guard let snap = r.snapshot else { return fail(MacVMError("missing snapshot name")) }
            do { try c.deleteSnapshot(snap); ok("deleted \(snap)") } catch { fail(error) }
        case .set:
            guard let change = r.hardware else { return fail(MacVMError("nothing to change")) }
            // A display-only change is allowed while running (applied live).
            if change.cpus == nil, change.memoryGB == nil, let w = change.displayWidth, let h = change.displayHeight {
                do { ok(try c.setDisplay(width: w, height: h)) } catch { fail(error) }
                return
            }
            do { ok(try c.setHardware(change)) } catch { fail(error) }
        case .setNetwork:
            guard let net = r.network else { return fail(MacVMError("nothing to change")) }
            do { ok(try c.setNetwork(net)) } catch { fail(error) }
        case .compact:
            c.compact { result in
                switch result {
                case .success(let m): ok(m)
                case .failure(let e): fail(e)
                }
            }
        case .discardState:
            do { try c.discardSuspended(); ok("saved state of \(name) discarded") } catch { fail(error) }
        case .addDisk:
            do { ok("added disk\(try c.addDisk(gigabytes: r.diskGB ?? 0)).qcow2") } catch { fail(error) }
        case .shareAdd:
            do { ok(try c.addShare(spec: r.share ?? "")) } catch { fail(error) }
        case .shareRemove:
            do { try c.removeShare(r.share ?? ""); ok("removed share \(r.share ?? "")") } catch { fail(error) }
        case .ping, .list, .create, .networkShow, .networkSet, .disposables, .quit:
            break
        }
    }
}

private final class ReplyBox: @unchecked Sendable {
    var reply: AppReply?
}
