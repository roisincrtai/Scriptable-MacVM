import SwiftUI

/// What the VM tree's context menus and the detail pages ask for.
enum TreeAction: Identifiable {
    case renameVM(VMController)
    case deleteVM(VMController)
    case renameSnapshot(VMController, String)
    case deleteSnapshot(VMController, String)
    case cloneSnapshot(VMController, String)
    case disposableClone(VMController, String)

    var id: String {
        switch self {
        case .renameVM(let c): return "rename-vm|\(c.id)"
        case .deleteVM(let c): return "delete-vm|\(c.id)"
        case .renameSnapshot(let c, let s): return "rename-snap|\(c.id)|\(s)"
        case .deleteSnapshot(let c, let s): return "delete-snap|\(c.id)|\(s)"
        case .cloneSnapshot(let c, let s): return "clone|\(c.id)|\(s)"
        case .disposableClone(let c, let s): return "disposable|\(c.id)|\(s)"
        }
    }
}

extension LibraryModel {
    /// VMs at the top of the tree: standalone VMs, and linked ones whose
    /// parent is gone.
    var rootControllers: [VMController] {
        controllers.filter { c in
            guard let origin = c.settings?.origin else { return true }
            return controller(named: origin.parent) == nil
        }
    }

    /// Linked and disposable VMs made from `controller`'s snapshot `snapshot`.
    func clones(of controller: VMController, snapshot: String) -> [VMController] {
        controllers.filter { $0.settings?.origin?.parent == controller.name && $0.settings?.origin?.snapshot == snapshot }
    }

    /// Linked VMs of `controller` whose snapshot has been deleted.
    func orphanClones(of controller: VMController) -> [VMController] {
        let names = Set(controller.snapshots.map(\.name))
        return controllers.filter {
            guard let origin = $0.settings?.origin, origin.parent == controller.name else { return false }
            return !names.contains(origin.snapshot)
        }
    }

    static func snapshotTag(_ controller: VMController, _ name: String) -> String {
        "snapshot\u{1F}\(controller.id)\u{1F}\(name)"
    }

    /// The selected snapshot node, if a snapshot is selected.
    var snapshotSelection: (VMController, String)? {
        guard let sel = selection, sel.hasPrefix("snapshot\u{1F}") else { return nil }
        let parts = sel.split(separator: "\u{1F}", maxSplits: 2).map(String.init)
        guard parts.count == 3, let c = controller(parts[1]) else { return nil }
        return (c, parts[2])
    }

    /// Runs a tree action, showing failures in the VM's activity log.
    func perform(_ body: () throws -> Void, on controller: VMController) {
        do { try body() } catch { controller.note("\(error)", error: true) }
    }
}

extension View {
    /// Sheets and confirmations for TreeAction, attached once at the root.
    func treeActions() -> some View { modifier(TreeActionsModifier()) }
}

private struct TreeActionsModifier: ViewModifier {
    @EnvironmentObject private var library: LibraryModel

