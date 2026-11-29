import AppKit
import Virtualization

/// The guest display.  In debug mode (automation in control) it ignores the
/// human's keyboard and mouse; macvm's own injected events still reach the
/// guest because they are delivered inside `inject { }`.
final class GuestDisplayView: VZVirtualMachineView {
    var locked = false {
        didSet { capturesSystemKeys = !locked }
    }
    private var injecting = 0

    /// Runs `body` with input allowed, for macvm's synthesised events.
    func inject(_ body: () throws -> Void) rethrows {
        injecting += 1
        defer { injecting -= 1 }
        try body()
    }

    private var blocked: Bool { locked && injecting == 0 }

    override func keyDown(with event: NSEvent) { if !blocked { super.keyDown(with: event) } }
    override func keyUp(with event: NSEvent) { if !blocked { super.keyUp(with: event) } }
    override func flagsChanged(with event: NSEvent) { if !blocked { super.flagsChanged(with: event) } }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        blocked ? true : super.performKeyEquivalent(with: event)
    }
    override func mouseDown(with event: NSEvent) { if !blocked { super.mouseDown(with: event) } }
    override func mouseUp(with event: NSEvent) { if !blocked { super.mouseUp(with: event) } }
    override func mouseDragged(with event: NSEvent) { if !blocked { super.mouseDragged(with: event) } }
    override func mouseMoved(with event: NSEvent) { if !blocked { super.mouseMoved(with: event) } }
    override func rightMouseDown(with event: NSEvent) { if !blocked { super.rightMouseDown(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !blocked { super.rightMouseUp(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { if !blocked { super.rightMouseDragged(with: event) } }
    override func otherMouseDown(with event: NSEvent) { if !blocked { super.otherMouseDown(with: event) } }
    override func otherMouseUp(with event: NSEvent) { if !blocked { super.otherMouseUp(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { if !blocked { super.otherMouseDragged(with: event) } }
    override func scrollWheel(with event: NSEvent) { if !blocked { super.scrollWheel(with: event) } }
    override func magnify(with event: NSEvent) { if !blocked { super.magnify(with: event) } }
    override func rotate(with event: NSEvent) { if !blocked { super.rotate(with: event) } }
}

/// A window showing one guest: an optional banner on top (debug mode /
/// installing) and the display below.  Screenshots capture only the display
/// view, never the banner.  Main thread only.
final class GuestDisplayWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let view: GuestDisplayView
    private let banner = NSVisualEffectView()
    private let bannerLabel = NSTextField(labelWithString: "")
    private let bannerButton = NSButton(title: "Take Control", target: nil, action: nil)

    /// The human asked to leave debug mode (after confirming).
    var onTakeControl: (() -> Void)?
    /// Return false to keep the window open (e.g. to ask the guest to stop instead).
    var shouldClose: (() -> Bool)?
    var onClose: (() -> Void)?

    init(vm: VZVirtualMachine, title: String, pixelWidth: Int, pixelHeight: Int) {
        view = GuestDisplayView()
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = true

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(pixelWidth) / 2,
                                              height: CGFloat(pixelHeight) / 2),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()

        bannerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        bannerLabel.textColor = .labelColor
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerButton.bezelStyle = .rounded
        bannerButton.controlSize = .small
        bannerButton.target = self
        bannerButton.action = #selector(takeControl)
        let row = NSStackView(views: [NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil) ?? NSImage()),
                                      bannerLabel, NSView(), bannerButton])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        banner.material = .headerView
        banner.blendingMode = .withinWindow
        banner.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            row.topAnchor.constraint(equalTo: banner.topAnchor),
            row.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
        ])

        let stack = NSStackView(views: [banner, view])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            view.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        banner.isHidden = true

        window.title = title
        window.contentView = stack
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    /// Shows the window.  Automation-started windows come to the front
    /// without taking keyboard focus from the app the person is using.
    func show(activate: Bool) {
        if activate {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            window.orderFrontRegardless()
        }
    }

    /// Debug mode: view-only display plus a banner.  `allowTakeControl`
    /// shows the confirmation-guarded override button.
    func setLocked(_ locked: Bool, message: String, allowTakeControl: Bool = true) {
        view.locked = locked
        banner.isHidden = !locked
        bannerLabel.stringValue = message
        bannerButton.isHidden = !allowTakeControl
        let base = window.title.components(separatedBy: " — ").first ?? window.title
        window.title = locked ? "\(base) — view only" : base
    }

    @objc private func takeControl() {
        let alert = NSAlert()
        alert.messageText = "Take control from automation?"
        alert.informativeText = "Debug mode ends: your keyboard and mouse reach the guest again and the app's controls unlock. Automation may be in the middle of something."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Take Control")
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { self.onTakeControl?() }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldClose?() ?? true
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    func close() {
        shouldClose = nil
        window.close()
    }
}
