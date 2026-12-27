import SwiftUI

@MainActor
final class ClipboardModule: ObservableObject, IslandModule {
    @Published var copiedID: UUID?
    private var resetWork: DispatchWorkItem?

    func makeView() -> AnyView { AnyView(ClipboardView(module: self)) }
    func makeCompactView() -> AnyView? { AnyView(ClipboardCompactView(module: self)) }

    func flash(_ id: UUID) {
        withAnimation(Animation.easeOut(duration: 0.14).fps60) { copiedID = id }
        resetWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                withAnimation(Animation.easeOut(duration: 0.18).fps60) { self?.copiedID = nil }
            }
        }
        resetWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}

private enum ClipboardFormat {
    static func preview(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func age(_ date: Date, now: Date = Date()) -> String {
        let secs = max(Int(now.timeIntervalSince(date)), 0)
        if secs < 60 { return "now" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        return "\(secs / 86400)d"
    }
}

struct ClipboardView: View {
    @ObservedObject var module: ClipboardModule
    @ObservedObject var history = ClipboardHistory.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("CLIPBOARD")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.primary.opacity(0.5))
                if !history.items.isEmpty {
                    Text("\(history.items.count)")
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .frame(height: 16)
                        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
                }
                Spacer(minLength: 4)
                if !history.items.isEmpty {
                    Button { history.clear() } label: {
                        Text("Clear")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.6))
                            .padding(.horizontal, 8)
                            .frame(height: 18)
                            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressScaleStyle())
                }
            }
            .frame(height: 20)

            if history.items.isEmpty {
                Text("Copy text anywhere and it appears here.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.45))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HintedScroll {
                    VStack(spacing: 4) {
                        ForEach(history.items) { item in
                            ClipboardRow(
                                item: item,
                                copied: module.copiedID == item.id,
                                onCopy: {
                                    history.copy(item)
                                    module.flash(item.id)
                                },
                                onDelete: { history.remove(item.id) }
                            )
                        }
                    }
                }
            }
        }
        .padding(4)
        .foregroundStyle(Color.primary)
        .animation(Animation.easeOut(duration: 0.18).fps60, value: history.items)
    }
}

private struct ClipboardRow: View {
    let item: ClipboardHistory.Item
    let copied: Bool
    let onCopy: () -> Void
    let onDelete: () -> Void

    @StateObject private var hover = HoverFlag()

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onCopy) {
                HStack(spacing: 8) {
                    Text(ClipboardFormat.preview(item.text))
                        .font(.system(size: 11, weight: .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if copied {
                        Text("Copied")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.islandFill)
                            .padding(.horizontal, 8)
                            .frame(height: 18)
                            .background(PrimaryPill())
                            .transition(.opacity)
                    } else if !hover.on {
                        Text(ClipboardFormat.age(item.date))
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.primary.opacity(0.45))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hover.on && !copied {
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.primary.opacity(0.1)))
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle())
                .help("Remove")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hover.on ? 0.11 : 0.06))
        )
        .onHover { hover.on = $0 }
        .animation(Animation.easeOut(duration: 0.12).fps60, value: hover.on)
    }
}

/// Side placeholder: adapts from a 1× latest-snippet glance card to a multi-row list on 1.5× / 2×.
struct ClipboardCompactView: View {
    @ObservedObject var module: ClipboardModule
    @ObservedObject var history = ClipboardHistory.shared

    var body: some View {
        GeometryReader { g in
            let tiny = g.size.width < 140
            if tiny {
                tinyCard
            } else {
                listCard(maxRows: g.size.height >= 140 ? 5 : 3)
            }
        }
        .foregroundStyle(Color.primary)
    }

    private var tinyCard: some View {
        let first = history.items.first
        let extra = max(history.items.count - 1, 0)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("CLIPBOARD")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.primary.opacity(0.5))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let first, module.copiedID == first.id {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.primary)
                }
            }
            if let first {
                Button {
                    history.copy(first)
                    module.flash(first.id)
                } label: {
                    Text(ClipboardFormat.preview(first.text))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(first.text)
            } else {
                Spacer(minLength: 0)
                Text("Empty")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.45))
            }
            Spacer(minLength: 0)
            Text(first != nil && module.copiedID == first?.id
                 ? "Copied"
                 : (extra > 0 ? "+\(extra) more" : "\(history.items.count) saved"))
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func listCard(maxRows: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("CLIPBOARD")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.primary.opacity(0.5))
                Spacer(minLength: 0)
                if !history.items.isEmpty {
                    Text("\(history.items.count)")
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.45))
                }
            }
            if history.items.isEmpty {
                Text("Copy text to see it here")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.45))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 4) {
                    ForEach(history.items.prefix(maxRows)) { item in
                        Button {
                            history.copy(item)
                            module.flash(item.id)
                        } label: {
                            HStack(spacing: 4) {
                                Text(ClipboardFormat.preview(item.text))
                                    .font(.system(size: 10.5, weight: .regular))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                                if module.copiedID == item.id {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.08)))
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                        .help(item.text)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
