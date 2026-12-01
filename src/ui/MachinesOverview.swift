import Combine
import SwiftUI

/// Sidebar root "Virtual Machines": every VM and snapshot in one sortable
/// table.  Double-click (or Open) goes to the item's page.
struct MachinesOverview: View {
    @EnvironmentObject private var library: LibraryModel
    @State private var selection = Set<String>()
    @State private var sortOrder = [KeyPathComparator(\MachineTable.Row.order)]
    /// Host bytes per group of files (a VM's, a snapshot's), measured off the main thread.
    @State private var sizes: [String: UInt64] = [:]
    private let timer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        let rows = makeRows().sorted(using: sortOrder)
        VStack(spacing: 0) {
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("VM", value: \.name) { row in
                    HStack(spacing: 6) {
                        Image(systemName: row.icon).foregroundStyle(.secondary)
                        Text(row.name).lineLimit(1)
                    }
                }
                .width(min: 140, ideal: 220)
                TableColumn("Type", value: \.type)
                    .width(min: 70, ideal: 110)
                TableColumn("CPUs", value: \.cpuSort) { row in
                    Text(row.cpus.map(String.init) ?? "—").monospacedDigit()
                }
                .width(min: 40, ideal: 50)
                TableColumn("Disks", value: \.diskSort) { row in
                    Text(row.disks.map(String.init) ?? "—").monospacedDigit()
                }
                .width(min: 40, ideal: 50)
                TableColumn("Storage", value: \.storageSort) { row in
                    Text(row.storageBytes.map(formatBytes) ?? "—").monospacedDigit()
                }
                .width(min: 70, ideal: 90)
                TableColumn("State", value: \.state)
                    .width(min: 70, ideal: 120)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, ids.count == 1 {
                    Button("Open") { library.selection = id }
                    if let c = library.controller(id), c.isRunningHere {
                        Button("Show Window") { c.showDisplay() }
                    }
                }
            } primaryAction: { ids in
                if let id = ids.first { library.selection = id }
            }
            HStack {
                Text("\(library.controllers.count) VMs, \(rows.count - library.controllers.count) snapshots · "
                     + "storage is host space used; a standalone VM's includes its snapshots and its linked clones' data")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Open") { if let id = selection.first { library.selection = id } }
                    .disabled(selection.count != 1)
            }
            .padding(10)
        }
        .navigationTitle("Virtual Machines")
        .onAppear(perform: measure)
        .onReceive(timer) { _ in measure() }
    }

    private func makeRows() -> [MachineTable.Row] {
        let byPath = Dictionary(library.controllers.map { ($0.bundle.url.path, $0) }, uniquingKeysWith: { a, _ in a })
        return MachineTable.rows(library.controllers.map(\.bundle), size: { urls in
            // A running disposable clone's spill file counts too (it has no name to measure).
            sizes[MachinesOverview.key(urls)].map { total in
                total + (urls.lazy.compactMap { byPath[$0.path]?.session?.disks?.disposable?.spillBytes }.first ?? 0)
            }
        }, state: { b in byPath[b.url.path].map(state) ?? MachineTable.lockState(b) },
           load: { b in byPath[b.url.path]?.settings })
    }

    private func state(_ c: VMController) -> String {
        if c.isInstalling { return "installing" }
        if c.isRunningHere { return c.stateName }
        if c.isBusyElsewhere { return c.statusLine.hasPrefix("in use by run") ? "running (other process)" : c.statusLine }
        if c.isSuspended { return "suspended" }
        return c.installed ? "stopped" : "not installed"
    }

    /// Folder sizes (and snapshot side files) on a background queue.
    private func measure() {
        let groups: [[URL]] = library.controllers.flatMap { c -> [[URL]] in
            let store = SnapshotStore(bundle: c.bundle)
            return [c.bundle.footprintURLs] + c.snapshots.map { [store.directory($0.name)] }
        }
        DispatchQueue.global(qos: .utility).async {
            var result: [String: UInt64] = [:]
            for urls in groups {
                result[MachinesOverview.key(urls)] = urls.reduce(0) { $0 + allocatedBytes(under: $1) }
            }
            DispatchQueue.main.async { sizes = result }
        }
    }

    static func key(_ urls: [URL]) -> String { urls.map(\.path).joined(separator: "\u{1F}") }
}

extension MachineTable.Row {
    var cpuSort: Int { cpus ?? -1 }
    var diskSort: Int { disks ?? -1 }
    var storageSort: UInt64 { storageBytes ?? 0 }
}
