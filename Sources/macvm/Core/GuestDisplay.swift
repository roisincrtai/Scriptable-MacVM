import AppKit
import Carbon.HIToolbox
import Foundation
import ScreenCaptureKit
import Virtualization

/// One synthetic input action for the guest display.
///
/// Coordinates are pixels in the guest screenshot (`macvm screenshot`),
/// origin top-left — take a screenshot, find the target, click it.
struct InputAction: Codable {
    enum Kind: String, Codable { case key, type, click, move, drag, scroll }
    var kind: Kind
    /// key: one or more space-separated chords, e.g. "cmd+space", "return", "shift+tab tab".
    var keys: String?
    /// type: literal text (US keyboard layout; ASCII).
    var text: String?
    var x: Double?
    var y: Double?
    /// drag: end point.
    var x2: Double?
    var y2: Double?
    /// click: "left" (default) or "right".
    var button: String?
    /// click: 1 (default) or 2 for a double-click.
    var count: Int?
    /// scroll: pixels; positive dy scrolls content down (like a trackpad swipe up).
    var dx: Double?
    var dy: Double?
}

/// Drives a guest through its VZVirtualMachineView: synthesised key and
/// mouse events go straight to the view (which forwards them to the guest),
/// and screenshots capture the view's own window.  Main thread only.
enum GuestDisplay {

    // MARK: Input

    static func perform(_ action: InputAction, on view: GuestDisplayView) throws -> String {
        var result = ""
        try view.inject { result = try performUnlocked(action, on: view) }
        return result
    }

