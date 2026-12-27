import AppKit
import SwiftUI
import EmperCore

@MainActor
final class CalculatorModule: ObservableObject, IslandModule {
    @Published var engine = CalculatorEngine()
    @Published var copied = false
    private var copiedWork: DispatchWorkItem?

    func makeView() -> AnyView { AnyView(CalculatorView(module: self)) }
    func makeCompactView() -> AnyView? { AnyView(CalculatorCompactView(module: self)) }

    func copyDisplay() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(engine.display, forType: .string)
        withAnimation(Animation.easeOut(duration: 0.14).fps60) { copied = true }
        copiedWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                withAnimation(Animation.easeOut(duration: 0.18).fps60) { self?.copied = false }
            }
        }
        copiedWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    /// Keyboard: digits, . , + - * x / = Return % c Escape Delete. False = not a calculator key.
    func type(_ event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false { return false }
        let key: String
        switch event.keyCode {
        case 36, 76: key = "enter"
        case 53: key = "escape"
        case 51, 117: key = "delete"
        default: key = event.charactersIgnoringModifiers ?? ""
        }
        return engine.type(key)
    }
}

struct CalculatorView: View {
    @ObservedObject var module: CalculatorModule

    private enum Key: Hashable {
        case digit(Int), dot, op(CalculatorEngine.Op), equals, clear, sign, percent

        var label: String {
            switch self {
            case .digit(let d): "\(d)"
            case .dot: "."
            case .op(let o): o.rawValue
            case .equals: "="
            case .clear: "AC"
            case .sign: "±"
            case .percent: "%"
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let wide = CalculatorLayout.isWide(width: geo.size.width)
            let rows = wide ? Self.wideRows : Self.narrowRows
            let g = CalculatorLayout.gap
            let w = (geo.size.width - g * CGFloat(rows[0].count - 1)) / CGFloat(rows[0].count)
            // Keys share whatever height is left under the display (the island size is the same for every tab).
            let h = max((geo.size.height - CalculatorLayout.displayHeight - g * CGFloat(rows.count)) / CGFloat(rows.count), 14)
            VStack(spacing: g) {
                Button { module.copyDisplay() } label: {
                    HStack(spacing: 8) {
                        if module.copied {
                            Text("Copied")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.islandFill)
                                .padding(.horizontal, 8)
                                .frame(height: 18)
                                .background(PrimaryPill())
                                .transition(.opacity)
                        }
                        Spacer(minLength: 0)
                        Text(module.engine.display)
                            .font(.system(size: 20, weight: .medium, design: .rounded).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.4)
                            .contentTransition(.numericText())
                            .animation(Animation.snappy(duration: 0.18).fps60, value: module.engine.display)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: CalculatorLayout.displayHeight)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to copy result")

                ForEach(rows.indices, id: \.self) { r in
                    HStack(spacing: g) {
                        ForEach(rows[r], id: \.self) { k in
                            key(k, width: k == .digit(0) && rows[r].count < rows[0].count ? w * 2 + g : w, height: h)
                        }
                    }
                }
            }
        }
        .foregroundStyle(Color.primary)
    }

    /// 4 columns: the classic layout.
    private static let narrowRows: [[Key]] = [
        [.clear, .sign, .percent, .op(.divide)],
        [.digit(7), .digit(8), .digit(9), .op(.multiply)],
        [.digit(4), .digit(5), .digit(6), .op(.subtract)],
        [.digit(1), .digit(2), .digit(3), .op(.add)],
        [.digit(0), .dot, .equals],
    ]

    /// 5 columns, one row less: for wide, shallow islands.
    private static let wideRows: [[Key]] = [
        [.digit(7), .digit(8), .digit(9), .op(.divide), .clear],
        [.digit(4), .digit(5), .digit(6), .op(.multiply), .sign],
        [.digit(1), .digit(2), .digit(3), .op(.subtract), .percent],
        [.digit(0), .dot, .op(.add), .equals],
    ]

    private func key(_ k: Key, width: CGFloat, height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button { press(k) } label: {
            Text(k.label)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(ink(k))
                .frame(width: width, height: height)
                .background(shape.fill(fill(k)))
                .contentShape(shape)
        }
        .buttonStyle(PressScaleStyle())
    }

    private func fill(_ k: Key) -> Color {
        switch k {
        case .op(let o) where module.engine.pending == o: Color.primary
        case .equals: Color.primary
        case .op: Color(nsColor: .systemOrange)
        case .clear, .sign, .percent: Color.primary.opacity(0.2)
        default: Color.primary.opacity(0.1)
        }
    }

    private func ink(_ k: Key) -> Color {
        switch k {
        case .op(let o) where module.engine.pending == o: Color.islandFill
        case .equals: Color.islandFill
        case .op: Color.white
        default: Color.primary
        }
    }

    private func press(_ k: Key) {
        switch k {
        case .digit(let d): module.engine.digit(d)
        case .dot: module.engine.decimal()
        case .op(let o): module.engine.operation(o)
        case .equals: module.engine.equals()
        case .clear: module.engine.clear()
        case .sign: module.engine.toggleSign()
        case .percent: module.engine.percent()
        }
    }
}

/// Calculator layout: 5 columns (one row less) once the island is wide enough. Its size is the island's
/// shared module size (`ModuleRegistry.uniform`).
enum CalculatorLayout {
    static let gap: CGFloat = 4
    static let displayHeight: CGFloat = 24
    static let wideFrom: CGFloat = 250

    static func isWide(width: CGFloat) -> Bool { width >= wideFrom }
}

/// Side placeholder: display + 4×4 keypad (tap the display to clear). Typing works here too while Home is open.
struct CalculatorCompactView: View {
    @ObservedObject var module: CalculatorModule
    private static let keys: [[String]] = [["7", "8", "9", "÷"], ["4", "5", "6", "×"], ["1", "2", "3", "−"], ["0", ".", "=", "+"]]

    var body: some View {
        GeometryReader { g in
            let gap: CGFloat = 4, disp: CGFloat = 20
            let w = (g.size.width - 3 * gap) / 4
            let h = max((g.size.height - disp - 4 * gap) / 4, 10)
            let keyShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            VStack(spacing: gap) {
                Button { module.engine.clear() } label: {
                    Text(module.engine.display)
                        .font(.system(size: 13, weight: .medium, design: .rounded).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .frame(height: disp)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to clear")
                ForEach(Self.keys, id: \.self) { row in
                    HStack(spacing: gap) {
                        ForEach(row, id: \.self) { k in
                            let eq = k == "="
                            let op = Self.isOp(k) && !eq
                            Button { _ = module.engine.type(Self.engineKey(k)) } label: {
                                Text(k)
                                    .font(.system(size: 10, weight: .medium, design: .rounded))
                                    .foregroundStyle(eq ? Color.islandFill : (op ? Color.white : Color.primary))
                                    .frame(width: w, height: h)
                                    .background(keyShape.fill(eq ? Color.primary : (op ? Color(nsColor: .systemOrange) : Color.primary.opacity(0.1))))
                                    .contentShape(keyShape)
                            }
                            .buttonStyle(PressScaleStyle())
                        }
                    }
                }
            }
        }
        .foregroundStyle(Color.primary)
    }

    private static func isOp(_ k: String) -> Bool { "÷×−+=".contains(k) }

    private static func engineKey(_ k: String) -> String {
        switch k {
        case "÷": "/"
        case "×": "*"
        case "−": "-"
        default: k
        }
    }
}
