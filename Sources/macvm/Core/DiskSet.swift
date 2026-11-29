import Foundation
import Virtualization

/// The VM's qcow2 disks (disk0.qcow2, disk1.qcow2, …), opened by macvm's
/// own qcow2 engine and served to Virtualization.framework through a
/// private NBD socket in the VM folder.  Lives exactly as long as the VM
/// (or installer) that uses it.
final class DiskSet {
    let bundle: VMBundle
    let images: [QCOW2Disk]
    private let server: NBDServer
    /// Called (on a server thread) for disk I/O errors.
    var onError: ((String) -> Void)? {
        didSet { server.onError = onError }
    }

    init(bundle: VMBundle, settings: VMSettings) throws {
        self.bundle = bundle
        let images = try bundle.openDisks(settings)
        self.images = images
        var exports: [String: QCOW2Disk] = [:]
        for (i, img) in images.enumerated() { exports["disk\(i)"] = img }
        server = NBDServer(path: bundle.nbdSocketPath, exports: exports, defaultExport: "disk0")
        try server.start()
    }

    deinit {
        close()
    }

    /// One virtio block device per disk, disk0 first (the boot disk).
    func storageDevices() throws -> [VZStorageDeviceConfiguration] {
        try images.indices.map { i in
            let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                url: server.url(for: "disk\(i)"),
                timeout: 10,
                isForcedReadOnly: false,
                synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
    }

    func flush() throws {
        for img in images { try img.flush() }
    }

    func close() {
        server.stop()
        for img in images { try? img.flush() }
    }
}
