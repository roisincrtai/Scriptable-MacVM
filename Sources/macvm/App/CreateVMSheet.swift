import AppKit
import SwiftUI
import Virtualization

struct CreateVMSheet: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = "test"
    @State private var cpus = AppDefaults.cpus
    @State private var memoryGB = AppDefaults.memoryGB
    @State private var diskGB = AppDefaults.diskGB
    @State private var ipsw: URL?
    @State private var error: String?

    private let maxCPUs = min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, ProcessInfo.processInfo.processorCount)
    private let maxMemoryGB = Int(min(VZVirtualMachineConfiguration.maximumAllowedMemorySize,
                                      ProcessInfo.processInfo.physicalMemory) >> 30)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name)
                    Stepper("CPUs: \(cpus)", value: $cpus, in: 2...max(2, maxCPUs))
                    Stepper("Memory: \(memoryGB) GB", value: $memoryGB, in: 4...max(4, maxMemoryGB))
                    Stepper("Disk: \(diskGB) GB", value: $diskGB, in: 40...2000, step: 10)
                }
                Section("macOS") {
                    HStack {
                        Text(ipsw?.lastPathComponent ?? "Latest version supported by this Mac")
                            .foregroundStyle(ipsw == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if ipsw != nil {
                            Button("Use Latest") { ipsw = nil }
                        }
                        Button("Choose IPSW…", action: chooseIPSW)
                    }
                    if ipsw == nil {
                        Text("Downloads the restore image from Apple (about 15 GB) into ~/Downloads, and reuses it next time.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("Location", value: Library.root.appendingPathComponent(name).path)
                        .font(.caption)
                }
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create and Install") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty)
            }
            .padding()
        }
        .frame(width: 520)
    }

    private func chooseIPSW() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "ipsw") ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { ipsw = panel.url }
    }

    private func create() {
        var options = InstallOptions()
        options.cpus = cpus
        options.memoryGB = UInt64(memoryGB)
        options.diskGB = UInt64(diskGB)
        options.ipsw = ipsw
        if let (w, h) = AppDefaults.displaySize(AppDefaults.display) {
            options.displayWidth = w
            options.displayHeight = h
        }
        options.network = PrivateNetworkConfig.load().newVMNetwork(dns: AppDefaults.dns.isEmpty ? nil : AppDefaults.dns)
        do {
            try FileManager.default.createDirectory(at: Library.root, withIntermediateDirectories: true)
            try library.create(name: name, options: options)
            dismiss()
        } catch {
            self.error = "\(error)"
        }
    }
}
