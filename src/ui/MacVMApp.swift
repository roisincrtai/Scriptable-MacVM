import AppKit
import SwiftUI

/// The human-facing UI.  Started from main.swift when no CLI command is given.
struct MacVMApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var library = LibraryModel.shared

    var body: some Scene {
        WindowGroup("Scriptable MacVM", id: "library") {
            LibraryView()
                .environmentObject(library)
                .frame(minWidth: 820, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Virtual Machine…") { library.showCreate = true }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .windowList) {
                ActivityMenuItem().environmentObject(library)
            }
        }

        WindowGroup("Activity", id: "activity", for: String.self) { $id in
            ActivityWindow(controllerID: id)
                .environmentObject(library)
        }

    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also needed when the binary is started from a terminal.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let busy = LibraryModel.shared.runningCount
        guard busy > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = busy == 1 ? "A virtual machine is running." : "\(busy) virtual machines are running."
        alert.informativeText = "Quitting powers them off immediately (like pulling the plug) and cancels any install in progress."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Power Off and Quit")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        LibraryModel.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

/// Window › Activity Log: the selected VM's log in its own window.
private struct ActivityMenuItem: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Activity Log") {
            let id = library.snapshotSelection?.0.id ?? library.controller(library.selection)?.id
            if let id { openWindow(id: "activity", value: id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .option])
    }
}
