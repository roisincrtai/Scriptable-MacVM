import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var library: LibraryModel

    var body: some View {
        NavigationSplitView {
            List(selection: $library.selection) {
                ForEach(library.controllers) { controller in
                    SidebarRow(controller: controller)
                        .tag(controller.id)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .overlay {
                if library.controllers.isEmpty {
                    ContentUnavailableView {
                        Label("No virtual machines", systemImage: "desktopcomputer")
                    } description: {
                        Text("Create one to install macOS as a guest.")
                    } actions: {
                        Button("New Virtual Machine…") { library.showCreate = true }
                    }
                }
            }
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
            if let controller = library.controller(library.selection) {
                VMDetailView(controller: controller)
                    .id(controller.id)
            } else {
                ContentUnavailableView("Select a virtual machine", systemImage: "sidebar.left")
            }
        }
        .sheet(isPresented: $library.showCreate) {
            CreateVMSheet()
                .environmentObject(library)
        }
    }
}

private struct SidebarRow: View {
    @ObservedObject var controller: VMController

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(.secondary)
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
        if controller.isBusyElsewhere { return .purple }
        switch controller.stateName {
        case "running": return .green
        case "error": return .red
        case "stopped": return .gray.opacity(0.5)
        default: return .yellow
        }
    }
}
