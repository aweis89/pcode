import QuickLook
import SwiftUI

/// What an answer's Markdown needs to know to show the files in it.
struct AnswerFiles: Equatable {
    /// A file as the Mac describes it, or one it is still to describe.
    enum Place: Equatable {
        case file(MediaFile)
        case expected
    }

    enum Places: Equatable {
        case files([MediaFile])
        case expected
    }

    private var known: [String: MediaFile] = [:]
    private var isStreaming = false

    init() {}

    init(_ media: [MediaFile]?, isStreaming: Bool) {
        known = Dictionary((media ?? []).map { ($0.path, $0) }) { $1 }
        self.isStreaming = isStreaming
    }

    /// Nil for one to show as text: from a pcode that can't send files.
    func place(of reference: MediaReference) -> Place? {
        guard let file = known[reference.path] else { return isStreaming ? .expected : nil }
        return file.pending == true ? .expected : .file(file)
    }

    func place(of spec: ComparisonSpec) -> Places? {
        let files = spec.sides.compactMap { known[$0.path] }
        guard files.count == spec.sides.count else { return isStreaming ? .expected : nil }
        return files.contains { $0.pending == true } ? .expected : .files(files)
    }
}

extension EnvironmentValues {
    @Entry var answerFiles = AnswerFiles()
}

/// A file named in an answer, where it was named. Tap it to open it.
struct AnswerFile: View {
    let reference: MediaReference
    /// Whether nothing else shows its caption.
    let isAlone: Bool
    @Environment(\.answerFiles) private var files
    @State private var opened: URL?

    var body: some View {
        switch files.place(of: reference) {
        case .file(let file):
            MediaTile(file: file, caption: reference.caption) { opened = $0 }
                .quickLookPreview($opened)
        case .expected:
            MediaPlaceholder(caption: reference.caption, kind: MediaKind(URL(fileURLWithPath: reference.path)))
        case nil:
            if isAlone { Text(MarkdownText.inline(reference.source)) }
        }
    }
}

/// A `compare` block: its pictures or clips, each under its name and what to notice. Tap one
/// to flip through them all.
struct ComparisonBlock: View {
    let spec: ComparisonSpec
    /// One for each side.
    let files: [MediaFile]
    @Environment(Gateway.self) private var gateway
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var opened: URL?