    private static func performUnlocked(_ action: InputAction, on view: VZVirtualMachineView) throws -> String {
        guard let window = view.window else { throw MacVMError("the display view has no window") }
        switch action.kind {
        case .key:
            guard let keys = action.keys, !keys.isEmpty else { throw MacVMError("key needs keys, e.g. \"cmd+space\"") }
            for chord in keys.split(separator: " ") {
                try pressChord(String(chord), view: view)
            }
            return "pressed \(keys)"

        case .type:
            guard let text = action.text else { throw MacVMError("type needs text") }
            for ch in text {
                guard let (code, shift) = KeyMap.character(ch) else {
                    throw MacVMError("cannot type \"\(ch)\" (US layout, ASCII only)")
                }
                press(code: code, modifiers: shift ? [.shift] : [], characters: String(ch), view: view)
            }
            return "typed \(text.count) character(s)"

        case .move:
            let p = try point(action.x, action.y, view: view)
            post(mouse: .mouseMoved, at: p, window: window, view: view)
            return "moved to \(fmt(action.x)),\(fmt(action.y))"

        case .click:
            let p = try point(action.x, action.y, view: view)
            let right = (action.button ?? "left") == "right"
            let count = max(1, action.count ?? 1)
            post(mouse: .mouseMoved, at: p, window: window, view: view)
            for n in 1...count {
                post(mouse: right ? .rightMouseDown : .leftMouseDown, at: p, window: window, view: view, clicks: n)
                post(mouse: right ? .rightMouseUp : .leftMouseUp, at: p, window: window, view: view, clicks: n)
            }
            return "\(count == 2 ? "double-" : "")\(right ? "right-" : "")clicked \(fmt(action.x)),\(fmt(action.y))"

        case .drag:
            let a = try point(action.x, action.y, view: view)
            let b = try point(action.x2, action.y2, view: view)
            post(mouse: .mouseMoved, at: a, window: window, view: view)
            post(mouse: .leftMouseDown, at: a, window: window, view: view)
            let steps = 12
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let p = NSPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                post(mouse: .leftMouseDragged, at: p, window: window, view: view)
            }
            post(mouse: .leftMouseUp, at: b, window: window, view: view)
            return "dragged \(fmt(action.x)),\(fmt(action.y)) → \(fmt(action.x2)),\(fmt(action.y2))"

        case .scroll:
            if action.x != nil || action.y != nil {
                post(mouse: .mouseMoved, at: try point(action.x, action.y, view: view), window: window, view: view)
            }
            let dy = Int32(-(action.dy ?? 0))
            let dx = Int32(-(action.dx ?? 0))
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: dy, wheel2: dx, wheel3: 0),
                  let event = NSEvent(cgEvent: cg) else {
                throw MacVMError("cannot create scroll event")
            }
            view.scrollWheel(with: event)
            return "scrolled dx=\(fmt(action.dx)) dy=\(fmt(action.dy))"
        }
    }

    /// Screenshot pixel (top-left origin) -> window coordinates of the view.
    private static func point(_ x: Double?, _ y: Double?, view: VZVirtualMachineView) throws -> NSPoint {
        guard let x, let y else { throw MacVMError("this action needs x and y (screenshot pixels)") }
        let scale = view.window?.backingScaleFactor ?? 2
        let bounds = view.bounds
        let px = CGFloat(x) / scale
        let py = CGFloat(y) / scale
        guard px >= 0, py >= 0, px <= bounds.width, py <= bounds.height else {
            throw MacVMError("(\(fmt(x)),\(fmt(y))) is outside the \(Int(bounds.width * scale))x\(Int(bounds.height * scale)) display")
        }
        let local = NSPoint(x: px, y: view.isFlipped ? py : bounds.height - py)
        return view.convert(local, to: nil)
    }

    private static func post(mouse type: NSEvent.EventType, at p: NSPoint, window: NSWindow,
                             view: VZVirtualMachineView, clicks: Int = 1) {
        let pressure: Float = (type == .leftMouseDown || type == .rightMouseDown || type == .leftMouseDragged) ? 1 : 0
        guard let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: clicks, pressure: pressure) else { return }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    private static func pressChord(_ chord: String, view: VZVirtualMachineView) throws {
        var parts = chord.lowercased().split(separator: "+").map(String.init)
        guard let keyName = parts.popLast() else { throw MacVMError("empty key chord") }
        var modifiers: [KeyMap.Modifier] = []
        for m in parts {
            guard let mod = KeyMap.Modifier(name: m) else { throw MacVMError("unknown modifier \"\(m)\" in \(chord)") }
            modifiers.append(mod)
        }
        if let mod = KeyMap.Modifier(name: keyName), parts.isEmpty {
            // A lone modifier tap, e.g. "shift".
            modifierEvent(mod, flags: mod.flag, view: view)
            modifierEvent(mod, flags: [], view: view)
            return
        }
        guard let code = KeyMap.named(keyName) else { throw MacVMError("unknown key \"\(keyName)\" in \(chord)") }
        let chars = KeyMap.characters(forKey: keyName, shifted: modifiers.contains(.shift))
        press(code: code, modifiers: modifiers, characters: chars, view: view)
    }

    /// Modifier downs (flagsChanged), key down/up carrying the modifier
    /// flags and characters, modifier ups — the sequence a real keyboard
    /// produces.  Events are built with NSEvent.keyEvent so modifierFlags,
    /// characters and keyCode are all explicit.
    private static func press(code: CGKeyCode, modifiers: [KeyMap.Modifier], characters: String,
                              view: VZVirtualMachineView) {
        var flags: CGEventFlags = []
        for m in modifiers {
            flags.insert(m.flag)
            modifierEvent(m, flags: flags, view: view)
        }
        keyEvent(.keyDown, code: code, flags: flags, characters: characters, view: view)
        keyEvent(.keyUp, code: code, flags: flags, characters: characters, view: view)
        for m in modifiers.reversed() {
            flags.remove(m.flag)
            modifierEvent(m, flags: flags, view: view)
        }
    }

    /// The flags a real keyboard reports: device-independent bits, the
    /// left-hand device-dependent bit of each held modifier, and the
    /// non-coalesced bit (0x100).  The guest's keyboard needs the device
    /// bits to know which physical modifier is down.
    private static func modifierFlags(_ flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var raw = UInt(flags.rawValue) & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue
        raw |= 0x100
        if flags.contains(.maskShift) { raw |= 0x02 }        // NX_DEVICELSHIFTKEYMASK
        if flags.contains(.maskControl) { raw |= 0x01 }      // NX_DEVICELCTLKEYMASK
        if flags.contains(.maskAlternate) { raw |= 0x20 }    // NX_DEVICELALTKEYMASK
        if flags.contains(.maskCommand) { raw |= 0x08 }      // NX_DEVICELCMDKEYMASK
        return NSEvent.ModifierFlags(rawValue: raw)
    }

    private static func modifierEvent(_ m: KeyMap.Modifier, flags: CGEventFlags, view: VZVirtualMachineView) {
        guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifierFlags(flags),
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                           characters: "", charactersIgnoringModifiers: "",
                                           isARepeat: false, keyCode: UInt16(m.keyCode)) else { return }
        view.flagsChanged(with: event)
    }

    private static func keyEvent(_ type: NSEvent.EventType, code: CGKeyCode, flags: CGEventFlags,
                                 characters: String, view: VZVirtualMachineView) {
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifierFlags(flags),
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters.lowercased(),
                                           isARepeat: false, keyCode: UInt16(code)) else { return }
        if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
    }

    private static func fmt(_ v: Double?) -> String {
        guard let v else { return "?" }
        return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    // MARK: Screenshot

    /// PNG of the guest display, in the pixel space input actions use.
    static func screenshot(of view: GuestDisplayView, completion: @escaping (Result<Data, Error>) -> Void) {
        captureCGImage(of: view) { image in
            guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                return completion(.failure(MacVMError("screen capture failed")))
            }
            completion(.success(png))
        }
    }

    /// The display area as a CGImage (main-queue callback).
    static func captureCGImage(of view: GuestDisplayView, completion: @escaping (CGImage?) -> Void) {
        guard let window = view.window, window.isVisible else { return completion(nil) }
        let scale = window.backingScaleFactor
        let viewRect = view.convert(view.bounds, to: nil)          // window coords, bottom-left origin
        let windowHeight = window.frame.height
        let windowID = CGWindowID(window.windowNumber)

        let finish: (CGImage?) -> Void = { image in
            DispatchQueue.main.async {
                if let image,
                   let cropped = image.cropping(to: CGRect(x: viewRect.minX * scale,
                                                           y: (windowHeight - viewRect.maxY) * scale,
                                                           width: viewRect.width * scale,
                                                           height: viewRect.height * scale)) {
                    return completion(cropped)
                }
                // Fallback: ask AppKit to draw the view (may be blank for Metal content).
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    return completion(rep.cgImage)
                }
                completion(nil)
            }
        }

        // The current process's own windows need no Screen Recording permission.
        guard #available(macOS 14.4, *) else { return finish(nil) }
        SCShareableContent.getCurrentProcessShareableContent { content, _ in
            guard let scWindow = content?.windows.first(where: { $0.windowID == windowID }) else {
                return finish(nil)
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            config.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            config.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                finish(image)
            }
        }
    }
}

