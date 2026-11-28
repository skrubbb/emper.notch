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
        case .dark, .test: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }

    var name: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        case .test: "Test"
        }
    }
}

/// 0.1.4 trial look ("Test" theme): set by the island manager, read by the few views that change with it.
@MainActor
final class EmperLook: ObservableObject {
    static let shared = EmperLook()
    @Published var test = false
}

/// Colours of the Test theme: soft frosted cards, blue→cyan and lime gradients for accents.
enum TestStyle {
    static let blue = LinearGradient(colors: [Color(red: 0.22, green: 0.56, blue: 1.0), Color(red: 0.42, green: 0.86, blue: 1.0)],
                                     startPoint: .leading, endPoint: .trailing)
    static let blueGlow = Color(red: 0.3, green: 0.7, blue: 1.0)
    static let lime = LinearGradient(colors: [Color(red: 0.72, green: 0.93, blue: 0.2), Color(red: 0.9, green: 1.0, blue: 0.45)],
                                     startPoint: .leading, endPoint: .trailing)
    static let limeGlow = Color(red: 0.8, green: 0.97, blue: 0.3)
    /// Card body: a faint light falling from the top.
    static let cardFill = LinearGradient(colors: [Color.white.opacity(0.085), Color.white.opacity(0.035)],
                                         startPoint: .top, endPoint: .bottom)
    /// Card rim: bright along the top edge, fading out at the bottom.
    static let cardRim = LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.04)],
                                        startPoint: .top, endPoint: .bottom)
    static let cardRadius: CGFloat = 18
}

/// Fill behind a filled pill button (timer start, etc.): the ink colour normally, lime in the Test theme.
struct PrimaryPill: View {
    @ObservedObject private var look = EmperLook.shared
    var body: some View {
        if look.test {
            Capsule().fill(TestStyle.lime).shadow(color: TestStyle.limeGlow.opacity(0.4), radius: 6)
        } else {
            Capsule().fill(Color.primary)
        }
    }
}
