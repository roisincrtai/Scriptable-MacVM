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

// MARK: - Glyphs (our own drawings, in a unit square)

private enum Glyph { case penguin, daemon }

/// Fills the glyph's solid parts, then punches its holes, as one mask, so
/// the result takes the current foreground style in a single shade.
private struct GlyphView: View {
    let glyph: Glyph

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            Rectangle()
                .mask {
                    ZStack {
                        // Each solid piece is its own fill, so overlaps never cancel out.
                        GlyphShape(glyph: glyph, part: .solid).fill()
                        GlyphShape(glyph: glyph, part: .solid2).fill()
                        GlyphShape(glyph: glyph, part: .holes).fill().blendMode(.destinationOut)
                        GlyphShape(glyph: glyph, part: .inlays).fill()
                    }
                    .compositingGroup()
                }
                .frame(width: s, height: s)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct GlyphShape: Shape {
    enum Part { case solid, solid2, holes, inlays }
    let glyph: Glyph
    let part: Part

    func path(in r: CGRect) -> Path {
        let u = Unit(r)
        switch (glyph, part) {
        case (.penguin, .solid): return penguinSolid(u)
        case (.penguin, .solid2): return penguinHead(u)
        case (.penguin, .holes): return penguinHoles(u)
        case (.penguin, .inlays): return penguinInlays(u)
        case (.daemon, .solid): return daemonSolid(u)
        case (.daemon, .solid2): return daemonHorns(u)
        case (.daemon, .holes): return daemonHoles(u)
        case (.daemon, .inlays): return daemonInlays(u)
        }
    }

    // Penguin: round head on a pear-shaped body with flippers, a white
    // belly and face, two eyes with pupils, a beak and two feet.

    private func penguinHead(_ u: Unit) -> Path {
        Path(ellipseIn: u.rect(0.28, 0.02, 0.72, 0.44))
    }

    private func penguinSolid(_ u: Unit) -> Path {
        var p = Path()
        p.move(to: u.pt(0.31, 0.30))                                      // body
        p.addCurve(to: u.pt(0.12, 0.80), control1: u.pt(0.20, 0.44), control2: u.pt(0.10, 0.64))
        p.addCurve(to: u.pt(0.50, 0.93), control1: u.pt(0.16, 0.92), control2: u.pt(0.36, 0.93))
        p.addCurve(to: u.pt(0.88, 0.80), control1: u.pt(0.64, 0.93), control2: u.pt(0.84, 0.92))
        p.addCurve(to: u.pt(0.69, 0.30), control1: u.pt(0.90, 0.64), control2: u.pt(0.80, 0.44))
        p.closeSubpath()
        p.addEllipse(in: u.rect(0.18, 0.87, 0.47, 0.99))                 // feet
        p.addEllipse(in: u.rect(0.53, 0.87, 0.82, 0.99))
        return p
    }

    private func penguinHoles(_ u: Unit) -> Path {
        var p = Path()
        p.move(to: u.pt(0.50, 0.47))                                      // belly
        p.addCurve(to: u.pt(0.27, 0.72), control1: u.pt(0.36, 0.48), control2: u.pt(0.27, 0.59))
        p.addCurve(to: u.pt(0.50, 0.85), control1: u.pt(0.27, 0.81), control2: u.pt(0.39, 0.85))
        p.addCurve(to: u.pt(0.73, 0.72), control1: u.pt(0.61, 0.85), control2: u.pt(0.73, 0.81))
        p.addCurve(to: u.pt(0.50, 0.47), control1: u.pt(0.73, 0.59), control2: u.pt(0.64, 0.48))
        p.closeSubpath()
        p.addEllipse(in: u.rect(0.37, 0.13, 0.49, 0.29))                 // eyes
        p.addEllipse(in: u.rect(0.51, 0.13, 0.63, 0.29))
        return p
    }

    private func penguinInlays(_ u: Unit) -> Path {
        var p = Path()
        p.addEllipse(in: u.rect(0.415, 0.185, 0.465, 0.255))              // pupils
        p.addEllipse(in: u.rect(0.535, 0.185, 0.585, 0.255))
        p.move(to: u.pt(0.40, 0.31))                                      // beak
        p.addQuadCurve(to: u.pt(0.60, 0.31), control: u.pt(0.50, 0.26))
        p.addQuadCurve(to: u.pt(0.40, 0.31), control: u.pt(0.50, 0.40))
        p.closeSubpath()
        return p
    }

    // Daemon: a sphere with two sweeping horns and a crescent highlight.

    private func daemonSolid(_ u: Unit) -> Path {
        var p = Path()
        p.addEllipse(in: u.rect(0.13, 0.22, 0.87, 0.96))                 // sphere
        return p
    }

    private func daemonHorns(_ u: Unit) -> Path {
        var p = Path()
        p.move(to: u.pt(0.20, 0.42))                                      // left horn
        p.addCurve(to: u.pt(0.06, 0.03), control1: u.pt(0.07, 0.34), control2: u.pt(0.02, 0.15))
        p.addCurve(to: u.pt(0.40, 0.25), control1: u.pt(0.14, 0.13), control2: u.pt(0.26, 0.20))
        p.closeSubpath()
        p.move(to: u.pt(0.80, 0.42))                                      // right horn
        p.addCurve(to: u.pt(0.94, 0.03), control1: u.pt(0.93, 0.34), control2: u.pt(0.98, 0.15))
        p.addCurve(to: u.pt(0.60, 0.25), control1: u.pt(0.86, 0.13), control2: u.pt(0.74, 0.20))
        p.closeSubpath()
        return p
    }

    private func daemonHoles(_ u: Unit) -> Path {
        var p = Path()
        p.addEllipse(in: u.rect(0.47, 0.33, 0.77, 0.63))                 // highlight: outer circle
        return p
    }

    private func daemonInlays(_ u: Unit) -> Path {
        var p = Path()
        p.addEllipse(in: u.rect(0.43, 0.37, 0.75, 0.69))                 // highlight: inner circle back (leaves a crescent)
        return p
    }
}

/// Maps unit-square coordinates into a rect.
private struct Unit {
    let r: CGRect
    init(_ r: CGRect) { self.r = r }
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
    func rect(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> CGRect {
        CGRect(x: r.minX + x0 * r.width, y: r.minY + y0 * r.height, width: (x1 - x0) * r.width, height: (y1 - y0) * r.height)
    }
}
