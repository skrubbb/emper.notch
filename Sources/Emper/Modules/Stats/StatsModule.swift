import SwiftUI
import EmperCore

/// System Stats: CPU, memory and GPU as three "bento" cards, each with its own sparkline
/// (0.2.0 redesign from Pang's Gemini brief: one card per metric, so Memory no longer floats
/// above CPU/GPU on a shared scale). Card backgrounds and all sparklines are drawn in ONE Canvas;
/// only the text is views. Static between 1.5 s samples, no looping animation.
/// Click opens Activity Monitor. Samples only while on screen.
@MainActor
final class StatsModule: IslandModule {
    func makeView() -> AnyView { AnyView(StatsChartView()) }
    func makeCompactView() -> AnyView? { AnyView(StatsCompactView()) }
}

enum StatsPalette {
    static let cpu = Color(red: 0.39, green: 0.82, blue: 1)
    static let mem = Color(red: 0.75, green: 0.55, blue: 1)
    static let gpu = Color(red: 0.4, green: 0.88, blue: 0.55)
    static let hot = Color(red: 1, green: 0.42, blue: 0.38)

    /// > 85 % turns the metric red; unavailable (nil) is neutral.
    static func accent(_ v: Double?, _ base: Color) -> Color {
        guard let v else { return Color.primary.opacity(0.35) }
        return v > 0.85 ? hot : base
    }
}

/// Keeps `SystemStats` sampling while the view is visible.
private struct SamplesWhileVisible: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { SystemStats.shared.retain() }
            .onDisappear { SystemStats.shared.release() }
    }
}

// MARK: - Data

/// One card's worth of text plus its history.
struct StatMetric {
    let title: String
    let short: String
    let value: String
    let accent: Color
    let history: [Double?]
    let metaLeft: String
    let metaRight: String
    let metaRightColor: Color

    @MainActor
    static func all(_ s: SystemStats) -> [StatMetric] {
        let h = s.history
        let cpuHist = h.map { Optional($0.cpu) }
        let memHist = h.map { Optional($0.memory) }
        let gpuHist = h.map(\.gpu)
        let cpuPeak = h.map(\.cpu).max() ?? s.cpu
        let cpuAvg = h.isEmpty ? s.cpu : h.reduce(0) { $0 + $1.cpu } / Double(h.count)
        let memStatus: (String, Color) = s.memory > 0.85 ? ("Hot", StatsPalette.hot)
            : s.memory >= 0.70 ? ("Elevated", Color.primary.opacity(0.75)) : ("Normal", StatsPalette.mem)
        let gpuPeak = h.compactMap(\.gpu).max() ?? 0
        return [
            StatMetric(title: "CPU", short: "CPU", value: pct(s.cpu), accent: StatsPalette.accent(s.cpu, StatsPalette.cpu),
                       history: cpuHist, metaLeft: "Peak \(pct(cpuPeak))", metaRight: "Avg \(pct(cpuAvg))",
                       metaRightColor: Color.primary.opacity(0.52)),
            StatMetric(title: "MEMORY", short: "MEM", value: String(format: "%.1fG", s.memoryUsedGB),
                       accent: StatsPalette.accent(s.memory, StatsPalette.mem),
                       history: memHist, metaLeft: pct(s.memory), metaRight: memStatus.0, metaRightColor: memStatus.1),
            StatMetric(title: "GPU", short: "GPU", value: s.gpu.map(pct) ?? "–", accent: StatsPalette.accent(s.gpu, StatsPalette.gpu),
                       history: gpuHist, metaLeft: s.gpu == nil ? "N/A" : "Peak \(pct(gpuPeak))",
                       metaRight: s.gpu.map { $0 > 0.08 ? "Active" : "Idle" } ?? "Off",
                       metaRightColor: Color.primary.opacity(0.52)),
        ]
    }

    static func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
}

// MARK: - Full view (tab / Home main slot)

