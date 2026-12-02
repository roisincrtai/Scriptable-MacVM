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
    /// Attached disks macvm does not own (image files, external NBD
    /// servers), after the qcow2 disks.
    let external: [NBDDiskRecord]
    /// Those image files, claimed for this run (one read-write user at a time).
    private let imageClaims: ExternalImageClaims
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
        let claims = try ExternalImageClaims(bundle: bundle, records: settings.nbdDisks ?? [])
        imageClaims = claims
        var exports: [String: BlockDevice] = [:]
        if settings.disposable != nil {
            let storage: DisposableStorage
            do { storage = try DisposableStorage(bundle: bundle, settings: settings) } catch {
                claims.release()
                throw error
            }
            disposable = storage
            images = []
            for (i, d) in storage.disks.enumerated() { exports["disk\(i)"] = d }
        } else {
            let images: [QCOW2Disk]
            do { images = try bundle.openDisks(settings) } catch {
                claims.release()
                throw error
            }
            self.images = images
            disposable = nil
            for (i, img) in images.enumerated() { exports["disk\(i)"] = img }
        }
        self.external = settings.nbdDisks ?? []
        let diskCount = exports.count
        let extra: ExtraDiskSet
        do { extra = try ExtraDiskSet(bundle: bundle, settings: settings) } catch {
            disposable?.close()
            claims.release()
            throw error
        }
        for (label, r) in extra.ram { exports[ExtraDiskSet.exportName(label)] = r }
        self.extra = extra
        server = NBDServer(path: bundle.nbdSocketPath, exports: exports, defaultExport: "disk0")
        self.diskCount = diskCount
        do { try server.start() } catch {
            disposable?.close()
            extra.close()
            claims.release()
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
            let dev: VZVirtioBlockDeviceConfiguration
            if url.isFileURL {
                // A raw image file on the host, attached directly (no server).
                guard FileManager.default.fileExists(atPath: url.path) else { throw MacVMError("disk image \(url.path) is missing") }
                let attachment = try VZDiskImageStorageDeviceAttachment(
                    url: url, readOnly: d.readOnly, cachingMode: .uncached, synchronizationMode: .full)
                dev = VZVirtioBlockDeviceConfiguration(attachment: attachment)
            } else {
                let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                    url: url, timeout: 10, isForcedReadOnly: d.readOnly, synchronizationMode: .full)
                dev = VZVirtioBlockDeviceConfiguration(attachment: attachment)
            }
            if let label = d.label { dev.blockDeviceIdentifier = label }
            return dev
        }
        return own + ext + (try extra.storageDevices(server: server, events: clientEvents))
    }

    func flush() throws {
        for img in images { try img.flush() }
    }

    /// Stops serving; a disposable clone's changes are dropped here.
    /// Attached image files are left as they are (macvm does not own them).
    func close() {
        server.stop()
        for img in images { try? img.flush() }
        disposable?.close()
        extra.close()
        imageClaims.release()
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
