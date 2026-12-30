import SwiftUI

/// What the draft names, above the editor: the code of each line reference, then the pictures.
/// They share one row, so a message with both stays as low as one with either.
struct ComposerAttachmentStrip: View {
    @ObservedObject var session: ComposerSession
    let theme: TranscriptTheme
    let editorFocused: Bool
    let openLines: (LineReference) -> Void
    @Environment(\.pcodeWorkspace) private var workspace
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @State private var width: CGFloat = 0

    private static let imageHeight: CGFloat = 60
    private static let spacing: CGFloat = 8
    /// Narrower, a card shows too little of its code: the row scrolls instead.
    private static let minCardWidth: CGFloat = 260
    /// Room for the × that overlaps a picture's corner.
    private static let overhang: CGFloat = 6

    var body: some View {
        let images = images
        let height = height
        let fresh = session.movableScreenshot
        let widths = images.map { imageWidth($0, height: height) }
        let overhang = images.isEmpty ? 0 : Self.overhang
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Self.spacing) {
                ForEach(session.draftLines, id: \.reference) { lines in
                    card(lines).frame(width: cardWidth(besideImages: widths), height: height)
                }
                ForEach(Array(zip(images, widths)), id: \.0.file) { image, width in
                    picture(image, among: images.map(\.file)).frame(width: width, height: height)
                    if let workspace, workspace.selectedPane?.composer === session {
                        let shot = fresh.flatMap { $0.file == image.file ? $0 : nil }
                        moveButton(shot ?? image, in: workspace, fresh: editorFocused && shot != nil, single: images.count == 1)
                            .frame(height: height)
                    }
                }
            }
            .padding(.top, overhang)
            .padding(.trailing, overhang)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: height + overhang)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func moveButton(_ image: PromptImages.Reference, in workspace: Workspace, fresh: Bool, single: Bool) -> some View {
        Button {
            workspace.moveImage(image, from: session)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.right")
                if single || fresh { Text("Move to new session") }
                if fresh { Text("⌘N").foregroundStyle(.secondary) }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .help("Move \(image.label) to a new session in this project")
        .accessibilityLabel("Move \(image.label) to a new session")
    }

    private var images: [PromptImages.Reference] {
        // Identical captures share a thumbnail. Move the last mention, keeping the original numbering.
        var latest: [Int: PromptImages.Reference] = [:]
        for image in session.draftImages { latest[image.number] = image }
        return latest.values.sorted { $0.number < $1.number }
    }

    private var height: CGFloat {
        let cards = session.draftLines.map(LineCardView.height).max() ?? 0
        return session.draftImages.isEmpty ? cards : max(cards, Self.imageHeight)
    }

    /// The cards share what the pictures leave.
    private func cardWidth(besideImages images: [CGFloat]) -> CGFloat {
        let cards = CGFloat(session.draftLines.count)
        let taken = images.reduce(0) { $0 + $1 + Self.spacing } + (images.isEmpty ? 0 : Self.overhang)
        return max(Self.minCardWidth, floor((width - taken - Self.spacing * (cards - 1)) / cards))
    }

    private func imageWidth(_ image: PromptImages.Reference, height: CGFloat) -> CGFloat {
        // Room for most screenshots at the row's height, without a band above and below.
        let most = CGSize(width: max(160, height * 1.6), height: height)
        return ThumbnailSize.fitting([image.file], of: Self.version(image.file), in: most)[0].width
    }

    /// A file rewritten since it was last attached has a new shape.
    private static func version(_ file: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return "draft \((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    private func card(_ lines: ReferencedLines) -> some View {
        LineCard(lines: lines, theme: theme) { openLines(lines.reference) }
            .overlay(alignment: .topTrailing) {
                Button { session.removeDraftLines(lines.reference) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(surfaceColors.foreground.opacity(0.55))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                .padding(.trailing, 10)
                .help("Remove \(lines.reference.label)")
                .accessibilityLabel("Remove \(lines.reference.spokenLabel)")
            }
    }

    private func picture(_ image: PromptImages.Reference, among files: [URL]) -> some View {
        Thumbnail(file: image.file, files: files, label: image.label, ask: { session.addQuote($0) })
            .overlay(alignment: .bottomLeading) {
                if !image.mark.isEmpty {
                    Text(image.mark)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(.black.opacity(0.55)))
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                Button { session.removeDraftImage(image.file) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(surfaceColors.background)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(surfaceColors.foreground.opacity(0.75)))
                        // Cut out of the picture, so it stands clear of whatever is there.
                        .background(Circle().fill(surfaceColors.background).padding(-1.5))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove \(image.label)")
                .accessibilityLabel("Remove \(image.label)")
            }
    }
}

private struct LineCard: NSViewRepresentable {
    let lines: ReferencedLines
    let theme: TranscriptTheme
    let open: () -> Void

    func makeNSView(context: Context) -> LineCardView {
        let view = LineCardView()
        view.trailingInset = 20
        return view
    }

    func updateNSView(_ view: LineCardView, context: Context) {
        view.open = open
        view.show(lines, theme: theme)
    }
}

private struct Thumbnail: NSViewRepresentable {
    let file: URL
    let files: [URL]
    let label: String
    let ask: (ComposerQuote) -> Void

    func makeNSView(context: Context) -> ThumbnailView { ThumbnailView(file: file, label: label) }
    func updateNSView(_ view: ThumbnailView, context: Context) {
        view.setAccessibilityLabel("Enlarge \(label)")
        view.files = files
        view.ask = ask
    }
}
