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
                .tracksNearness()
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
        Group {
            if Self.canReveal(files, layout: spec.layout), !typeSize.isAccessibilitySize,
               !files.contains(where: hasFailed) {
                PictureReveal(spec: spec, files: files) { opened = $0 }
                    .id(files.map(\.id))
            } else {
                tiles
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .mediaCard()
        .quickLookPreview($opened, in: files.compactMap { file in
            if case .ready(let place) = gateway.media.state(of: file) { place } else { nil }
        })
    }

    private func hasFailed(_ file: MediaFile) -> Bool {
        if case .failed = gateway.media.state(of: file) { return true }
        return false
    }

    /// Never crop or stretch unrelated frames, or hide a download button behind the other side.
    static func canReveal(_ files: [MediaFile], layout: ComparisonLayout?) -> Bool {
        guard files.count == 2, layout == nil || layout == .slider,
              let width = files[0].width, let height = files[0].height, width > 0, height > 0 else { return false }
        return files.allSatisfy {
            $0.kind == .image && $0.width == width && $0.height == height && $0.missing == nil
                && ($0.bytes ?? 0) <= MediaStore.largestUnasked
        }
    }

    private var tiles: some View {
        let perRow = Self.isPaired(files, layout: spec.layout) && !typeSize.isAccessibilitySize ? 2 : 1
        return Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 8) {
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
    }

    /// Whether they are all portrait, so two fit side by side and are still large enough to read.
    nonisolated static func isPaired(_ files: [MediaFile], layout: ComparisonLayout?) -> Bool {
        layout == .sideBySide || layout != .stacked && files.allSatisfy { file in
            guard let width = file.width, let height = file.height else { return false }
            return height > width
        }
    }
}

private struct PictureReveal: View {
    let spec: ComparisonSpec
    let files: [MediaFile]
    let open: (URL) -> Void
    @State private var fraction: CGFloat = 0.5
    @Namespace private var canvas
    @Environment(\.isNearScreen) private var isNear

    var body: some View {
        let size = MediaSize.fitted(files[0])
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                ComparisonHeader(side: spec.before)
                ComparisonHeader(side: spec.after)
            }
            Color.clear.aspectRatio(size, contentMode: .fit)
                .overlay {
                    if isNear {
                        GeometryReader { proxy in
                            reveal(in: proxy.size)
                        }
                    } else {
                        Color.clear.accessibilityElement()
                            .accessibilityLabel("\(spec.before.spoken), \(spec.after.spoken)")
                            .accessibilityAddTraits(.isImage)
                    }
                }
                .frame(maxWidth: size.width)
        }
    }

    private func reveal(in size: CGSize) -> some View {
        let width = max(1, size.width)
        let split = width * fraction
        return ZStack {
            ForEach(0..<2, id: \.self) { index in
                let start = index == 0 ? 0 : split
                let end = index == 0 ? split : width
                let slice = Path(CGRect(x: start, y: 0, width: end - start, height: size.height))
                PictureTile(file: files[index], caption: spec.sides[index].spoken, open: open)
                    .clipShape(slice)
                    .contentShape(slice)
            }
            Rectangle().fill(.white).frame(width: 2).shadow(radius: 2)
                .position(x: split, y: size.height / 2)
                .allowsHitTesting(false)
            Image(systemName: "chevron.left.chevron.right")
                .font(.caption.bold()).foregroundStyle(.black)
                .frame(width: 32, height: 32).background(.white, in: .circle).shadow(radius: 3)
                .frame(width: 44, height: 44).contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(canvas))
                    .onChanged { fraction = min(1, max(0, $0.location.x / width)) })
                .accessibilityLabel("Compare pictures")
                .accessibilityValue("\(spec.before.label) \(Int((fraction * 100).rounded()))%")
                .accessibilityAdjustableAction { direction in
                    fraction = min(1, max(0, fraction + (direction == .increment ? 0.25 : -0.25)))
                }
                .position(x: min(width - 16, max(16, split)), y: size.height / 2)
        }
        .coordinateSpace(name: canvas)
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
    /// Shows a file that is here in Quick Look, where there is no slideshow (`openedAsset`).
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
    @Environment(\.openedAsset) private var openedAsset
    @Environment(\.isNearScreen) private var isNear
    @State private var picture: Thumbnail.Picture?
    @State private var isUnreadable = false

    private struct Look: Equatable {
        let file: String
        let place: URL?
        let isNear: Bool
    }

    private var state: MediaStore.State { gateway.media.state(of: file) }
    private var place: URL? { if case .ready(let place) = state { place } else { nil } }
    private var isLarge: Bool { (file.bytes ?? 0) > MediaStore.largestUnasked }

    var body: some View {
        let size = thumbnailSide.map { CGSize(width: $0, height: $0) } ?? MediaSize.fitted(file)
        let room = Color.clear.aspectRatio(size, contentMode: .fit)
        Group {
            if isNear { button(in: room, size: size) } else { room.frame(maxWidth: size.width) }
        }
        .frame(minWidth: 44, minHeight: 44, alignment: .topLeading)
        // Also while it is far: VoiceOver goes from one element to the next, however far that is.
        .accessibilityElement()
        .accessibilityLabel(caption.isEmpty ? file.name : caption)
        .accessibilityValue(spoken)
        .accessibilityAddTraits([.isImage, .isButton])
        .accessibilityAction { act() }
        // Let go of while it is far out of sight: an answer can have dozens.
        .task(id: Look(file: file.id, place: place, isNear: isNear)) {
            guard isNear else { return picture = nil }
            // Here and not as it comes near: it can change while it is there. Also with one
            // that was here: iOS, or newer files, may have taken its room since.
            gateway.media.recall(file)
            if state == .waiting, !isLarge { gateway.media.load(file, automatically: true) }
            guard let place else { return picture = nil }
            let pixels = Int(min(2400, max(size.width, size.height) * displayScale))
            let made = await Thumbnail.of(place, maxPixels: pixels)
            guard !Task.isCancelled else { return }
            picture = made
            isUnreadable = made == nil
        }
    }

    private func button(in room: some View, size: CGSize) -> some View {
        Button(action: act) {
            room
                .overlay { content(isSmall: size.width < 150 || size.height < 80) }
                .background(place == nil || picture == nil ? Color(.tertiarySystemFill) : .clear)
                .clipShape(.rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator), lineWidth: 0.5) }
                .frame(maxWidth: size.width)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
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
        case .ready(let place):
            if let openedAsset { openedAsset.wrappedValue = .file(file) } else { open(place) }
        case .waiting: gateway.media.load(file)
        case .loading: if isLarge { gateway.media.stop(file) }
        case .failed: if canRetry { gateway.media.load(file) }
        }
    }
}

