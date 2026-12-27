import AppKit
import SwiftUI
import UniformTypeIdentifiers
import EmperCore

/// File Shelf: drop files on the island, drag them out later. Dragging files over the idle island
/// opens it here (when this island has the shelf).
@MainActor
final class ShelfModule: IslandModule {
    func makeView() -> AnyView { AnyView(ShelfView(compact: false)) }
    func makeCompactView() -> AnyView? { AnyView(ShelfView(compact: true)) }
}

struct ShelfView: View {
    @ObservedObject var shelf = FileShelf.shared
    let compact: Bool
    @StateObject private var drop = ShelfDropState()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 10 : 12, style: .continuous)
        Group {
            if shelf.items.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: drop.targeted ? "arrow.down.circle.fill" : "tray.and.arrow.down")
                        .font(.system(size: compact ? 18 : 20, weight: .medium))
                        .foregroundStyle(drop.targeted ? EditPalette.accent : Color.primary.opacity(0.5))
                    Text(drop.targeted ? "Release to park" : (compact ? "Drop files" : "Drop files here to park for later"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(drop.targeted ? Color.primary : Color.primary.opacity(0.5))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if compact {
                VStack(spacing: 4) {
                    ZStack {
                        ForEach(Array(shelf.items.suffix(3).enumerated()), id: \.element) { i, u in
                            FileIcon(url: u, size: 36).rotationEffect(.degrees(Double(i - 1) * 8))
                        }
                    }
                    .frame(height: 48)
                    .onDrag { provider(for: shelf.items) }
                    Text("\(shelf.items.count) file\(shelf.items.count == 1 ? "" : "s")")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.65))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    if let last = shelf.items.last { NSWorkspace.shared.open(last) }
                }
                .help("Drag out newest file · click to open")
            } else {
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(shelf.items, id: \.self) { u in ShelfTile(url: u) { shelf.remove(u) } }
                        }
                        .padding(.horizontal, 4)
                    }
                    Button { shelf.clear() } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.7))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.primary.opacity(0.1)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .help("Clear the shelf")
                }
                .padding(.horizontal, 4)
            }
        }
        .background(shape.fill(drop.targeted ? EditPalette.accent.opacity(0.14) : Color.clear))
        .overlay {
            if drop.targeted {
                shape.strokeBorder(EditPalette.accent.opacity(0.8), lineWidth: 1.5)
            }
        }
        .animation(Animation.easeOut(duration: 0.14).fps60, value: drop.targeted)
        .onDrop(of: [UTType.fileURL], isTargeted: Binding(get: { drop.targeted }, set: { drop.targeted = $0 })) {
            FileShelf.shared.accept($0)
        }
        .foregroundStyle(Color.primary)
    }

    private func provider(for items: [URL]) -> NSItemProvider {
        items.last.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
    }
}

private struct ShelfTile: View {
    let url: URL
    let onRemove: () -> Void
    @StateObject private var hover = HoverFlag()

    var body: some View {
        VStack(spacing: 4) {
            FileIcon(url: url, size: 44)
            Text(url.lastPathComponent)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 64)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hover.on ? Color.primary.opacity(0.08) : Color.clear)
        )
        .overlay(alignment: .topTrailing) {
            if hover.on {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.islandFill)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.primary.opacity(0.8)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Remove from shelf")
                .transition(.opacity)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hover.on = $0 }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.option) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
        }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .animation(Animation.easeOut(duration: 0.12).fps60, value: hover.on)
        .help("\(url.lastPathComponent) · click to open · ⌥-click to reveal · drag out")
    }
}

final class ShelfDropState: ObservableObject {
    @Published var targeted = false
}

struct FileIcon: View {
    let url: URL
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
            .resizable().interpolation(.high)
            .frame(width: size, height: size)
    }
}