/// US ANSI virtual key codes.
enum KeyMap {
    enum Modifier {
        case command, shift, option, control, function

        init?(name: String) {
            switch name {
            case "cmd", "command", "meta", "super": self = .command
            case "shift": self = .shift
            case "opt", "option", "alt": self = .option
            case "ctrl", "control": self = .control
            case "fn": self = .function
            default: return nil
            }
        }

        var keyCode: CGKeyCode {
            switch self {
            case .command: return CGKeyCode(kVK_Command)
            case .shift: return CGKeyCode(kVK_Shift)
            case .option: return CGKeyCode(kVK_Option)
            case .control: return CGKeyCode(kVK_Control)
            case .function: return CGKeyCode(kVK_Function)
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .command: return .maskCommand
            case .shift: return .maskShift
            case .option: return .maskAlternate
            case .control: return .maskControl
            case .function: return .maskSecondaryFn
            }
        }
    }

    /// The characters a key produces (for the event's `characters`).
    static func characters(forKey name: String, shifted: Bool) -> String {
        switch name {
        case "return", "enter": return "\r"
        case "tab": return "\t"
        case "space": return " "
        case "escape", "esc": return "\u{1B}"
        case "delete", "backspace": return "\u{7F}"
        default:
            if name.count == 1 { return shifted ? name.uppercased() : name }
            return ""
        }
    }

    static func named(_ name: String) -> CGKeyCode? {
        if let special = specials[name] { return CGKeyCode(special) }
        if name.count == 1, let ch = name.first, let (code, _) = character(ch) { return code }
        return nil
    }

    private static let specials: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "escape": kVK_Escape, "esc": kVK_Escape,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "capslock": kVK_CapsLock,
    ]

    private static let unshifted: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
        ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
        " ": kVK_Space, "\n": kVK_Return, "\t": kVK_Tab,
    ]

    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".",
        "?": "/", "~": "`",
    ]

    /// Key code and whether Shift is needed to type `ch`.
    static func character(_ ch: Character) -> (CGKeyCode, Bool)? {
        if let code = unshifted[ch] { return (CGKeyCode(code), false) }
        if ch.isUppercase, let lower = ch.lowercased().first, let code = unshifted[lower] {
            return (CGKeyCode(code), true)
        }
        if let base = shifted[ch], let code = unshifted[base] { return (CGKeyCode(code), true) }
        return nil
    }
}