/// Paper behind a see-through picture whose lines would vanish into the answer.
struct InkBacking: View {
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
    @Environment(\.openedAsset) private var openedAsset
    /// Tapped, so it opens as soon as it is here.
    @State private var isWanted = false
    @State private var page: Page?
    @Environment(\.isNearScreen) private var isNear
    /// Of the video itself, and until it is here, the Mac's.
    @State private var poster: Thumbnail.Picture?
    @State private var still: Thumbnail.Picture?
    @State private var stopped: String?

    private var video: URL? {
        if file.kind == .video, case .ready(let url) = state { return url }
        return nil
    }

    private struct Page: Identifiable {
        let id: URL
    }

    private var state: MediaStore.State { gateway.media.state(of: file) }

    var body: some View {
        Button(action: act) {
            VStack(alignment: .leading, spacing: 8) {
                if file.kind == .video, file.missing == nil {
                    preview
                }
                summary
            }
            .mediaCard()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .task(id: file.id) { gateway.media.recall(file) }
        // Or it would open by itself once the reader comes back.
        .onChange(of: isNear) { if !isNear { isWanted = false } }
        .onChange(of: state) { _, now in
            guard isWanted, case .ready(let place) = now else { return }
            isWanted = false
            show(place)
        }
        .fullScreenCover(item: $page) { PageSheet(title: title, file: $0.id) }
    }

    private var preview: some View {
        Color.black.opacity(0.86)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let shown = (video == nil ? nil : poster) ?? still {
                    Image(decorative: shown.image, scale: 1).resizable().scaledToFit()
                }
            }
            .overlay {
                if isNear {
                    Image(systemName: video == nil && still == nil ? "film" : "play.fill")
                        .font(.title3).foregroundStyle(.white)
                        .frame(width: 48, height: 48).background(.black.opacity(0.6), in: .circle)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let duration = poster?.duration, video != nil {
                    Text(duration).font(.caption.monospacedDigit().bold()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.7), in: .rect(cornerRadius: 5)).padding(6)
                }
            }
            .clipShape(.rect(cornerRadius: 8))
            .accessibilityHidden(true)
            .task(id: isNear ? file.id : nil) {
                guard isNear else { return still = nil }
                guard video == nil, let place = await gateway.media.poster(of: file) else { return }
                let picture = await Thumbnail.of(place, maxPixels: 1080)
                if !Task.isCancelled { still = picture }
            }
            .task(id: isNear ? file.id : nil) {
                guard isNear, stopped != file.id, state == .waiting,
                      MediaStore.previewsVideo(file) else { return }
                gateway.media.load(file, automatically: true)
            }
            .task(id: isNear ? video : nil) {
                poster = nil
                guard isNear, let video else { return }
                let frame = await Thumbnail.of(video, maxPixels: 1080)
                if !Task.isCancelled { poster = frame }
            }
    }

    private var summary: some View {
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
            if video == nil {
                mark.frame(width: 28, height: 28).foregroundStyle(Color.accentColor)
            }
        }
        .frame(minHeight: 40)
    }

    private var title: String {
        let named = file.kind == .page ? [file.title ?? "", caption] : [caption]
        return named.first { !$0.isEmpty } ?? file.name
    }

    private var canRetry: Bool { file.refused != true }

    private var detail: Text {
        let kind = MediaSize.name(file.kind)
        switch state {
        case .waiting, .ready:
            let info = file.bytes == nil ? kind : "\(kind) · \(MediaSize.text(file))"
            if video != nil, let duration = poster?.duration {
                return Text(info).accessibilityLabel("Play \(info), \(duration)")
            }
            return Text(info)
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
            stopped = file.id
            isWanted = false
            gateway.media.stop(file)
        case .failed where !canRetry: break
        case .waiting, .failed:
            isWanted = true
            gateway.media.load(file)
        }
    }

    private func show(_ place: URL) {
        if let openedAsset {
            openedAsset.wrappedValue = .file(file)
        } else if file.kind == .page {
            page = Page(id: place)
        } else {
            open(place)
        }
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