/// 384 × 110 (top): header strip + three cards side by side.
/// 260 × 170 (left/right): header strip + three stacked strips, sparkline on the right.
struct StatsChartView: View {
    @ObservedObject var stats = SystemStats.shared

    var body: some View {
        GeometryReader { g in
            let vertical = g.size.height > 130
            VStack(spacing: 6) {
                header
                Button { SystemStats.openActivityMonitor() } label: {
                    StatsBento(metrics: StatMetric.all(stats),
                               style: vertical ? .rows(textWidth: 104) : .columns(),
                               gap: vertical ? 6 : 8, radius: 14,
                               valueSize: vertical ? 14 : 16.5, meta: true, shortTitles: false)
                }
                .buttonStyle(PressScaleStyle())
                .help("Open Activity Monitor")
            }
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(Color.primary)
        .modifier(SamplesWhileVisible())
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("SYSTEM STATS")
                .font(.system(size: 8.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Color.primary.opacity(0.52))
            Text("90s")
                .font(.system(size: 8, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.52))
                .padding(.horizontal, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
            Spacer(minLength: 0)
            Button { SystemStats.openActivityMonitor() } label: {
                HStack(spacing: 3) {
                    Text("Activity Monitor")
                    Image(systemName: "arrow.up.forward").font(.system(size: 7.5, weight: .semibold))
                }
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.56))
                .padding(.horizontal, 6)
                .frame(height: 14)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
            }
            .buttonStyle(PressScaleStyle())
        }
        .frame(height: 16)
        .lineLimit(1)
    }
}

// MARK: - Compact (Home side card)

/// Adapts to the side card size:
/// - top 1×/1.25× (< 155 wide): three capsule meters
/// - top 1.5×/1.75×: three strips, label + value left, sparkline right
/// - top 2× (≥ 215 wide): three mini cards side by side
/// - left/right 1×: three strips (title over value, sparkline right)
/// - left/right 1.25×/1.5× (≥ 180 high): three stacked cards with Peak/Avg meta
struct StatsCompactView: View {
    @ObservedObject var stats = SystemStats.shared

