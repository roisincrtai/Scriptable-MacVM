import AppKit
import SwiftUI

/// An icon by name: an SF Symbol, or one of macvm's own OS glyphs (vector
/// shapes drawn in code, solid like SF Symbols).  Every icon sits centred
/// in the same box, so rows line up whatever the glyph's own proportions.
struct MachineIcon: View {
    static let linux = GuestFamily.linuxIcon
    static let bsd = GuestFamily.bsdIcon

    let name: String
    /// Point size, like an SF Symbol's font size.
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch name {
            case Self.linux: GlyphView(glyph: .penguin).frame(width: size * 1.25, height: size * 1.25)
            case Self.bsd: GlyphView(glyph: .daemon).frame(width: size * 1.25, height: size * 1.25)
            default: Image(systemName: name).font(.system(size: size))
            }
        }
        .frame(width: size * 1.5, height: size * 1.3)
    }
}

/// The icon of a VM: its OS for a base VM, the clone kind otherwise.
struct VMIcon: View {
    let settings: VMSettings?
    var size: CGFloat = 13

    var body: some View {
        MachineIcon(name: Self.name(settings), size: size)
    }

    static func name(_ settings: VMSettings?) -> String {
        if settings?.disposable != nil { return "flame" }
        if settings?.linked != nil { return "link" }
        return GuestFamily(os: settings?.os).iconName
    }
}

// MARK: - Glyphs

/// The guest OS glyphs: vector images in share/icons/ (os-linux.svg,
/// os-bsd.svg), copied into the app's Resources by build.sh and drawn as
/// template images, so they take the current foreground style.
private enum Glyph {
    case penguin, daemon
    var resource: String { self == .penguin ? "os-linux" : "os-bsd" }
}

private enum GlyphImages {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String) -> NSImage? {
        if let img = cache[name] { return img }
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        cache[name] = img
        return img
    }
}

private struct GlyphView: View {
    let glyph: Glyph

    var body: some View {
        if let img = GlyphImages.image(glyph.resource) {
            Image(nsImage: img)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        } else {
            Image(systemName: "desktopcomputer").resizable().scaledToFit()
        }
    }
}
