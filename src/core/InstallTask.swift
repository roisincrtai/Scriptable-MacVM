import Foundation
import Virtualization

struct InstallOptions {
    var ipsw: URL?
    var cpus: Int = 4
    var memoryGB: UInt64 = 8
    var diskGB: UInt64 = 80
    var displayWidth: Int = 1920
    var displayHeight: Int = 1200
    var network: NetworkSettings?
    var force = false
}

/// Obtains a restore image, creates the bundle and runs VZMacOSInstaller.
/// UI-agnostic: progress is reported through `onUpdate` on the main queue.
/// Call `start()` on the main queue.
final class InstallTask {
    enum Phase: Equatable {
        case preparing(String)
        case downloading(fraction: Double?, detail: String)
        case installing(fraction: Double)
        case finished
        case failed(String)

        var isDone: Bool {
            switch self {
            case .finished, .failed: return true
            default: return false
            }
        }
    }

    let bundle: VMBundle
    let options: InstallOptions
    var onUpdate: ((Phase) -> Void)?
    private(set) var phase: Phase = .preparing("starting") {
        didSet { onUpdate?(phase) }
    }

    private var lock: BundleLock?
    private var disks: DiskSet?
    private var download: Downloader?
    private var vm: VZVirtualMachine?
    /// The VM being installed (while installing), so a UI can show its display.
    var installingVM: VZVirtualMachine? { vm }
    var installingSettings: VMSettings?
    private var installer: VZMacOSInstaller?
    private var progressObservation: NSKeyValueObservation?
    private var cancelled = false

    static var downloadsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    init(bundle: VMBundle, options: InstallOptions) {
        self.bundle = bundle
        self.options = options
    }

    func start() {
        do {
            guard VZVirtualMachine.isSupported else {
                throw MacVMError("Virtualization is not supported on this Mac")
            }
            if bundle.isDisposableClone { throw MacVMError("\(bundle.name) is a disposable clone") }
            if bundle.isInstalled && !options.force {
                throw MacVMError("\(bundle.url.path) already has an installed guest (use --force to reinstall)")
            }
            try bundle.createDirectory()
            lock = try BundleLock.acquire(bundle, purpose: "install")
        } catch {
            return fail(error)
        }

        if let ipsw = options.ipsw {
            loadRestoreImage(ipsw)
        } else {
            fetchLatest()
        }
    }

    func cancel() {
        cancelled = true
        download?.cancel()
        installer?.progress.cancel()
        if !phase.isDone { fail(MacVMError("cancelled")) }
    }

    private func fetchLatest() {
        phase = .preparing("asking Apple for the latest supported macOS")
        VZMacOSRestoreImage.fetchLatestSupported { result in
            DispatchQueue.main.async {
                guard !self.cancelled else { return }
                switch result {
                case .failure(let error):
                    self.fail(error)
                case .success(let image):
                    let version = "macOS \(image.operatingSystemVersion.string) (\(image.buildVersion))"
                    self.phase = .downloading(fraction: nil, detail: version)
                    // Restore images go to ~/Downloads under Apple's file name and
                    // are reused by later installs.
                    let target = InstallTask.downloadsURL.appendingPathComponent(image.url.lastPathComponent)
                    if FileManager.default.fileExists(atPath: target.path) {
                        self.phase = .preparing("using \(target.path)")
                        return self.loadRestoreImage(target)
                    }
                    let download = Downloader(from: image.url, to: target)
                    download.onProgress = { written, total in
                        let detail = total > 0
                            ? "\(version): \(formatBytes(UInt64(written))) of \(formatBytes(UInt64(total)))"
                            : "\(version): \(formatBytes(UInt64(written)))"
                        self.phase = .downloading(fraction: total > 0 ? Double(written) / Double(total) : nil,
                                                  detail: detail)
                    }
                    download.onFinish = { error in
                        if let error { return self.fail(error) }
                        self.loadRestoreImage(target)
                    }
                    self.download = download
                    download.start()
                }
            }
        }
    }

    private func loadRestoreImage(_ url: URL) {
        phase = .preparing("reading restore image")
        VZMacOSRestoreImage.load(from: url) { result in
            DispatchQueue.main.async {
                guard !self.cancelled else { return }
                switch result {
                case .failure(let error): self.fail(error)
                case .success(let image): self.install(image: image, from: url)
                }
            }
        }
    }

    private func install(image: VZMacOSRestoreImage, from url: URL) {
        do {
            guard let requirements = image.mostFeaturefulSupportedConfiguration else {
                throw MacVMError("this Mac cannot run macOS \(image.operatingSystemVersion.string) as a guest")
            }
            let model = requirements.hardwareModel
            guard model.isSupported else {
                throw MacVMError("the restore image's hardware model is not supported on this Mac")
            }

            let cpus = max(options.cpus, requirements.minimumSupportedCPUCount)
            let memory = max(options.memoryGB << 30, requirements.minimumSupportedMemorySize)
            guard cpus <= VZVirtualMachineConfiguration.maximumAllowedCPUCount else {
                throw MacVMError("\(cpus) CPUs exceeds the maximum \(VZVirtualMachineConfiguration.maximumAllowedCPUCount)")
            }
            guard memory <= VZVirtualMachineConfiguration.maximumAllowedMemorySize else {
                throw MacVMError("memory exceeds the maximum \(formatBytes(VZVirtualMachineConfiguration.maximumAllowedMemorySize))")
            }

            var settings = VMSettings(cpuCount: cpus,
                                      memoryBytes: memory,
                                      diskBytes: options.diskGB << 30,
                                      macAddress: VZMACAddress.randomLocallyAdministered().string,
                                      displayWidth: options.displayWidth,
                                      displayHeight: options.displayHeight,
                                      shares: [])
            settings.network = options.network

            settings.installed = false
            settings.hardwareModel = model.dataRepresentation
            settings.machineIdentifier = VZMacMachineIdentifier().dataRepresentation
            _ = try VZMacAuxiliaryStorage(creatingStorageAt: bundle.auxStorageURL,
                                          hardwareModel: model,
                                          options: [.allowOverwrite])
            try bundle.createDisks(settings)
            try bundle.save(settings)
            GuestTools.prepare(bundle)

            let disks = try DiskSet(bundle: bundle, settings: settings)
            self.disks = disks
            let config = try makeConfiguration(bundle: bundle, settings: settings,
                                               shares: effectiveShares(bundle: bundle, settings: settings),
                                               storage: try disks.storageDevices())
            let vm = VZVirtualMachine(configuration: config)
            let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: url)
            installingSettings = settings
            self.vm = vm
            self.installer = installer

            phase = .installing(fraction: 0)
            progressObservation = installer.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
                let fraction = progress.fractionCompleted
                DispatchQueue.main.async {
                    if case .installing = self.phase { self.phase = .installing(fraction: fraction) }
                }
            }
            installer.install { result in
                DispatchQueue.main.async {
                    self.progressObservation = nil
                    switch result {
                    case .failure(let error):
                        self.fail(error)
                    case .success:
                        do {
                            try self.bundle.update { $0.installed = true }
                            self.finish(.finished)
                        } catch {
                            self.fail(error)
                        }
                    }
                }
            }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        finish(.failed("\(error)"))
    }

    private func finish(_ final: Phase) {
        guard !phase.isDone else { return }
        vm = nil
        installer = nil
        download = nil
        disks?.close()
        disks = nil
        ConsoleRelay.finish(for: bundle)
        lock = nil
        phase = final
    }
}

extension OperatingSystemVersion {
    var string: String { "\(majorVersion).\(minorVersion).\(patchVersion)" }
}