    var body: some View {
        Button { SystemStats.openActivityMonitor() } label: {
            GeometryReader { g in
                let w = g.size.width, h = g.size.height
                let m = StatMetric.all(stats)
                if h > 130 {
                    if h >= 180 {
                        StatsBento(metrics: m, style: .columnsStacked, gap: 7, radius: 12,
                                   valueSize: 14, meta: true, shortTitles: false)
                    } else {
                        StatsBento(metrics: m, style: .rows(textWidth: 76, twoLine: true), gap: 6, radius: 12,
                                   valueSize: 14, meta: false, shortTitles: false)
                    }
                } else if w >= 215 {
                    StatsBento(metrics: m, style: .columns(twoLine: true), gap: 6, radius: 10,
                               valueSize: 14, meta: false, shortTitles: true)
                } else if w >= 155 {
                    StatsBento(metrics: m, style: .rows(textWidth: w >= 185 ? 88 : 70), gap: 5, radius: 10,
                               valueSize: 11, meta: false, shortTitles: true)
                } else {
                    meters(showGB: w >= 120, h: h)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .help("Open Activity Monitor")
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .foregroundStyle(Color.primary.opacity(0.9))
        .modifier(SamplesWhileVisible())
    }

    private func meters(showGB: Bool, h: CGFloat) -> some View {
        // Bars soak up the spare height (Pang 0.2.0: thin bars left wide gaps); rows keep a 6-pt gap.
        let bar = min(max((h - 3 * 15 - 2 * 6) / 3, 4), 10)
        return VStack(alignment: .leading, spacing: 0) {
            row("CPU", stats.cpu, StatsPalette.cpu, nil, bar)
            Spacer(minLength: 4)
            row("MEM", stats.memory, StatsPalette.mem, showGB ? String(format: "%.1fG", stats.memoryUsedGB) : nil, bar)
            Spacer(minLength: 4)
            row("GPU", stats.gpu, StatsPalette.gpu, nil, bar)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ label: String, _ v: Double?, _ color: Color, _ sub: String?, _ bar: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(StatsPalette.accent(v, color))
                if let sub { Text(sub).foregroundStyle(Color.primary.opacity(0.5)) }
                Spacer(minLength: 0)
                Text(v.map(StatMetric.pct) ?? "–")
            }
            .lineLimit(1)
            // No easing: a 0.4 s animation every 1.5 s re-laid out the whole open Emper each frame (round 21).
            Meter(value: v ?? 0, tint: color, height: bar)
        }
    }
}

// MARK: - Bento: three cards, one Canvas

struct StatsBento: View {
    enum Style {
        /// Side by side; title + value on top, meta at the bottom, sparkline between.
        case columns(twoLine: Bool = false)
        /// Stacked strips; text column on the left, sparkline to its right.
        case rows(textWidth: CGFloat, twoLine: Bool = false)
        /// Stacked cards; header on top, sparkline, meta at the bottom.
        case columnsStacked
    }

    let metrics: [StatMetric]
    let style: Style
    let gap: CGFloat
    let radius: CGFloat
    let valueSize: CGFloat
    let meta: Bool
    let shortTitles: Bool

    @Environment(\.colorScheme) private var scheme

    private let pad = CGSize(width: 8, height: 7)
    private var metaH: CGFloat { meta ? 11 : 0 }
    private var stacked: Bool { if case .columns = style { return false }; return true }
    private var twoLine: Bool {
        switch style {
        case .columns(let t): return t
        case .rows(_, let t): return t
        case .columnsStacked: return false
        }
    }
    private var headerH: CGFloat { twoLine ? 10 + valueSize + 3 : valueSize + 3 }

    var body: some View {
        GeometryReader { g in
            let rects = cardRects(g.size)
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    for (i, r) in rects.enumerated() where i < metrics.count {
                        let shape = Path(roundedRect: r, cornerRadius: radius, style: .continuous)
                        ctx.fill(shape, with: .color(Color.primary.opacity(0.025)))
                        ctx.stroke(shape, with: .color(Color.primary.opacity(0.09)), lineWidth: 1)
                        spark(&ctx, sparkRect(r), metrics[i])
                    }
                }
                .drawingGroup()
                ForEach(0..<min(3, metrics.count), id: \.self) { i in
                    card(metrics[i])
                        .frame(width: rects[i].width, height: rects[i].height, alignment: .topLeading)
                        .offset(x: rects[i].minX, y: rects[i].minY)
                }
            }
        }
    }

    private func cardRects(_ s: CGSize) -> [CGRect] {
        if stacked {
            let h = (s.height - gap * 2) / 3
            return (0..<3).map { CGRect(x: 0.5, y: CGFloat($0) * (h + gap) + 0.5, width: s.width - 1, height: h - 1) }
        }
        let w = (s.width - gap * 2) / 3
        return (0..<3).map { CGRect(x: CGFloat($0) * (w + gap) + 0.5, y: 0.5, width: w - 1, height: s.height - 1) }
    }

    private func sparkRect(_ r: CGRect) -> CGRect {
        switch style {
        case .rows(let tw, _):
            let x = r.minX + pad.width + tw + 10
            return CGRect(x: x, y: r.minY + pad.height, width: max(8, r.maxX - pad.width - x), height: max(6, r.height - pad.height * 2))
        case .columns, .columnsStacked:
            let top = r.minY + pad.height + headerH + 4
            let bottom = r.maxY - pad.height - (meta ? metaH + 4 : 0)
            return CGRect(x: r.minX + pad.width, y: top, width: r.width - pad.width * 2, height: max(6, bottom - top))
        }
    }

