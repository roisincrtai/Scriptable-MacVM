import AppKit
import Foundation

/// All VM bundles in Library.root, plus app-wide UI state.  Main-thread only.
final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()

    @Published private(set) var controllers: [VMController] = []
    @Published var selection: String?
    @Published var showCreate = false

    private var timer: Timer?
    private var appServer: AppServer?

    private init() {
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

    func controller(named name: String) -> VMController? {
        let bundle = Library.bundle(name)
        return controllers.first { $0.id == bundle.url.path }
    }

    func summaries() -> [VMSummary] {
        controllers.map { $0.summary() }
    }

    func shutdown() {
        appServer?.stop()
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
        if bundle.exists && bundle.isInstalled && !options.force {
            throw MacVMError("a VM named \"\(name)\" already exists")
        }
        let controller = self.controller(named: name) ?? VMController(bundle: bundle)
        if !controllers.contains(where: { $0.id == controller.id }) { controllers.append(controller) }
        selection = controller.id
        controller.install(options: options)
    }

    func remove(_ controller: VMController) {
        if controller.moveToTrash() {
            controllers.removeAll { $0.id == controller.id }
            if selection == controller.id { selection = controllers.first?.id }
        }
    }
}
