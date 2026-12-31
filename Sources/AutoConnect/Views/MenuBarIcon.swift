import AppKit
import SwiftUI

/// The available menu bar glyph sets. Every set is a pair: an outline glyph for disconnected and a
/// filled one for a live tunnel, so the meaning survives whichever set is chosen.
/// Raw values are explicit and have gaps because the selection is persisted: two sets were removed
/// after being tried, and renumbering the survivors would silently move a saved choice onto a
/// different glyph.
enum MenuBarIconSet: Int, CaseIterable, Identifiable {
    case keyholeArc = 0
    case keyholeInCircle = 1
    case padlock = 2
    case globe = 5
    case lock = 6

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .keyholeArc: "Keyhole arc"
        case .keyholeInCircle: "Keyhole in circle"
        case .padlock: "Padlock"
        case .globe: "Globe"
        case .lock: "Lock"
        }
    }

    /// Resource basenames, disconnected first.
    var names: (off: String, on: String) {
        switch self {
        case .keyholeArc: ("off", "on")
        case .keyholeInCircle: ("2-off", "2-on")
        case .padlock: ("3-off", "3-on")
        case .globe: ("globe-off", "globe-on")
        case .lock: ("lock-off", "lock-on")
        }
    }
}

/// The status item glyphs, loaded from the bundled vector PDFs.
///
/// They are marked as template images so AppKit tints them for the current menu bar appearance
/// (light, dark, and the inverted look while the panel is open) instead of drawing them flat
/// black. The coloured style is the exception, drawn in code on top of the same artwork.
@MainActor
enum MenuBarIcon {
    /// Menu bar glyphs are conventionally 18x18pt, which leaves the standard padding inside the
    /// 22pt menu bar. The PDFs are vector, so this only decides the point size, not the fidelity.
    private static let size = NSSize(width: 18, height: 18)

    /// Loaded glyphs, by resource name. The status item re-reads its image on every phase change
    /// and the playground can swap sets live, so this keeps that off the disk.
    private static var cache: [String: NSImage] = [:]

    static func image(connected: Bool, set: MenuBarIconSet = .keyholeArc) -> NSImage? {
        load(connected ? set.names.on : set.names.off)
    }

    /// What the icon has to say, for the coloured style: nothing, work under way, or a live tunnel.
    enum Status { case off, working, connected }

    /// Where the Settings switch for the coloured style is stored.
    static let colouredDotKey = "autoconnect.menuBar.colouredDot"

    static var colouredDot: Bool { UserDefaults.standard.bool(forKey: colouredDotKey) }

    /// The glyph for `status`. With the coloured style on, the keyhole's round head becomes a
    /// green dot on the filled glyph while connected and an orange one on the outline glyph while
    /// working; otherwise this is the plain template pair. Only the keyhole arc set has the dot:
    /// its geometry is measured off that artwork.
    static func image(status: Status, set: MenuBarIconSet = .keyholeArc, coloured: Bool) -> NSImage? {
        guard coloured, set == .keyholeArc, status != .off else {
            return image(connected: status == .connected, set: set)
        }
        let key = status == .connected ? "dot-connected" : "dot-working"
        if let cached = cache[key] { return cached }
        guard let glyph = image(connected: status == .connected, set: set) else { return nil }

        // Drawn at display time rather than baked, so the ink follows the menu bar appearance the
        // way a template image would. A template image cannot carry colour at all.
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // The artwork's own 22-unit grid, top-left origin.
            let scale = rect.width / 22
            context.scaleBy(x: scale, y: scale)
            let box = CGRect(x: 0, y: 0, width: 22, height: 22)

            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: nil)
            context.setBlendMode(.sourceIn)
            context.setFillColor(NSColor.labelColor.cgColor)
            context.fill(box)

            if status == .working {
                // The outline glyph's head is a ring; the dot replaces it whole. The stem's two
                // sides are kept up to the dot, or the keyhole reads as broken off.
                context.saveGState()
                context.addRect(box)
                context.addPath(Self.stem)
                context.clip(using: .evenOdd)
                context.setBlendMode(.destinationOut)
                // Opaque, or the cut only goes as deep as the ink's alpha and a ghost ring stays.
                context.setFillColor(NSColor.black.cgColor)
                context.fillEllipse(in: Self.circle(x: 11.08, y: 11.04, r: 3.95))
                context.restoreGState()
            }
            context.endTransparencyLayer()

            context.setBlendMode(.normal)
            let colour: NSColor = status == .connected ? .systemGreen : .systemOrange
            context.setFillColor(colour.cgColor)
            // One dot for both states: the filled glyph's head, so the two read as the same mark.
            context.fillEllipse(in: Self.circle(x: 11.08, y: 11.0, r: 3.06))
            return true
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }

    /// The outline glyph's stem, extended up into its head.
    private static let stem: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [
            CGPoint(x: 9.24, y: 12), CGPoint(x: 12.85, y: 12),
            CGPoint(x: 13.48, y: 15), CGPoint(x: 8.61, y: 15),
        ])
        path.closeSubpath()
        return path
    }()

    private static func circle(x: CGFloat, y: CGFloat, r: CGFloat) -> CGRect {
        CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
    }

    private static func load(_ name: String) -> NSImage? {
        if let cached = cache[name] { return cached }

        guard
            let url = Bundle.module.url(forResource: name, withExtension: "pdf"),
            let image = NSImage(contentsOf: url)
        else { return nil }

        image.size = size
        image.isTemplate = true
        cache[name] = image
        return image
    }
}

/// Draws the current glyph, falling back to an SF Symbol if a resource is ever missing, so a
/// packaging mistake degrades to a visible icon rather than an empty, unclickable status item.
struct MenuBarIconView: View {
    var isConnected: Bool = false

    private var set: MenuBarIconSet {
        MenuBarIconSet(rawValue: VPNStatusParams.shared.menuBarIconSet) ?? .keyholeArc
    }

    var body: some View {
        if let image = MenuBarIcon.image(connected: isConnected, set: set) {
            Image(nsImage: image)
        } else {
            Image(systemName: isConnected ? "lock.rotation.open" : "lock.rotation")
        }
    }
}