    @ViewBuilder private func card(_ m: StatMetric) -> some View {
        switch style {
        case .rows(let tw, _):
            textBlock(m).frame(width: tw, alignment: .leading)
                .frame(maxHeight: .infinity)
                .padding(.horizontal, pad.width).padding(.vertical, pad.height)
        case .columns, .columnsStacked:
            textBlock(m).padding(.horizontal, pad.width).padding(.vertical, pad.height)
        }
    }

    private func textBlock(_ m: StatMetric) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if twoLine {
                Text(shortTitles ? m.short : m.title)
                    .font(.system(size: 8.5, weight: .semibold)).tracking(0.4).foregroundStyle(m.accent)
                Text(m.value).font(.system(size: valueSize, weight: .semibold).monospacedDigit())
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(shortTitles ? m.short : m.title)
                        .font(.system(size: 9, weight: .semibold)).tracking(0.4).foregroundStyle(m.accent)
                    Spacer(minLength: 2)
                    Text(m.value).font(.system(size: valueSize, weight: valueSize > 12 ? .semibold : .medium).monospacedDigit())
                }
            }
            if meta || isRowsWithoutMeta { Spacer(minLength: 0) }
            if meta {
                HStack {
                    Text(m.metaLeft).foregroundStyle(Color.primary.opacity(0.52))
                    Spacer(minLength: 2)
                    Text(m.metaRight).foregroundStyle(m.metaRightColor)
                }
                .font(.system(size: 8.5, weight: .medium).monospacedDigit())
            }
        }
        .lineLimit(1)
        .frame(maxHeight: isRowsWithoutMeta && !twoLine ? .infinity : nil, alignment: .center)
    }

    private var isRowsWithoutMeta: Bool { if case .rows = style { return !meta }; return false }

    /// Sparkline over the full 90 s window, newest sample on the right; own 0–100 % scale per card.
    private func spark(_ ctx: inout GraphicsContext, _ rect: CGRect, _ m: StatMetric) {
        guard let last = m.history.last, last != nil else {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            ctx.stroke(p, with: .color(Color.primary.opacity(0.22)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            return
        }
        let n = SystemStats.historyLength
        let step = rect.width / CGFloat(max(n - 1, 1))
        let x0 = rect.minX + CGFloat(n - m.history.count) * step
        var line = Path()
        var started = false
        var firstX: CGFloat = x0, lastX: CGFloat = x0, minY = rect.maxY
        for (i, raw) in m.history.enumerated() {
            guard let raw else { continue }
            let y = rect.maxY - CGFloat(min(max(raw, 0), 1)) * rect.height
            let pt = CGPoint(x: x0 + CGFloat(i) * step, y: y)
            if started { line.addLine(to: pt) } else { line.move(to: pt); started = true; firstX = pt.x }
            lastX = pt.x
            minY = min(minY, y)
        }
        guard started else { return }
        let color = m.accent
        var area = line
        area.addLine(to: CGPoint(x: lastX, y: rect.maxY))
        area.addLine(to: CGPoint(x: firstX, y: rect.maxY))
        area.closeSubpath()
        let dark = scheme == .dark
        ctx.fill(area, with: .linearGradient(
            Gradient(stops: [
                .init(color: color.opacity(dark ? 0.45 : 0.36), location: 0),
                .init(color: color.opacity(dark ? 0.18 : 0.12), location: 0.5),
                .init(color: color.opacity(0), location: 1),
            ]),
            startPoint: CGPoint(x: rect.minX, y: min(minY, rect.maxY - 12)),
            endPoint: CGPoint(x: rect.minX, y: rect.maxY)))
        ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
    }
}

struct Meter: View {
    let value: Double
    var tint: Color = Color.primary.opacity(0.85)
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.14))
                Capsule().fill(color).frame(width: max(g.size.width * min(max(value, 0), 1), height))
            }
        }
        .frame(height: height)
    }

    private var color: Color { value > 0.85 ? StatsPalette.hot : tint }
}

