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
    /// `macvm app quit`: quit without the confirmation alert.
    static var quitWithoutAsking = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A single instance: if MacVM already runs (from any copy of the
        // app), quit this one.
        let me = ProcessInfo.processInfo.processIdentifier
        let ids = [Bundle.main.bundleIdentifier ?? "com.cetuslab.macvm"]
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.processIdentifier != me && ids.contains($0.bundleIdentifier ?? "") && !$0.isTerminated
        }) {
            // No activation: a second copy started by a script must not
            // bring the app forward over what the person is doing.
            exit(0)
        }
        LogFiles.setProcessLog(Library.logsDirectory.appendingPathComponent("app.log"))
        Library.cleanTmp()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also needed when the binary is started from a terminal.  No
        // activation here: a launch by the person (Finder, Dock) is brought
        // forward by the system; a launch by the CLI (`macvm app open`,
        // `macvm start`) asks it not to, and stays in the background.
        NSApp.setActivationPolicy(.regular)
        // The library (and with it the control socket the CLI talks to)
        // starts now, not when its window first appears: a launch in the
        // background (`macvm app open`) shows no window.
        _ = LibraryModel.shared
        PortForwarder.shared.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Running disposable clones are powered off without asking: they
        // are gone at quit by design.
        let busy = LibraryModel.shared.runningKeptCount
        guard busy > 0, !AppDelegate.quitWithoutAsking else { return .terminateNow }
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

    /// Dock icon clicked: with no window on screen, bring back the display of
    /// every running VM, or the library window when none runs.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag { return true }
        let running = LibraryModel.shared.controllers.filter { $0.isRunningHere }
        if running.isEmpty {
            showLibrary()
        } else {
            for c in running { c.showDisplay() }
        }
        return false
    }

    /// Dock icon menu: a "Show" item per running VM and the library.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        for c in LibraryModel.shared.controllers where c.isRunningHere {
            let item = NSMenuItem(title: "Show \(c.name)", action: #selector(showVM(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.id
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let lib = NSMenuItem(title: "Show Library", action: #selector(showLibraryItem(_:)), keyEquivalent: "")
        lib.target = self
        menu.addItem(lib)
        return menu
    }

    @objc private func showVM(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let c = LibraryModel.shared.controller(id) else { return }
        NSApp.activate(ignoringOtherApps: true)
        c.showDisplay()
    }

    @objc private func showLibraryItem(_ sender: NSMenuItem) { showLibrary() }

    private func showLibrary() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("library") == true && $0.isVisible }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            LibraryModel.shared.openLibraryWindow?()
        }
    }
}

/// Window › Activity Log: the selected VM's log in its own window.
private struct ActivityMenuItem: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Menu items live as long as the app: keep a way to reopen the
        // library window after it was closed (Dock icon, Dock menu).
        let _ = installOpener()
        Button("Activity Log") {
            let id = library.snapshotSelection?.0.id ?? library.controller(library.selection)?.id
            if let id { openWindow(id: "activity", value: id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .option])
    }

    private func installOpener() {
        let open = openWindow
        DispatchQueue.main.async { LibraryModel.shared.openLibraryWindow = { open(id: "library") } }
    }
}
