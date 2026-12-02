import AppKit
import Virtualization

/// The guest display.  In debug mode (automation in control) it ignores the
/// human's keyboard and mouse; macvm's own injected events still reach the
/// guest because they are delivered inside `inject { }`.
///
/// The host pointer is never hidden.  VZVirtualMachineView normally grabs
/// the mouse (hiding the host pointer) when it enters the view; macvm stops
/// that grab, so the host pointer stays visible and the guest pointer simply
/// follows it.  While view-only, the host pointer is tinted so it is clear
/// that it does not drive the guest.
final class GuestDisplayView: VZVirtualMachineView {
    var locked = false {
        didSet {
            capturesSystemKeys = !locked
            window?.invalidateCursorRects(for: self)
            showHostPointer()
        }
    }
    private var injecting = 0
    private var pointerGuard: Timer?

    // Private VZVirtualMachineView hooks: the grab hides the host pointer
    // (CGDisplayHideCursor) and detaches it from the mouse.  Absolute
    // trackpad input needs neither.
    @objc(_canGrabMouseInput) func macvmCanGrabMouseInput() -> Bool { false }
    @objc(_grabMouseInput) func macvmGrabMouseInput() {}

    private static let viewOnlyPointer: NSCursor = {
        let arrow = NSCursor.arrow
        let base = arrow.image
        let tinted = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            NSColor.systemOrange.withAlphaComponent(0.85).set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return NSCursor(image: tinted, hotSpot: arrow.hotSpot)
    }()

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: locked ? Self.viewOnlyPointer : .arrow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pointerGuard?.invalidate()
        pointerGuard = nil
        guard window != nil else { return }
        // Belt and braces: if anything in the framework hides the pointer
        // anyway, show it again.
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.showHostPointer() }
        RunLoop.main.add(t, forMode: .common)
        pointerGuard = t
    }

    private func showHostPointer() {
        CGAssociateMouseAndMouseCursorPosition(1)
        var n = 0
        while !Self.hostPointerVisible() && n < 16 {
            CGDisplayShowCursor(CGMainDisplayID())
            n += 1
        }
    }

    /// CGCursorIsVisible is still exported but marked unavailable in Swift.
    private static let cursorIsVisible: (@convention(c) () -> Int32)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
    }()
    private static func hostPointerVisible() -> Bool { (cursorIsVisible?() ?? 1) != 0 }

    override func mouseEntered(with event: NSEvent) {
        if !blocked { super.mouseEntered(with: event) }
        showHostPointer()
    }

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
    private let bannerIcon = NSImageView()

    /// The human asked for control (after confirming); debug mode stays on.
    var onTakeControl: (() -> Void)?
    /// The human gives control back to automation.
    var onReleaseControl: (() -> Void)?
    private var humanHasControl = false
    /// Return false to keep the window open (e.g. to ask the guest to stop instead).
    var shouldClose: (() -> Bool)?
    var onClose: (() -> Void)?

    /// The window opens at the display's size on Retina: one guest pixel per
    /// screen pixel, so text is drawn natively, never scaled.  When resized,
    /// the guest's display follows the window (still 1:1) and the window keeps
    /// the display's aspect ratio.
    init(vm: VZVirtualMachine, title: String, pixelWidth: Int, pixelHeight: Int) {
        view = GuestDisplayView()
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = true
        let pixelsPerPoint: CGFloat = 2

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(pixelWidth) / pixelsPerPoint,
                                              height: CGFloat(pixelHeight) / pixelsPerPoint),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.contentAspectRatio = NSSize(width: pixelWidth, height: pixelHeight)
        super.init()

        bannerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        bannerLabel.textColor = .labelColor
        bannerLabel.lineBreakMode = .byTruncatingTail
        bannerButton.bezelStyle = .rounded
        bannerButton.controlSize = .small
        bannerButton.target = self
        bannerButton.action = #selector(takeControl)
        let row = NSStackView(views: [bannerIcon, bannerLabel, NSView(), bannerButton])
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

    /// Shows the window.  `activate` only for a direct action of the person
    /// in the app (a click on Start or Show Window): the app comes forward
    /// with the window as key.  Anything else (CLI, automation, a VM that
    /// starts by itself) never takes focus and never covers the windows of
    /// the app the person is using: with the app in the background the
    /// window goes behind everything; with the app in front it joins the
    /// app's windows without becoming key.
    func show(activate: Bool) {
        if activate {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else if NSApp.isActive {
            window.orderFront(nil)
        } else {
            window.orderBack(nil)
        }
    }

    /// Debug mode: view-only display plus a banner.  `allowTakeControl`
    /// shows the confirmation-guarded override button.
    func setLocked(_ locked: Bool, message: String, allowTakeControl: Bool = true) {
        view.locked = locked
        banner.isHidden = !locked
        bannerLabel.stringValue = message
        bannerButton.isHidden = !allowTakeControl
        bannerButton.title = "Take Control"
        humanHasControl = false
        bannerIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        setTitleSuffix(locked ? "view only" : nil)
    }

    /// Debug-mode banner for `name`.  Locked until the human takes control;
    /// after that the banner stays, so it is clear automation is still active.
    func setDebug(_ debug: Bool, humanControl: Bool, name: String) {
        guard debug else { return setLocked(false, message: "") }
        if humanControl {
            view.locked = false
            banner.isHidden = false
            bannerLabel.stringValue = "Debug mode: you have control of \(name). Release control to hand it back to automation."
            bannerButton.isHidden = onReleaseControl == nil
            bannerButton.title = "Release Control"
            humanHasControl = true
            bannerIcon.image = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)
            setTitleSuffix("debug mode")
        } else {
            setLocked(true, message: "Debug mode: automation is controlling \(name). View only.")
        }
    }

    private func setTitleSuffix(_ suffix: String?) {
        let base = window.title.components(separatedBy: " — ").first ?? window.title
        window.title = suffix.map { "\(base) — \($0)" } ?? base
    }

    @objc private func takeControl() {
        if humanHasControl { onReleaseControl?(); return }
        let alert = NSAlert()
        alert.messageText = "Take control from automation?"
        alert.informativeText = "Your keyboard and mouse reach the guest and the app's controls unlock. Debug mode stays on: automation keeps running and may be in the middle of something."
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
