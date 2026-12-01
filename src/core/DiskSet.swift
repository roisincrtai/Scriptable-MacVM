import Foundation
import Virtualization

/// The VM's qcow2 disks (disk0.qcow2, disk1.qcow2, …), opened by macvm's
/// own qcow2 engine and served to Virtualization.framework through a
/// private NBD socket in the VM folder.  Lives exactly as long as the VM
/// (or installer) that uses it.
final class DiskSet {
    let bundle: VMBundle
    /// The qcow2 disks (none for a disposable clone).
    let images: [QCOW2Disk]
    /// A disposable clone's cached snapshot disks.
    let disposable: DisposableStorage?
    /// Disks from external NBD servers, attached after the qcow2 disks.
    let external: [NBDDiskRecord]
    /// File and RAM disks macvm owns, attached last.
    let extra: ExtraDiskSet
    private let server: NBDServer
    private let diskCount: Int
    private let clientEvents = NBDClientEvents()
    /// Called (on a server thread) for disk I/O errors.
    var onError: ((String) -> Void)? {
        didSet { server.onError = onError; clientEvents.onError = onError }
    }

    init(bundle: VMBundle, settings: VMSettings) throws {
        self.bundle = bundle
        var exports: [String: BlockDevice] = [:]
        if settings.disposable != nil {
            let storage = try DisposableStorage(bundle: bundle, settings: settings)
            disposable = storage
            images = []
            for (i, d) in storage.disks.enumerated() { exports["disk\(i)"] = d }
        } else {
            let images = try bundle.openDisks(settings)
            self.images = images
            disposable = nil
            for (i, img) in images.enumerated() { exports["disk\(i)"] = img }
        }
        self.external = settings.nbdDisks ?? []
        let diskCount = exports.count
        let extra: ExtraDiskSet
        do { extra = try ExtraDiskSet(bundle: bundle, settings: settings) } catch {
            disposable?.close()
            throw error
        }
        for (label, r) in extra.ram { exports[ExtraDiskSet.exportName(label)] = r }
        self.extra = extra
        server = NBDServer(path: bundle.nbdSocketPath, exports: exports, defaultExport: "disk0")
        self.diskCount = diskCount
        do { try server.start() } catch {
            disposable?.close()
            extra.close()
            throw error
        }
    }

    deinit {
        close()
    }

    /// One virtio block device per disk, disk0 first (the boot disk), then
    /// the external NBD disks.
    func storageDevices() throws -> [VZStorageDeviceConfiguration] {
        let own: [VZStorageDeviceConfiguration] = try (0..<diskCount).map { i in
            let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                url: server.url(for: "disk\(i)"),
                timeout: 10,
                isForcedReadOnly: false,
                synchronizationMode: .full)
            attachment.delegate = clientEvents
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        let ext: [VZStorageDeviceConfiguration] = try external.map { d in
            guard let url = URL(string: d.url) else { throw MacVMError("bad NBD URL \(d.url)") }
            if url.isFileURL {
                // A raw image file on the host, attached directly (no server).
                guard FileManager.default.fileExists(atPath: url.path) else { throw MacVMError("disk image \(url.path) is missing") }
                let attachment = try VZDiskImageStorageDeviceAttachment(
                    url: url, readOnly: d.readOnly, cachingMode: .uncached, synchronizationMode: .full)
                return VZVirtioBlockDeviceConfiguration(attachment: attachment)
            }
            let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                url: url, timeout: 10, isForcedReadOnly: d.readOnly, synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        return own + ext + (try extra.storageDevices(server: server, events: clientEvents))
    }

    func flush() throws {
        for img in images { try img.flush() }
    }

    /// Stops serving; a disposable clone's changes are dropped here.
    func close() {
        server.stop()
        for img in images { try? img.flush() }
        disposable?.close()
        extra.close()
    }
}

/// The framework's NBD client reports here when it gives up on a disk (the
/// guest then gets I/O errors for it until the VM restarts).
private final class NBDClientEvents: NSObject, VZNetworkBlockDeviceStorageDeviceAttachmentDelegate {
    var onError: ((String) -> Void)?

    func attachment(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment, didEncounterError error: Error) {
        onError?("NBD client (Virtualization) stopped using \(attachment.url.path): \(error.localizedDescription)")
    }

    func attachmentWasConnected(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment) {}
}
