import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryModel

    static let hardwareID = "macvm:hardware"
    static let networkID = "macvm:network"
    static let machinesID = "macvm:machines"

    @State private var vmsExpanded = true

    var body: some View {
        NavigationSplitView {
            // Three roots share the detail pane: app-wide hardware settings,
            // the network, and the virtual machines.  VMs form a tree: each
            // VM holds its snapshots, and each snapshot holds the linked VMs
            // made from it.
            List(selection: $library.selection) {
                Label("Hardware", systemImage: "cpu")
                    .tag(LibraryView.hardwareID)
                Label("Network", systemImage: "network")
                    .tag(LibraryView.networkID)
                DisclosureGroup(isExpanded: $vmsExpanded) {
                    ForEach(library.rootControllers) { controller in
                        VMTreeNode(controller: controller)
                    }
                    if library.controllers.isEmpty {
                        Button("New Virtual Machine…") { library.showCreate = true }
                            .buttonStyle(.link)
                    }
                } label: {
                    Label("Virtual Machines", systemImage: "square.stack.3d.up")
                        .tag(LibraryView.machinesID)
                }
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 270)
            .toolbar {
                ToolbarItem {
                    Button {
                        library.showCreate = true
                    } label: {
                        Label("New Virtual Machine", systemImage: "plus")
                    }
                    .help("New virtual machine")
                }
            }
        } detail: {
            detail
        }
        .sheet(isPresented: $library.showCreate) {
            CreateVMSheet()
                .environmentObject(library)
        }
        .treeActions()
    }

    @ViewBuilder
    private var detail: some View {
        switch library.selection {
        case LibraryView.hardwareID:
            HardwareView()
        case LibraryView.networkID:
            NetworkView()
        case LibraryView.machinesID:
            MachinesOverview()
        default:
            if let (controller, snap) = library.snapshotSelection {
                SnapshotDetailView(controller: controller, snapshotName: snap)
                    .id(library.selection)
            } else if let controller = library.controller(library.selection) {
                VMDetailView(controller: controller)
                    .id(controller.id)
            } else {
                ContentUnavailableView {
                    Label("No virtual machine selected", systemImage: "desktopcomputer")
                } description: {
                    Text(library.controllers.isEmpty ? "Create one to install macOS as a guest." : "Select one in the sidebar.")
                } actions: {
                    if library.controllers.isEmpty {
                        Button("New Virtual Machine…") { library.showCreate = true }
                    }
                }
            }
        }
    }
}

/// A VM and, under it, its snapshots.
private struct VMTreeNode: View {
    @EnvironmentObject private var library: LibraryModel
    @ObservedObject var controller: VMController
    @State private var expanded = true

    var body: some View {
        let orphans = library.orphanClones(of: controller)
        if controller.snapshots.isEmpty && orphans.isEmpty {
            row
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(orphans) { clone in
                    VMTreeNode(controller: clone)
                }
                ForEach(segments, id: \.id) { segment in
                    switch segment {
                    case .single(let snap):
                        SnapshotTreeNode(controller: controller, snapshot: snap)
                    case .run(let snaps):
                        SnapshotRunNode(controller: controller, snapshots: snaps)
                    }
                }
            } label: {
                row
            }
        }
    }

    /// Snapshots in order, with runs of 3+ consecutive ones that nothing was
    /// cloned from folded into one node.  A snapshot with linked VMs stays
    /// on its own: the tree branches there.
    private var segments: [SnapshotSegment] {
        var out: [SnapshotSegment] = []
        var run: [SnapshotMeta] = []
        func flush() {
            if run.count >= 3 { out.append(.run(run)) } else { out += run.map { .single($0) } }
            run = []
        }
        for snap in controller.snapshots {
            if library.clones(of: controller, snapshot: snap.name).isEmpty {
                run.append(snap)
            } else {
                flush()
                out.append(.single(snap))
            }
        }
        flush()
        return out
    }

    private var row: some View {
        SidebarRow(controller: controller)
            .tag(controller.id)
            .contextMenu {
                if controller.canStart {
                    Button("Start") { controller.start(activate: true) }
                } else if controller.isRunningHere {
                    Button("Show Window") { controller.showDisplay() }
                    Button("Shut Down") { controller.stop() }
                }
                Divider()
                Button("Rename…") { library.action = .renameVM(controller) }
                    .disabled(controller.isRunningHere || controller.isInstalling)
                Button("Delete…", role: .destructive) { library.action = .deleteVM(controller) }
                    .disabled(controller.isRunningHere || controller.isInstalling)
            }
    }
}

private enum SnapshotSegment {
    case single(SnapshotMeta)
    case run([SnapshotMeta])

    var id: String {
        switch self {
        case .single(let s): return "s|" + s.name
        case .run(let r): return "r|" + (r.first?.name ?? "") + "|" + (r.last?.name ?? "")
        }
    }
}

/// Consecutive snapshots folded into one node: "N snapshots (first … last)".
private struct SnapshotRunNode: View {
    @ObservedObject var controller: VMController
    let snapshots: [SnapshotMeta]
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(snapshots, id: \.name) { snap in
                SnapshotTreeNode(controller: controller, snapshot: snap)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(snapshots.count) snapshots").lineLimit(1)
                    Text("\(snapshots.first?.name ?? "") … \(snapshots.last?.name ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }
}

/// A snapshot and, under it, the linked VMs that run on it.
private struct SnapshotTreeNode: View {
    @EnvironmentObject private var library: LibraryModel
    @ObservedObject var controller: VMController
    let snapshot: SnapshotMeta
    @State private var expanded = true

    var body: some View {
        let clones = library.clones(of: controller, snapshot: snapshot.name)
        if clones.isEmpty {
            row
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(clones) { clone in
                    VMTreeNode(controller: clone)
                }
            } label: {
                row
            }
        }
    }

    private var row: some View {
        HStack(spacing: 6) {
            Image(systemName: snapshot.live ? "camera.fill" : "camera")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(snapshot.name).lineLimit(1)
                Text(snapshot.created.formatted(date: .abbreviated, time: .shortened) + (snapshot.live ? " · live" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .tag(LibraryModel.snapshotTag(controller, snapshot.name))
        .contextMenu {
            Button("Create VM…") { library.action = .cloneSnapshot(controller, snapshot.name) }
                .disabled(!controller.installed)
            Button("Create Disposable Clone…") { library.action = .disposableClone(controller, snapshot.name) }
                .disabled(!controller.installed)
            Divider()
            Button("Rename…") { library.action = .renameSnapshot(controller, snapshot.name) }
            Button("Delete…", role: .destructive) { library.action = .deleteSnapshot(controller, snapshot.name) }
        }
    }
}

private struct SidebarRow: View {
    @ObservedObject var controller: VMController

    var body: some View {
        // The icon lines up with the name (the first line), like the
        // disclosure arrow beside it.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            VMIcon(settings: controller.settings)
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4.5 }
                .foregroundStyle(.secondary)
                .help(controller.settings?.kindName ?? "")
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.name)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(controller.statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        if controller.isInstalling { return .orange }
        if controller.isSuspended || controller.isPaused { return .blue }
        if controller.isBusyElsewhere { return .purple }
        switch controller.stateName {
        case "running": return .green
        case "error": return .red
        case "stopped": return .gray.opacity(0.5)
        default: return .yellow
        }
    }
}
