import AppKit
import SwiftUI
import Virtualization

struct VMDetailView: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var controller: VMController

    @State private var showSnapshotSheet = false
    @State private var confirmRestore: SnapshotMeta?
    @State private var confirmDelete: SnapshotMeta?
    @State private var confirmTakeControl = false
    @State private var confirmDiscard = false
    @State private var confirmCompact = false
    @State private var addExtraKind: ExtraDisk.Kind?
    @State private var confirmRemoveExtra: String?
    @State private var extraError: String?
    @State private var customDisplay = false
    @State private var customWidth = 1920
    @State private var customHeight = 1200
    @State private var dnsText = ""
    @State private var ipText = ""
    @State private var networkError: String?

    var body: some View {
        Form {
            if controller.debugMode && controller.humanControl {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Debug mode — you have control").font(.headline)
                        }
                        Spacer()
                        Button("Release Control") { controller.releaseControl() }
                    }
                }
            } else if controller.debugMode {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Debug mode — automation is in control").font(.headline)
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
                accountSection
                hardwareSection
                networkSection
                disksSection
                sharesSection
                snapshotsSection
            }
            }
            .disabled(controller.inputLocked)
            // Readable (and scrollable) in debug mode too.
            activitySection
            Section {
                HStack {
                    Button("Show in Finder") { controller.revealInFinder() }
                    Spacer()
                    Button("Rename…") { library.action = .renameVM(controller) }
                        .disabled(controller.isRunningHere || controller.isInstalling || controller.isBusyElsewhere)
                    Button("Delete…", role: .destructive) { library.action = .deleteVM(controller) }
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
            Button("Take Control", role: .destructive) { controller.takeControl() }
        } message: {
            Text("Your keyboard and mouse reach the guest and these controls unlock. Debug mode stays on: automation keeps running and may be in the middle of something.")
        }
        .confirmationDialog("Discard the saved state of \"\(controller.name)\"?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { try? controller.discardSuspended() }
        } message: {
            Text("The next start boots the guest afresh. Anything it had not saved to disk is lost, as after a power cut.")
        }
        .confirmationDialog("Compact the disks of \"\(controller.name)\"?", isPresented: $confirmCompact) {
            Button("Compact") { controller.compact() }
        } message: {
            Text("Gives back host space taken by zeroed and freed blocks. The guest's data and snapshots are unchanged. This reads every used block and can take a few minutes.")
        }
        .sheet(item: $addExtraKind) { kind in
            AddExtraDiskSheet(kind: kind) { bytes, label in
                do { try controller.addExtraDisk(kind: kind, bytes: bytes, label: label); extraError = nil } catch { extraError = "\(error)" }
            }
        }
        .confirmationDialog("Remove disk \"\(confirmRemoveExtra ?? "")\"?", isPresented: binding($confirmRemoveExtra)) {
            Button("Remove Disk", role: .destructive) {
                if let label = confirmRemoveExtra {
                    do { try controller.removeExtraDisk(label); extraError = nil } catch { extraError = "\(error)" }
                }
            }
        } message: {
            Text("A file disk's image is deleted with it. This cannot be undone.")
        }
        .sheet(isPresented: $customDisplay) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Display size").font(.headline)
                HStack {
                    TextField("Width", value: $customWidth, format: .number.grouping(.never)).frame(width: 90)
                    Text("×")
                    TextField("Height", value: $customHeight, format: .number.grouping(.never)).frame(width: 90)
                    Text("pixels")
                }
                HStack {
                    Spacer()
                    Button("Cancel") { customDisplay = false }.keyboardShortcut(.cancelAction)
                    Button("Set") {
                        do { try controller.setDisplay(width: customWidth, height: customHeight); customDisplay = false }
                        catch { controller.note("\(error)", error: true); customDisplay = false }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!(640...8192).contains(customWidth) || !(480...8192).contains(customHeight))
                }
            }
            .padding(20)
        }
    }

    // MARK: Header

    private var header: some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: controller.settings?.disposable != nil ? "flame" : "desktopcomputer")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.name).font(.title2.bold())
                    Text(controller.statusLine).foregroundStyle(.secondary)
                    if let link = controller.settings?.linked {
                        Button("Linked VM on \(link.parent) › \(link.snapshot)") {
                            if let parent = library.controller(named: link.parent) {
                                library.selection = LibraryModel.snapshotTag(parent, link.snapshot)
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    if let d = controller.settings?.disposable {
                        Button("Disposable clone of \(d.parent) › \(d.snapshot): in memory only, gone when it stops") {
                            if let parent = library.controller(named: d.parent) {
                                library.selection = LibraryModel.snapshotTag(parent, d.snapshot)
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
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
            if controller.isPaused {
                Button("Resume") { controller.resume() }
            } else {
                Button("Pause") { controller.pause() }
                    .help("Freeze the guest in memory; Resume continues it")
            }
            Button("Suspend") { controller.suspend() }
                .help("Save the guest's state to disk and stop; the next start resumes it")
                .disabled(controller.liveSnapshotProblem != nil || controller.settings?.disposable != nil)
            Button("Shut Down") { controller.stop() }
            Button("Power Off", role: .destructive) { controller.stop(force: true) }
                .help("Immediate power-off, like pulling the plug")
        } else if controller.isSuspended {
            Button("Resume") { start(recovery: false) }
                .disabled(!controller.canStart)
            Button("Discard Saved State…", role: .destructive) { confirmDiscard = true }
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
        controller.start(recovery: recovery, resumingSnapshot: snapshot, activate: true)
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
            LabeledContent("Control socket", value: controller.bundle.controlSocketURL.path)
                .font(.caption)
        } header: {
            Text("Automation")
        }
    }

    // MARK: Activity

    private var activitySection: some View {
        Section {
            ActivityLogView(controller: controller)
                .frame(height: 160)
        } header: {
            HStack {
                Text("Activity")
                Spacer()
                Button("Open in Window") { openWindow(id: "activity", value: controller.id) }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    // MARK: Disks

    @State private var newDiskGB = 20

    private var disksSection: some View {
        Section {
            ForEach(Array((controller.settings?.diskSizes ?? []).enumerated()), id: \.offset) { index, bytes in
                LabeledContent("disk\(index)", value: formatBytes(bytes) + (index == 0 ? " (boot)" : ""))
            }
            if let link = controller.settings?.linked {
                LabeledContent("Stored in", value: "\(link.storage)'s disk files (linked: no copy)")
            } else if let d = controller.settings?.disposable {
                LabeledContent("Reads", value: "\(d.parent) › \(d.snapshot) (read-only)")
                LabeledContent("Writes", value: "RAM cache, then a temporary file; dropped when it stops")
            } else {
                LabeledContent("Host space used", value: formatBytes(controller.bundle.diskAllocatedBytes ?? 0))
            }
            ForEach(controller.settings?.nbdDisks ?? [], id: \.url) { d in
                let u = URL(string: d.url)
                LabeledContent(d.label ?? (u?.isFileURL == true ? "image" : "NBD"),
                               value: (u?.isFileURL == true ? u!.path + " (attached image, not owned by macvm)" : "NBD " + d.url)
                                   + (d.readOnly ? " (read-only)" : ""))
            }
            ForEach(controller.settings?.extraDiskList ?? [], id: \.label) { d in
                HStack {
                    LabeledContent(d.label, value: formatBytes(d.bytes) + (d.kind == .ram ? " RAM disk, emptied at every stop"
                        : controller.bundle.isDisposableClone ? " file disk, exists only while it runs" : " file disk"))
                    Button { confirmRemoveExtra = d.label } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .disabled(!controller.canEditHardware)
                        .help("Remove this disk (VM stopped)")
                }
            }
            HStack {
                Spacer()
                Button("Add File Disk…") { addExtraKind = .file }
                    .disabled(!controller.canEditHardware)
                    .help("A sparse raw image macvm owns, seen by the guest as a real disk")
                Button("Add RAM Disk…") { addExtraKind = .ram }
                    .disabled(!controller.canEditHardware)
                    .help("A disk in memory, emptied at every stop")
            }
            if let extraError { Text(extraError).font(.caption).foregroundStyle(.red) }
            HStack {
                Stepper("New disk: \(newDiskGB) GB", value: $newDiskGB, in: 1...2000, step: newDiskGB < 10 ? 1 : 10)
                Button("Add Disk") { _ = try? controller.addDisk(gigabytes: newDiskGB) }
                    .disabled(!controller.canEditHardware || controller.settings?.linked != nil || controller.settings?.disposable != nil)
            }
            HStack {
                if let p = controller.compactProgress {
                    ProgressView(value: p) { Text("Compacting…") }
                } else {
                    Text("Reclaim host space").foregroundStyle(.secondary)
                    Spacer()
                    Button("Compact Disks…") { confirmCompact = true }
                        .disabled(controller.isRunningHere || controller.isInstalling || controller.isBusyElsewhere
                                  || controller.settings?.linked != nil || controller.settings?.disposable != nil)
                        .help(controller.isRunningHere ? "Stop the VM to compact its disks" : "Give back space taken by zeroed and freed blocks")
                }
            }
        } header: {
            Text("Disks")
        }
    }

    // MARK: Guest account

    @State private var accountUser = ""
    @State private var accountPassword = ""
    @State private var accountMessage: String?

    private var accountSection: some View {
        Section {
            TextField("User", text: $accountUser, prompt: Text("short name in the guest"))
                .onAppear { accountUser = controller.settings?.guestAccount?.user ?? "" }
            SecureField("Password", text: $accountPassword,
                        prompt: Text(controller.settings?.guestAccount == nil ? "not set" : "unchanged"))
            HStack {
                if let accountMessage { Text(accountMessage).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Save") {
                    do {
                        try controller.setAccount(user: accountUser, password: accountPassword, fullName: nil)
                        accountPassword = ""
                        accountMessage = "saved"
                    } catch { accountMessage = "\(error)" }
                }
                .disabled(accountUser.isEmpty || accountPassword.isEmpty)
            }
        } header: {
            Text("Guest account")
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
                let current = "\(s.displayWidth)x\(s.displayHeight)"
                Picker("Display", selection: Binding(get: { current }, set: { v in
                    if v == "custom" {
                        customWidth = s.displayWidth; customHeight = s.displayHeight; customDisplay = true
                    } else if let (w, h) = AppDefaults.displaySize(v) {
                        do { try controller.setDisplay(width: w, height: h) } catch { controller.note("\(error)", error: true) }
                    }
                })) {
                    ForEach((AppDefaults.displayPresets + [current]).uniqued(), id: \.self) {
                        Text($0.replacingOccurrences(of: "x", with: " × ") + " px").tag($0)
                    }
                    Divider()
                    Text("Custom…").tag("custom")
                }
                .disabled(controller.inputLocked || controller.isSuspended)
                .help(controller.isRunningHere ? "Applies to the running guest at once" : "Applies at the next start")
                if controller.isSuspended {
                    Text("Suspended: resume it or discard the saved state to change hardware.").font(.caption).foregroundStyle(.secondary)
                } else if !controller.canEditHardware {
                    Text("Stop the VM to change CPUs or memory.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Network

    private var networkSection: some View {
        let net = controller.settings?.network ?? NetworkSettings()
        let config = PrivateNetworkConfig.load()
        return Section {
            LabeledContent("Mode", value: config.mode == "bridged" ? "Bridged (\(config.bridgeInterface ?? ""))" : "NAT")
            LabeledContent("MAC address", value: controller.settings?.macAddress ?? "")
            if config.mode == "nat" {
                HStack {
                    TextField("Address", text: $ipText)
                        .onAppear { ipText = net.ip ?? "" }
                    Button("Set") {
                        var n = net
                        n.ip = ipText.trimmingCharacters(in: .whitespaces).isEmpty ? nil : ipText.trimmingCharacters(in: .whitespaces)
                        apply(n)
                    }
                    .disabled(ipText == (net.ip ?? ""))
                }
                LabeledContent("Gateway", value: config.hostAddress ?? "")
            } else if let ip = controller.ip {
                LabeledContent("Address", value: ip)
            }
            if let networkError { Text(networkError).foregroundStyle(.red).font(.caption) }
        } header: {
            Text("Network")
        }
    }

    private func apply(_ n: NetworkSettings) {
        do { try controller.setNetwork(n); networkError = nil } catch { networkError = "\(error)" }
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
                    .disabled(controller.isInstalling || controller.isBusyElsewhere || controller.snapshotInProgress
                              || controller.settings?.disposable != nil)
                    .help(controller.settings?.disposable != nil ? "A disposable clone keeps no state to snapshot" : "")
            }
        } header: {
            Text("Snapshots")
        }
    }

    private func binding<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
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

/// Size and label of a new file or RAM disk.
private struct AddExtraDiskSheet: View {
    let kind: ExtraDisk.Kind
    let onAdd: (UInt64, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var size = "8G"
    @State private var label = ""

    private var bytes: UInt64? { (try? CLI.parseSize(size)).flatMap { $0 > 0 && $0 % 512 == 0 ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(kind == .ram ? "Add RAM Disk" : "Add File Disk").font(.headline)
            Text(kind == .ram
                 ? "Served from memory as the guest writes; emptied at every stop. All RAM disks share one limit (Hardware)."
                 : "A sparse raw image macvm owns. A disposable clone's is new and empty at every start.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Size", text: $size, prompt: Text("e.g. 8G, 512M")).textFieldStyle(.roundedBorder)
            TextField("Label", text: $label, prompt: Text("automatic (\(kind.rawValue)1, …); the guest's serial number"))
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    if let bytes { onAdd(bytes, label.isEmpty ? nil : label) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(bytes == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
