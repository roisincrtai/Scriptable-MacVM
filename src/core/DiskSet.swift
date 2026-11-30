import Foundation
import Virtualization

/// The VM's qcow2 disks (disk0.qcow2, disk1.qcow2, …), opened by macvm's
/// own qcow2 engine and served to Virtualization.framework through a
/// private NBD socket in the VM folder.  Lives exactly as long as the VM
/// (or installer) that uses it.
final class DiskSet {
    let bundle: VMBundle
    let images: [QCOW2Disk]
    /// Disks from external NBD servers, attached after the qcow2 disks.
    let external: [NBDDiskRecord]
    private let server: NBDServer
    /// Called (on a server thread) for disk I/O errors.
    var onError: ((String) -> Void)? {
        didSet { server.onError = onError }
    }

    init(bundle: VMBundle, settings: VMSettings) throws {
        self.bundle = bundle
        let images = try bundle.openDisks(settings)
        self.images = images
        self.external = settings.nbdDisks ?? []
        var exports: [String: QCOW2Disk] = [:]
        for (i, img) in images.enumerated() { exports["disk\(i)"] = img }
        server = NBDServer(path: bundle.nbdSocketPath, exports: exports, defaultExport: "disk0")
        try server.start()
    }

    deinit {
        close()
    }

    /// One virtio block device per disk, disk0 first (the boot disk), then
    /// the external NBD disks.
    func storageDevices() throws -> [VZStorageDeviceConfiguration] {
        let own: [VZStorageDeviceConfiguration] = try images.indices.map { i in
            let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                url: server.url(for: "disk\(i)"),
                timeout: 10,
                isForcedReadOnly: false,
                synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        let ext: [VZStorageDeviceConfiguration] = try external.map { d in
            guard let url = URL(string: d.url) else { throw MacVMError("bad NBD URL \(d.url)") }
            let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                url: url, timeout: 10, isForcedReadOnly: d.readOnly, synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        return own + ext
    }

    func flush() throws {
        for img in images { try img.flush() }
    }

    func close() {
        server.stop()
        for img in images { try? img.flush() }
    }
}