    var body: some View {
        let perRow = Self.isPaired(files, layout: spec.layout) && !typeSize.isAccessibilitySize ? 2 : 1
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 8) {
            ForEach(Array(stride(from: 0, to: files.count, by: perRow)), id: \.self) { first in
                let row = first..<min(first + perRow, files.count)
                // Names share a row, so the pictures under them line up.
                GridRow(alignment: .bottom) {
                    ForEach(row, id: \.self) { ComparisonHeader(side: spec.sides[$0]) }
                }
                .padding(.top, first == 0 ? 0 : 8)
                GridRow {
                    ForEach(row, id: \.self) { index in
                        // A clip's card goes by its file's name, since its label is right above.
                        MediaTile(file: files[index], caption: spec.hasClips ? "" : spec.sides[index].label) { opened = $0 }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .mediaCard()
        .quickLookPreview($opened, in: files.compactMap { file in
            if case .ready(let place) = gateway.media.state(of: file) { place } else { nil }
        })
    }

    /// Whether they are all portrait, so two fit side by side and are still large enough to read.
    nonisolated static func isPaired(_ files: [MediaFile], layout: ComparisonLayout?) -> Bool {
        layout != .stacked && files.allSatisfy { file in
            guard let width = file.width, let height = file.height else { return false }
            return height > width
        }
    }
}

private struct ComparisonHeader: View {
    let side: ComparisonSpec.Side

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(side.label).font(.subheadline.weight(.semibold))
            if let description = side.description {
                Text(description).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One file: a picture in its own shape, or a card for anything else.
struct MediaTile: View {
    let file: MediaFile
    let caption: String
    /// Shows a file that is here in Quick Look.
    let open: (URL) -> Void

    var body: some View {
        Group {
            if [.image, .vector].contains(file.kind), file.missing == nil {
                PictureTile(file: file, caption: caption, open: open)
            } else {
                FileCard(file: file, caption: caption, open: open)
            }
        }
        .textSelection(.disabled)
    }
}

/// A picture, in its final size from the start so the text below never moves.
struct PictureTile: View {
    let file: MediaFile
    let caption: String
    let open: (URL) -> Void
    var thumbnailSide: CGFloat?

    @Environment(Gateway.self) private var gateway
    @Environment(\.displayScale) private var displayScale
    @State private var isVisible = false
    @State private var picture: Thumbnail.Picture?
    @State private var isUnreadable = false

    private struct Look: Equatable {
        let file: String
        let place: URL?
        let isVisible: Bool
    }

    private var state: MediaStore.State { gateway.media.state(of: file) }
    private var place: URL? { if case .ready(let place) = state { place } else { nil } }
    private var isLarge: Bool { (file.bytes ?? 0) > MediaStore.largestUnasked }

    var body: some View {
        let size = thumbnailSide.map { CGSize(width: $0, height: $0) } ?? MediaSize.fitted(file)
        Button(action: act) {
            Color.clear
                .aspectRatio(size, contentMode: .fit)
                .overlay { content(isSmall: size.width < 150 || size.height < 80) }
                .background(place == nil || picture == nil ? Color(.tertiarySystemFill) : .clear)
                .clipShape(.rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator), lineWidth: 0.5) }
                .frame(maxWidth: size.width)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44, alignment: .topLeading)
        .accessibilityElement()
        .accessibilityLabel(caption.isEmpty ? file.name : caption)
        .accessibilityValue(spoken)
        .accessibilityAddTraits([.isImage, .isButton])
        .accessibilityAction { act() }
        .onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
        // Let go of while it is out of sight: an answer can have dozens.
        .task(id: Look(file: file.id, place: place, isVisible: isVisible)) {
            guard isVisible else { return picture = nil }
            // Here and not as it comes into sight: it can change while it is there. Also with one
            // that was here: iOS, or newer files, may have taken its room since.
            gateway.media.recall(file)
            if state == .waiting, !isLarge { gateway.media.load(file) }
            guard let place else { return picture = nil }
            let pixels = Int(min(2400, max(size.width, size.height) * displayScale))
            let made = await Thumbnail.of(place, maxPixels: pixels)
            guard !Task.isCancelled else { return }
            picture = made
            isUnreadable = made == nil
        }
    }

    @ViewBuilder
    private func content(isSmall: Bool) -> some View {
        if let picture, place != nil {
            Image(decorative: picture.image, scale: displayScale)
                .resizable()
                .aspectRatio(contentMode: thumbnailSide == nil ? .fit : .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { InkBacking(ink: picture.ink) }
        } else if isSmall {
            Image(systemName: problem == nil ? "photo" : "exclamationmark.triangle").foregroundStyle(.secondary)
        } else {
            VStack(spacing: 8) {
                switch state {
                case .loading(let part) where isLarge:
                    ProgressView(value: part).frame(maxWidth: 140)
                    Text("\(MediaSize.text(file)) · Tap to stop")
                case .waiting where isLarge:
                    Image(systemName: "arrow.down.circle").font(.title2)
                    Text("Tap to load · \(MediaSize.text(file))")
                default:
                    if let problem {
                        Text(problem).multilineTextAlignment(.center)
                        if canRetry { Text("Retry").fontWeight(.semibold).foregroundStyle(Color.accentColor) }
                    } else {
                        Image(systemName: "photo").font(.title2)
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(12)
            .minimumScaleFactor(0.7)
        }
    }

    private var problem: String? {
        if case .failed(let reason) = state { return reason }
        return isUnreadable && place != nil ? "This picture can’t be shown." : nil
    }

    private var canRetry: Bool { place == nil && file.refused != true }

    private var spoken: String {
        if let problem { return canRetry ? "\(problem) Double-tap to retry." : problem }
        switch state {
        case .loading: return "Loading"
        case .waiting: return "Not loaded, \(MediaSize.text(file))"
        case .ready, .failed: return ""
        }
    }

    private func act() {
        gateway.media.recall(file)
        switch state {
        case .ready(let place): open(place)
        case .waiting: gateway.media.load(file)
        case .loading: if isLarge { gateway.media.stop(file) }
        case .failed: if canRetry { gateway.media.load(file) }
        }
    }
}

/// Paper behind a see-through picture whose lines would vanish into the answer.
private struct InkBacking: View {
    let ink: CGFloat?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let ink, scheme == .dark, ink < 0.35 {
            Color.white
        } else if let ink, scheme == .light, ink > 0.75 {
            Color(white: 0.12)
        }
    }
}

/// A clip, a sound, a document or a page, by name. Fetched once it is tapped, and then opened.
private struct FileCard: View {
    let file: MediaFile
    let caption: String
    let open: (URL) -> Void

    @Environment(Gateway.self) private var gateway
    /// Tapped, so it opens as soon as it is here.
    @State private var isWanted = false
    @State private var page: Page?

    private struct Page: Identifiable {
        let id: URL
    }

    private var state: MediaStore.State { gateway.media.state(of: file) }

    var body: some View {
        Button(action: act) {
            HStack(spacing: 12) {
                Image(systemName: MediaSize.symbol(file.kind))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium)).lineLimit(2)
                    detail.font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                mark.frame(width: 28, height: 28).foregroundStyle(Color.accentColor)
            }
            .frame(minHeight: 40)
            .mediaCard()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .task(id: file.id) { gateway.media.recall(file) }
        .onChange(of: state) { _, now in
            guard isWanted, case .ready(let place) = now else { return }
            isWanted = false
            show(place)
        }
        .fullScreenCover(item: $page) { PageSheet(title: title, file: $0.id) }
    }

    private var title: String {
        let named = file.kind == .page ? [file.title ?? "", caption] : [caption]
        return named.first { !$0.isEmpty } ?? file.name
    }

    private var canRetry: Bool { file.refused != true }

    private var detail: Text {
        let kind = MediaSize.name(file.kind)
        switch state {
        case .waiting, .ready: return Text(file.bytes == nil ? kind : "\(kind) · \(MediaSize.text(file))")
        case .loading(let part):
            let done = part.formatted(.percent.precision(.fractionLength(0)))
            return Text(file.bytes == nil ? "Loading" : "\(done) of \(MediaSize.text(file))").monospacedDigit()
        case .failed(let reason):
            guard canRetry else { return Text(reason) }
            return Text("\(reason) \(Text("Retry").fontWeight(.semibold).foregroundStyle(Color.accentColor))")
        }
    }

    @ViewBuilder
    private var mark: some View {
        switch state {
        case .waiting: Image(systemName: "arrow.down.circle").font(.title3).accessibilityLabel("Load")
        case .loading(let part):
            Image(systemName: "stop.fill").font(.caption2)
                .frame(width: 24, height: 24)
                .background {
                    Circle().stroke(Color(.tertiarySystemFill), lineWidth: 2.5)
                    Circle().trim(from: 0, to: part).stroke(Color.accentColor, lineWidth: 2.5).rotationEffect(.degrees(-90))
                }
                .accessibilityLabel("Stop")
        case .ready:
            Image(systemName: file.kind.plays ? "play.circle.fill" : "chevron.right")
                .font(file.kind.plays ? .title3 : .footnote.weight(.semibold))
                .accessibilityLabel("Open")
        case .failed: EmptyView()
        }
    }

    private func act() {
        gateway.media.recall(file)
        switch state {
        case .ready(let place): show(place)
        case .loading:
            isWanted = false
            gateway.media.stop(file)
        case .failed where !canRetry: break
        case .waiting, .failed:
            isWanted = true
            gateway.media.load(file)
        }
    }

    private func show(_ place: URL) {
        if file.kind == .page { page = Page(id: place) } else { open(place) }
    }
}

/// Where a file goes in an answer still being written. The Mac says what the files are once
/// it is whole, since the model may name one before it is there.
struct MediaPlaceholder: View {
    let caption: String
    let kind: MediaKind

    var body: some View {
        Label(caption.isEmpty ? MediaSize.name(kind) : caption, systemImage: MediaSize.symbol(kind))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, minHeight: [.image, .vector].contains(kind) ? 180 : 40)
            .mediaCard()
    }
}

enum MediaSize {
    /// As on the Mac: a phone's screenshot would otherwise be two screens tall.
    static let maxHeight: CGFloat = 420
    /// For a picture whose header doesn't say.
    static let unknown = CGSize(width: 400, height: 300)

    /// How large a picture is where there is room for it. A narrower place makes it smaller.
    static func fitted(_ file: MediaFile) -> CGSize {
        guard let width = file.width, let height = file.height, width > 0, height > 0 else { return unknown }
        let scale = min(1, maxHeight / CGFloat(height))
        // Never too thin to see or tap.
        return CGSize(width: max(8, CGFloat(width) * scale), height: max(8, CGFloat(height) * scale))
    }

    static func text(_ file: MediaFile) -> String {
        Int64(file.bytes ?? 0).formatted(.byteCount(style: .file))
    }

    static func name(_ kind: MediaKind) -> String {
        switch kind {
        case .image, .vector: "Picture"
        case .video: "Video"
        case .audio: "Sound"
        case .pdf: "PDF"
        case .page: "Web page"
        case .other: "File"
        }
    }

    static func symbol(_ kind: MediaKind) -> String {
        switch kind {
        case .image, .vector: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .pdf: "doc.richtext"
        case .page: "macwindow"
        case .other: "doc"
        }
    }
}

private extension View {
    /// The same card charts and drawings are on.
    func mediaCard() -> some View {
        padding(12).background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
    }
}
