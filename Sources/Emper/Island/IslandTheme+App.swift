import AppKit
import SwiftUI
import EmperCore

extension Color {
    /// Island body: black in dark, white in light. Also the ink on "primary" filled buttons.
    static let islandFill = Color(nsColor: NSColor(name: "EmperIslandFill") { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .white : .black
    })
}

extension IslandTheme {
    /// Panel appearance: views inside follow it (Color.primary, colorScheme). nil = follow macOS.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }

    var name: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }
}

/// 0.1.4 "Console" look, for both Dark and Light: an edge-following body gradient, recessed wells,
/// raised controls. All static fills and shadows, no blur or animation. Every colour has a dark and a
/// light value and resolves with the panel's appearance.
enum ConsoleStyle {
    static func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
    }
    /// One colour per appearance.
    static func dyn(_ dark: NSColor, _ light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? light : dark })
    }
    static func dyn(_ dark: UInt32, _ light: UInt32) -> Color { dyn(hex(dark), hex(light)) }

    static let cardRadius: CGFloat = 18

    /// Open body: the island colour along the screen edge it docks to (blends with the notch / bezel),
    /// then a step towards grey inside. Dark #000 → #0C0C0D, light #FFF → #F3F3F5.
    static func bodyFill(_ edge: IslandEdge) -> LinearGradient {
        let (from, to) = fromEdge(edge)
        return LinearGradient(stops: bodyStops, startPoint: from, endPoint: to)
    }
    private static let bodyStops: [Gradient.Stop] = [.init(color: dyn(0x000000, 0xFFFFFF), location: 0),
                                                     .init(color: dyn(0x000000, 0xFFFFFF), location: 0.16),
                                                     .init(color: dyn(0x09090A, 0xF7F7F8), location: 0.32),
                                                     .init(color: dyn(0x0C0C0D, 0xF3F3F5), location: 1)]
    /// Rim: one even gradient, a step off the body so it reads against it (lighter in dark, darker in light).
    /// Location 0 is the end away from the screen edge (the bottom on a top Emper): a little lighter (Pang 0.1.4).
    private static let rimStops: [Gradient.Stop] = [.init(color: dyn(0x101012, 0xE4E4E7), location: 0),
                                                    .init(color: dyn(0x111113, 0xDADADE), location: 1)]
    /// Start/end points running from the docked screen edge inwards.
    private static func fromEdge(_ edge: IslandEdge) -> (UnitPoint, UnitPoint) {
        switch edge {
        case .top: (.top, .bottom)
        case .bottom: (.bottom, .top)
        case .left: (.leading, .trailing)
        case .right: (.trailing, .leading)
        }
    }
    /// Well rim: an even stroke just outside the card, running the other way from the body
    /// (strongest at the screen edge).
    static func wellRim(_ edge: IslandEdge) -> LinearGradient {
        let (from, to) = fromEdge(edge)
        return LinearGradient(stops: rimStops, startPoint: to, endPoint: from)
    }
    static let wellRimWidth: CGFloat = 2.8
    static let well = LinearGradient(colors: [dyn(0x000000, 0xE8E8EB), dyn(0x050506, 0xEDEDF0)], startPoint: .top, endPoint: .bottom)
    static let wellShadow = dyn(hex(0x000000), hex(0x000000, 0.10))
    /// Cards (wells with a rim): lighter inner shadow in light (Pang 0.1.4); dark unchanged.
    static let cardWellShadow = dyn(hex(0x000000), hex(0x000000, 0.06))
    static let raised = LinearGradient(colors: [dyn(0x1D1D20, 0xFFFFFF), dyn(0x121214, 0xF6F6F8)], startPoint: .top, endPoint: .bottom)
    static let raisedOn = LinearGradient(colors: [dyn(0x26262A, 0xFFFFFF), dyn(0x17171A, 0xF1F1F4)], startPoint: .top, endPoint: .bottom)
    static let raisedShadow = dyn(hex(0x000000, 0.6), hex(0x000000, 0.18))
}

/// A control standing out of the body (light top edge, drop shadow).

struct RaisedFill<S: Shape>: View {
    let shape: S
    var on = false
    var body: some View {
        shape.fill((on ? ConsoleStyle.raisedOn : ConsoleStyle.raised)
            .shadow(.inner(color: .white.opacity(on ? 0.10 : 0.08), radius: 0, y: 1)))
            .shadow(color: ConsoleStyle.raisedShadow, radius: 1.5, y: 2)
    }
}

/// A well pressed into the body (inner shadow).
struct WellFill<S: InsettableShape>: View {
    let shape: S
    /// Docked edge for the rim's gradient; nil = no rim (the tab track).
    var rim: IslandEdge? = nil
    var body: some View {
        shape.fill(ConsoleStyle.well.shadow(.inner(color: rim == nil ? ConsoleStyle.wellShadow : ConsoleStyle.cardWellShadow, radius: 5, y: 4)))
            // Even rim just outside the well (Pang 0.1.4), so it never covers the inner shadow. Callers must
            // not clip it away (see SideCard).
            .background {
                if let e = rim {
                    shape.inset(by: -ConsoleStyle.wellRimWidth / 2).stroke(ConsoleStyle.wellRim(e), lineWidth: ConsoleStyle.wellRimWidth)
                }
            }
    }
}

/// Fill behind a filled pill button (timer start, etc.): the ink colour.
struct PrimaryPill: View {
    var body: some View { Capsule().fill(Color.primary) }
}