    func body(content: Content) -> some View {
        content
            .sheet(item: sheetBinding) { action in
                switch action {
                case .renameVM(let c):
                    NameSheet(title: "Rename \(c.name)", label: "Name", initial: c.name, button: "Rename") { name in
                        library.perform({ try library.rename(c, to: name) }, on: c)
                    }
                case .renameSnapshot(let c, let snap):
                    NameSheet(title: "Rename snapshot \(snap)", label: "Name", initial: snap, button: "Rename") { name in
                        library.perform({
                            try c.renameSnapshot(snap, to: name)
                            library.selection = LibraryModel.snapshotTag(c, name)
                        }, on: c)
                    }
                case .cloneSnapshot(let c, let snap):
                    CreateLinkedVMSheet(controller: c, snapshot: snap)
                        .environmentObject(library)
                case .disposableClone(let c, let snap):
                    CreateLinkedVMSheet(controller: c, snapshot: snap, kind: .disposable)
                        .environmentObject(library)
                default:
                    EmptyView()
                }
            }
            .confirmationDialog(deleteTitle, isPresented: deleteBinding, presenting: library.action) { action in
                switch action {
                case .deleteVM(let c):
                    Button(c.settings?.disposable != nil ? "Delete Disposable Clone"
                           : c.settings?.linked == nil ? "Delete VM" : "Delete Linked VM", role: .destructive) {
                        library.perform({ try library.delete(c) }, on: c)
                    }
                case .deleteSnapshot(let c, let snap):
                    Button("Delete Snapshot", role: .destructive) {
                        library.perform({
                            try c.deleteSnapshot(snap)
                            if library.snapshotSelection?.1 == snap { library.selection = c.id }
                        }, on: c)
                    }
                default:
                    EmptyView()
                }
            } message: { action in
                switch action {
                case .deleteVM(let c):
                    Text(c.settings?.disposable != nil
                         ? "It exists only in memory and keeps no data; the snapshot it was made from is unchanged."
                         : c.settings?.linked == nil
                         ? "Its folder, with its disks and snapshots, goes to the Trash."
                         : "Its changes and snapshots are deleted for good; the VM it was made from is unchanged. This cannot be undone.")
                case .deleteSnapshot(let c, let snap):
                    let clones = library.clones(of: c, snapshot: snap)
                    let disposable = clones.filter { $0.settings?.disposable != nil }
                    Text(!disposable.isEmpty
                         ? "Disposable clones run on it (\(disposable.map(\.name).joined(separator: ", "))): delete them first."
                         : clones.isEmpty
                         ? "This cannot be undone."
                         : "Linked VMs made from it (\(clones.map(\.name).joined(separator: ", "))) keep working: their data stays. This cannot be undone.")
                default:
                    Text("")
                }
            }
    }

    private var sheetBinding: Binding<TreeAction?> {
        Binding(get: {
            switch library.action {
            case .renameVM, .renameSnapshot, .cloneSnapshot, .disposableClone: return library.action
            default: return nil
            }
        }, set: { if $0 == nil { library.action = nil } })
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: {
            switch library.action {
            case .deleteVM, .deleteSnapshot: return true
            default: return false
            }
        }, set: { if !$0 { library.action = nil } })
    }

    private var deleteTitle: String {
        switch library.action {
        case .deleteVM(let c): return "Delete \"\(c.name)\"?"
        case .deleteSnapshot(_, let s): return "Delete snapshot \"\(s)\"?"
        default: return ""
        }
    }
}

/// One text field and a confirm button.
struct NameSheet: View {
    let title: String
    let label: String
    let initial: String
    let button: String
    let onCommit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField(label, text: $text).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(button) { onCommit(text.trimmingCharacters(in: .whitespaces)); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || text == initial)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { text = initial }
    }
}

/// Makes a VM that runs on a snapshot, with no disk copy.  A linked clone
/// is a folder with vm.yaml and NVRAM and keeps its changes in the base's
/// disk files; a disposable clone exists only in the app's memory, writes
/// no disk file and is gone when it stops.
struct CreateLinkedVMSheet: View {
    enum Kind: Hashable { case linked, disposable }

    @EnvironmentObject private var library: LibraryModel
    @ObservedObject var controller: VMController
    let snapshot: String
    @State var kind: Kind = .linked
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var hostname = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Create VM from \"\(snapshot)\"").font(.headline)
            Picker("Kind", selection: $kind) {
                Text("Linked clone").tag(Kind.linked)
                Text("Disposable clone").tag(Kind.disposable)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(kind == .linked
                 ? "Keeps its changes, stored in \(controller.name)'s disk files."
                 : "Exists only while it runs in this app: its changes stay in RAM and a temporary file, and when it stops (or the app quits) it is gone. Writes no disk file.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            TextField("Guest computer name", text: $hostname, prompt: Text(name.isEmpty ? "same as the name" : name))
                .textFieldStyle(.roundedBorder)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create VM") {
                    do {
                        try library.clone(controller, snapshot: snapshot, name: name,
                                          hostname: hostname.isEmpty ? nil : hostname,
                                          disposable: kind == .disposable)
                        dismiss()
                    } catch let e { error = "\(e)" }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            let base = "\(controller.name)-\(snapshot)".filter { $0.isLetter || $0.isNumber || $0 == "-" }
            var candidate = base, n = 2
            while library.controller(named: candidate) != nil { candidate = "\(base)-\(n)"; n += 1 }
            name = candidate
        }
    }
}
