import SwiftUI

/// A snapshot node: what it holds, the VMs made from it, and what can be
/// done with it.  A snapshot does not run by itself — Create VM makes a
/// linked VM that runs on it.
struct SnapshotDetailView: View {
    @EnvironmentObject private var library: LibraryModel
    @ObservedObject var controller: VMController
    let snapshotName: String
    @State private var confirmRestore = false

    private var meta: SnapshotMeta? { controller.snapshots.first { $0.name == snapshotName } }

    var body: some View {
        if let meta {
            Form {
                Section {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: meta.live ? "camera.fill" : "camera")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meta.name).font(.title2.bold())
                            Text("Snapshot of \(controller.name) · \(meta.created.formatted(date: .abbreviated, time: .standard))")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Create VM…") { library.action = .cloneSnapshot(controller, meta.name) }
                            .disabled(!controller.installed)
                            .help("A new VM that runs on this snapshot, without copying its disks")
                        Button("Create Disposable Clone…") { library.action = .disposableClone(controller, meta.name) }
                            .disabled(!controller.installed)
                            .help("A VM that starts from this snapshot at every run and drops its changes when it stops")
                    }
                    .padding(.vertical, 4)
                }
                Section("Contents") {
                    LabeledContent("Kind", value: meta.live ? "Live: disks, NVRAM and memory" : "Disks and NVRAM")
                    if let cpus = meta.cpuCount, let mem = meta.memoryBytes {
                        LabeledContent("Hardware", value: "\(cpus) CPUs, \(formatBytes(mem)) RAM")
                    }
                    if let w = meta.displayWidth, let h = meta.displayHeight {
                        LabeledContent("Display", value: "\(w) × \(h)")
                    }
                    LabeledContent("Disks", value: "\(meta.diskCount ?? controller.settings?.diskSizes.count ?? 1)")
                    if !meta.shares.isEmpty {
                        LabeledContent("Shared folders", value: meta.shares.map(\.name).joined(separator: ", "))
                    }
                }
                Section {
                    let clones = library.clones(of: controller, snapshot: meta.name)
                    if clones.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(clones) { clone in
                        HStack {
                            Image(systemName: clone.settings?.disposable != nil ? "flame" : "link").foregroundStyle(.secondary)
                            Text(clone.name)
                            Text(clone.statusLine).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Show") { library.selection = clone.id }
                        }
                    }
                } header: {
                    Text("VMs running on this snapshot")
                }
                Section("On \(controller.name)") {
                    HStack {
                        if meta.live {
                            Button("Resume \(controller.name) Here") { controller.start(resumingSnapshot: meta.name, activate: true) }
                                .disabled(!controller.canStart)
                                .help("Restore this snapshot's disks and memory into \(controller.name) and continue from that moment")
                        }
                        Button("Restore \(controller.name)'s Disks…") { confirmRestore = true }
                            .disabled(!controller.canStart)
                            .help("Roll \(controller.name)'s disks back to this snapshot (VM stopped)")
                        Spacer()
                        Button("Rename…") { library.action = .renameSnapshot(controller, meta.name) }
                        Button("Delete…", role: .destructive) { library.action = .deleteSnapshot(controller, meta.name) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(meta.name)
            .confirmationDialog("Restore \(controller.name) to \"\(meta.name)\"?", isPresented: $confirmRestore) {
                Button("Restore Disks", role: .destructive) { _ = try? controller.restoreSnapshot(meta.name) }
            } message: {
                Text("\(controller.name)'s current disks are replaced by the snapshot. Changes since then are lost unless you snapshot them first.")
            }
        } else {
            ContentUnavailableView("Snapshot not found", systemImage: "camera",
                                   description: Text("It may have been renamed or deleted."))
        }
    }
}
