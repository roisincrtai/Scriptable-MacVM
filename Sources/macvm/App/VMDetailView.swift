import AppKit
import SwiftUI
import Virtualization

struct VMDetailView: View {
    @EnvironmentObject private var library: LibraryModel
    @ObservedObject var controller: VMController

    @State private var showSnapshotSheet = false
    @State private var confirmRestore: SnapshotMeta?
    @State private var confirmDelete: SnapshotMeta?
    @State private var confirmTrash = false
    @State private var confirmTakeControl = false

    var body: some View {
        Form {
            if controller.debugMode {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Debug mode — automation is in control").font(.headline)
                            Text("You can watch the guest and this page update; keyboard, mouse and these controls are locked.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Take Control…") { confirmTakeControl = true }
                    }
                }
            }
            Group {
            header
            if let phase = controller.installPhase, controller.isInstalling || !controller.installed {
                installSection(phase)
            }
            if let message = controller.lastError {
                Section { Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            }
            if controller.installed {
                automationSection
                activitySection
                hardwareSection
                disksSection
                sharesSection
                snapshotsSection
                driverSection
            } else if !controller.activity.isEmpty {
                activitySection
            }
            }
            .disabled(controller.debugMode)
            Section {
                HStack {
                    Button("Show in Finder") { controller.revealInFinder() }
                    Spacer()
                    Button("Move to Trash…", role: .destructive) { confirmTrash = true }
                        .disabled(controller.isRunningHere || controller.isInstalling || controller.isBusyElsewhere)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(controller.name)
        .sheet(isPresented: $showSnapshotSheet) {
            SnapshotSheet(controller: controller)
        }
        .confirmationDialog("Restore \"\(confirmRestore?.name ?? "")\"?", isPresented: binding($confirmRestore),
                            presenting: confirmRestore) { snap in
            Button("Restore Disk", role: .destructive) { _ = try? controller.restoreSnapshot(snap.name) }
        } message: { _ in
            Text("The VM's current disk is replaced by the snapshot. Changes since then are lost unless you snapshot them first.")
        }
        .confirmationDialog("Delete snapshot \"\(confirmDelete?.name ?? "")\"?", isPresented: binding($confirmDelete),
                            presenting: confirmDelete) { snap in
            Button("Delete", role: .destructive) { try? controller.deleteSnapshot(snap.name) }
        } message: { _ in
            Text("This cannot be undone.")
        }
        .confirmationDialog("Take control from automation?", isPresented: $confirmTakeControl) {
            Button("Take Control", role: .destructive) { controller.setDebugMode(false) }
        } message: {
            Text("Debug mode ends: your keyboard and mouse reach the guest again and these controls unlock. Automation may be in the middle of something.")
        }
        .confirmationDialog("Move \"\(controller.name)\" to the Trash?", isPresented: $confirmTrash) {
            Button("Move to Trash", role: .destructive) { library.remove(controller) }
        } message: {
            Text("The whole VM folder, including its disk and snapshots, goes to the Trash.")
        }
    }

    // MARK: Header

    private var header: some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.name).font(.title2.bold())
                    Text(controller.statusLine).foregroundStyle(.secondary)
                }
                Spacer()
                controls
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var controls: some View {
        if controller.isRunningHere {
            Button("Show Display") { controller.showDisplay() }
            Button("Shut Down") { controller.stop() }
            Button("Power Off", role: .destructive) { controller.stop(force: true) }
                .help("Immediate power-off, like pulling the plug")
        } else if controller.isInstalling {
            Button("Cancel Install", role: .destructive) { controller.cancelInstall() }
        } else if controller.installed {
            Menu {
                Button("Start in macOS Recovery") { start(recovery: true) }
            } label: {
                Text("Start")
            } primaryAction: {
                start(recovery: false)
            }
            .fixedSize()
            .disabled(!controller.canStart)
        }
    }

    private func start(recovery: Bool, snapshot: String? = nil) {
        controller.start(recovery: recovery, resumingSnapshot: snapshot)
    }

    // MARK: Install

