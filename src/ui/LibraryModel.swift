import AppKit
import Foundation

/// All VM bundles in Library.root, plus app-wide UI state.  Main-thread only.
final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()

    @Published private(set) var controllers: [VMController] = []
    /// Opens a library window (set by the app menu commands).
    var openLibraryWindow: (() -> Void)?
    @Published var selection: String?
    @Published var showCreate = false
    /// Rename / delete / create-VM request from the tree or a detail page.
    @Published var action: TreeAction?

    private var timer: Timer?
    private var appServer: AppServer?

    private init() {
        // This process owns the disposable clones (in memory only); what an
        // earlier app left in lazy_cache (a crash) goes now.
        DisposableRegistry.shared.becomeAuthoritative()
        LazyCache.removeAll()
        PrivateNetwork.ensureAllAddresses()
        refresh()
        selection = controllers.first?.id
        let server = AppServer(library: self)
        server.start()
        appServer = server
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    var runningCount: Int { controllers.filter { $0.isRunningHere || $0.isInstalling }.count }
    /// Running VMs worth asking about at quit (disposable clones are not).
    var runningKeptCount: Int { controllers.filter { ($0.isRunningHere && !$0.bundle.isDisposableClone) || $0.isInstalling }.count }

    func controller(named name: String) -> VMController? {
        let bundle = Library.bundle(name)
        return controllers.first { $0.id == bundle.url.path }
    }

    func summaries() -> [VMSummary] {
        controllers.map { $0.summary() }
    }

    func shutdown() {
        appServer?.stop()
        // Disposable clones go with the app: power them off, then remove
        // everything they had on disk.
        for c in controllers where c.bundle.isDisposableClone && c.isRunningHere { _ = c.stop(force: true) }
        LazyCache.removeAll()
    }

    func controller(_ id: String?) -> VMController? {
        guard let id else { return nil }
        return controllers.first { $0.id == id }
    }

    /// Rescans the library folder, keeping controllers (and their sessions)
    /// for bundles that still exist.
    func refresh() {
        let bundles = Library.all()
        var next: [VMController] = []
        for bundle in bundles {
            if let existing = controllers.first(where: { $0.id == bundle.url.path }) {
                next.append(existing)
            } else {
                next.append(VMController(bundle: bundle))
            }
        }
        // Keep anything still busy even if its settings vanished mid-install.
        for c in controllers where (c.isRunningHere || c.isInstalling) && !next.contains(where: { $0.id == c.id }) {
            next.append(c)
        }
        next.forEach { $0.poll() }
        if next.map(\.id) != controllers.map(\.id) {
            controllers = next
        }
        objectWillChange.send()
    }

    func create(name: String, options: InstallOptions) throws {
        try Library.validate(name: name)
        try FileManager.default.createDirectory(at: Library.root, withIntermediateDirectories: true)
        let bundle = Library.bundle(name)
        if bundle.isDisposableClone { throw MacVMError("a disposable clone named \"\(name)\" exists") }
        if bundle.exists && bundle.isInstalled && !options.force {
            throw MacVMError("a VM named \"\(name)\" already exists")
        }
        let controller = self.controller(named: name) ?? VMController(bundle: bundle)
        if !controllers.contains(where: { $0.id == controller.id }) { controllers.append(controller) }
        selection = controller.id
        controller.install(options: options)
    }

    /// Linked clone of `controller`'s VM at `snapshot`, selected afterwards.
    func clone(_ controller: VMController, snapshot: String, name: String, hostname: String? = nil,
               disposable: Bool = false) throws {
        if disposable {
            try VMOps.cloneDisposable(controller.bundle, snapshot: snapshot, name: name, hostname: hostname)
        } else {
            try VMOps.clone(controller.bundle, snapshot: snapshot, name: name, hostname: hostname)
        }
        refresh()
        if let c = self.controller(named: name) { selection = c.id }
    }

    /// Deletes a stopped VM for good (a linked clone's disks go back to its base).
    func delete(_ controller: VMController) throws {
        guard !controller.isRunningHere, !controller.isInstalling else { throw MacVMError("stop \(controller.name) first") }
        try VMOps.deleteVM(controller.bundle)
        controllers.removeAll { $0.id == controller.id }
        if selection == controller.id { selection = controllers.first?.id }
        refresh()
    }

    /// Renames a stopped VM; its selection follows.
    func rename(_ controller: VMController, to newName: String) throws {
        guard !controller.isRunningHere, !controller.isInstalling else { throw MacVMError("stop \(controller.name) first") }
        let wasSelected = selection == controller.id
        try VMOps.renameVM(controller.bundle, to: newName)
        controllers.removeAll { $0.id == controller.id }
        refresh()
        if wasSelected, let c = self.controller(named: newName) { selection = c.id }
    }

    /// New private-network settings: applied now if no VM is running here.
    func applyNetwork(_ config: PrivateNetworkConfig) throws -> String {
        let busy = controllers.contains { $0.isRunningHere }
        return try PrivateNetwork.shared.apply(config, canReset: !busy)
    }

    func remove(_ controller: VMController) {
        if controller.moveToTrash() {
            controllers.removeAll { $0.id == controller.id }
            if selection == controller.id { selection = controllers.first?.id }
        }
    }
}