    private func installSection(_ phase: InstallTask.Phase) -> some View {
        Section("Installing macOS") {
            switch phase {
            case .preparing(let what):
                HStack { ProgressView().controlSize(.small); Text(what) }
            case .downloading(let fraction, let detail):
                if let fraction {
                    ProgressView(value: fraction) { Text("Downloading restore image") } currentValueLabel: { Text(detail) }
                } else {
                    HStack { ProgressView().controlSize(.small); Text("Downloading restore image — \(detail)") }
                }
            case .installing(let fraction):
                ProgressView(value: fraction) { Text("Installing") } currentValueLabel: { Text("\(Int(fraction * 100))%") }
            case .finished:
                Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        }
    }

    // MARK: Automation

    private var automationSection: some View {
        Section {
            LabeledContent("Guest IP", value: controller.ip ?? (controller.isRunningHere ? "waiting for DHCP…" : "—"))
            LabeledContent("Guest agent") {
                HStack {
                    if controller.isRunningHere {
                        Image(systemName: controller.agentReachable ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(controller.agentReachable ? .green : .secondary)
                        Text(controller.agentStatus ?? "not checked")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button("Check") { controller.checkAgent() }
                    } else {
                        Text("start the VM to check").foregroundStyle(.secondary)
                    }
                }
            }
            CopyRow(label: "Run a command", text: "\"\(controller.cliPath)\" exec \(controller.name) -- sw_vers")
            CopyRow(label: "Install agent (in guest, once)",
                    text: "sudo \"/Volumes/My Shared Files/\(SharedFolder.toolsShareName)/install-agent.sh\"")
            LabeledContent("Control socket", value: controller.bundle.controlSocketURL.path)
                .font(.caption)
        } header: {
            Text("Automation")
        } footer: {
            Text("Scripts and tools drive the running guest through the control socket — `exec`, `status`, `stop`, live `snapshot` — whether it was started here or with `macvm run`.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Activity

    private var activitySection: some View {
        Section {
            if controller.activity.isEmpty {
                Text("Nothing yet. Actions from this window, the CLI and the control sockets appear here.")
                    .foregroundStyle(.secondary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(controller.activity) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(entry.date.formatted(date: .omitted, time: .standard))
                                        .foregroundStyle(.secondary)
                                    Text(entry.text)
                                        .foregroundStyle(entry.isError ? .red : .primary)
                                        .textSelection(.enabled)
                                }
                                .font(.system(.caption, design: .monospaced))
                                .id(entry.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                    .onChange(of: controller.activity.count) {
                        if let last = controller.activity.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        } header: {
            Text("Activity")
        }
    }

    // MARK: Disks

    @State private var newDiskGB = 20

    private var disksSection: some View {
        Section {
            ForEach(Array((controller.settings?.diskSizes ?? []).enumerated()), id: \.offset) { index, bytes in
                LabeledContent("disk\(index).qcow2", value: formatBytes(bytes) + (index == 0 ? " (boot)" : ""))
            }
            LabeledContent("Host space used", value: formatBytes(controller.bundle.diskAllocatedBytes ?? 0))
            HStack {
                Stepper("New disk: \(newDiskGB) GB", value: $newDiskGB, in: 1...2000, step: newDiskGB < 10 ? 1 : 10)
                Button("Add Disk") { _ = try? controller.addDisk(gigabytes: newDiskGB) }
                    .disabled(!controller.canEditHardware)
            }
        } header: {
            Text("Disks")
        } footer: {
            Text("qcow2 images in the VM folder, read and written by macvm's own qcow2 engine.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Hardware

    private var hardwareSection: some View {
        Section("Hardware") {
            if let s = controller.settings {
                let maxCPUs = min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, ProcessInfo.processInfo.processorCount)
                let maxMem = Int(min(VZVirtualMachineConfiguration.maximumAllowedMemorySize, ProcessInfo.processInfo.physicalMemory) >> 30)
                Stepper("CPUs: \(s.cpuCount)",
                        value: Binding(get: { s.cpuCount },
                                       set: { v in _ = try? controller.setHardware(.init(cpus: v)) }),
                        in: 2...max(2, maxCPUs))
                    .disabled(!controller.canEditHardware)
                Stepper("Memory: \(s.memoryBytes >> 30) GB",
                        value: Binding(get: { Int(s.memoryBytes >> 30) },
                                       set: { v in _ = try? controller.setHardware(.init(memoryGB: v)) }),
                        in: 4...max(4, maxMem))
                    .disabled(!controller.canEditHardware)
                Picker("Display", selection: Binding(get: { "\(s.displayWidth)x\(s.displayHeight)" }, set: { v in
                    let parts = v.split(separator: "x").compactMap { Int($0) }
                    if parts.count == 2 { _ = try? controller.setHardware(.init(displayWidth: parts[0], displayHeight: parts[1])) }
                })) {
                    ForEach(["1440x900", "1920x1200", "2560x1600", "\(s.displayWidth)x\(s.displayHeight)"].uniqued(), id: \.self) {
                        Text($0 + " px").tag($0)
                    }
                }
                .disabled(!controller.canEditHardware)
                LabeledContent("MAC address", value: s.macAddress)
                if !controller.canEditHardware {
                    Text("Stop the VM to change CPUs or memory.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Shares

    private var sharesSection: some View {
        Section {
            ForEach(controller.settings?.shares ?? [], id: \.name) { share in
                HStack {
                    VStack(alignment: .leading) {
                        Text(share.name)
                        Text(share.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Toggle("Read-only", isOn: Binding(get: { share.readOnly },
                                                      set: { controller.setShareReadOnly(share.name, $0) }))
                        .toggleStyle(.checkbox)
                    Button {
                        try? controller.removeShare(share.name)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove share")
                }
            }
            HStack {
                Text("\(SharedFolder.toolsShareName) (built-in, read-only)")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add Folder…", action: addFolder)
            }
        } header: {
            Text("Shared folders")
        } footer: {
            Text("Mounted in the guest at /Volumes/My Shared Files/<name>. Changes apply at the next boot.")
                .foregroundStyle(.secondary)
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share"
        if panel.runModal() == .OK, let url = panel.url {
            controller.addShare(url: url, readOnly: false)
        }
    }

    // MARK: Snapshots

    private var snapshotsSection: some View {
        Section {
            if controller.snapshots.isEmpty {
                Text("No snapshots").foregroundStyle(.secondary)
            }
            ForEach(controller.snapshots, id: \.name) { snap in
                HStack {
                    Image(systemName: snap.live ? "memorychip" : "internaldrive")
                        .foregroundStyle(.secondary)
                        .help(snap.live ? "Live: memory + disk" : "Disk only")
                    VStack(alignment: .leading) {
                        Text(snap.name)
                        Text(snap.created.formatted(date: .abbreviated, time: .standard)
                             + (snap.live ? " · live" : " · disk"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if snap.live {
                        Button("Resume") { start(recovery: false, snapshot: snap.name) }
                            .disabled(!controller.canStart)
                            .help("Restore this snapshot's disk and memory, and continue where it left off")
                    }
                    Button("Restore…") { confirmRestore = snap }
                        .disabled(!controller.canStart)
                        .help("Roll the disk back to this snapshot (VM stopped)")
                    Button {
                        confirmDelete = snap
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete snapshot")
                }
            }
            HStack {
                Spacer()
                Button("Take Snapshot…") { showSnapshotSheet = true }
                    .disabled(controller.isInstalling || controller.isBusyElsewhere || controller.snapshotInProgress)
            }
        } header: {
            Text("Snapshots")
        } footer: {
            Text("Disk snapshots are taken while the VM is stopped. Live snapshots pause a running guest and also save its memory, so Resume continues from that moment. Disk contents are qcow2 internal snapshots inside each disk file; macvm handles them itself.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Driver testing

    private var driverSection: some View {
        Section("Testing a DriverKit driver in this guest") {
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Start in macOS Recovery → Utilities → Terminal → `csrutil disable`, then restart.")
                Text("2. In the guest: `sudo \"/Volumes/My Shared Files/\(SharedFolder.toolsShareName)/enable-driver-dev.sh\"`, then restart.")
                Text("3. Sign the dext and app ad-hoc with their entitlements (no provisioning profile), share the build folder, and activate. Approve the extension once in the guest's System Settings.")
                Text("No device registration in your developer account is needed; these relaxations stay inside this guest.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .textSelection(.enabled)
        }
    }

    private func binding<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}

private struct CopyRow: View {
    let label: String
    let text: String

    var body: some View {
        LabeledContent(label) {
            HStack {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy")
            }
        }
    }
}

private struct SnapshotSheet: View {
    @ObservedObject var controller: VMController
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var live = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Take Snapshot").font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
            if controller.isRunningHere {
                if let problem = controller.liveSnapshotProblem {
                    Text("Live snapshots are unavailable with this configuration: \(problem)")
                        .font(.caption).foregroundStyle(.red)
                } else {
                    Text("Live snapshot: the guest pauses briefly while its memory and disk are saved.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Disk snapshot of the stopped VM.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Take Snapshot") {
                    controller.saveSnapshot(name: name, live: controller.isRunningHere)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || (controller.isRunningHere && controller.liveSnapshotProblem != nil))
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            name = "snap-" + Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                .replacingOccurrences(of: ":", with: "")
        }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
