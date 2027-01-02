import AVKit
import PDFKit
import QuickLook
import SwiftUI

/// A session's pictures, clips, documents and drawings, one at a time and in order, over the
/// dimmed conversation as on the Mac (`WorkspacePreview.cover`).
struct SlideshowView: View {
    let assets: [SessionAsset]
    @State private var current: SessionAsset.ID
    @State private var previewed: URL?
    @Environment(Gateway.self) private var gateway
    @Environment(\.dismiss) private var dismiss
    /// The reader's own, which a page and a drawing keep.
    @Environment(\.colorScheme) private var scheme

    init(_ slideshow: Slideshow) {
        assets = slideshow.assets
        _current = State(initialValue: slideshow.start)
    }

    var body: some View {
        let asset = assets.first { $0.id == current }
        let isPage = asset?.file?.kind == .page
        NavigationStack {
            // A page has sliders and the like of its own to drag.
            Pager(items: assets, current: $current, isLocked: isPage) { asset, isCurrent in
                switch asset.content {
                case .file(let file): FileSlide(file: file, title: asset.title, isCurrent: isCurrent, pageScheme: scheme)
                case .drawing(let drawing): DrawingSlide(drawing: drawing, scheme: scheme)
                }
            }
            .navigationTitle(asset?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbarColorScheme(.dark, for: .navigationBar, .bottomBar)
            .toolbar {
                if let file = asset?.file, case .ready(let place) = gateway.media.state(of: file) {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        ShareLink(item: place)
                        // It can select text in a picture, mark it up and play a GIF.
                        if [.image, .vector].contains(file.kind) {
                            Button("Quick Look", systemImage: "eye") { previewed = place }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                PagerControls(items: assets, current: $current, usesArrowKeys: !isPage)
            }
        }
        // The backdrop is dark whatever the conversation is.
        .environment(\.colorScheme, .dark)
        .presentationBackground(.black.opacity(0.92))
        .quickLookPreview($previewed)
    }
}

/// A file, fetched once it or the one beside it shows. A large one says how large and waits.
private struct FileSlide: View {
    let file: MediaFile
    let title: String
    let isCurrent: Bool
    let pageScheme: ColorScheme
    @Environment(Gateway.self) private var gateway

    var body: some View {
        let state = gateway.media.state(of: file)
        content(state)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: file.id) {
                gateway.media.recall(file)
                if gateway.media.state(of: file) == .waiting, let bytes = file.bytes, bytes <= MediaStore.largestUnasked {
                    gateway.media.load(file, automatically: true)
                }
            }
    }

    @ViewBuilder private func content(_ state: MediaStore.State) -> some View {
        switch state {
        case .ready(let place):
            switch file.kind {
            case .image, .vector: PictureSlide(file: file, place: place)
                .accessibilityElement()
                .accessibilityLabel(title)
                .accessibilityAddTraits(.isImage)
            case .video, .audio: PlayerSlide(file: file, place: place, isCurrent: isCurrent)
            case .pdf: DocumentView(file: place)
            case .page: WorkingPage(file: place).environment(\.colorScheme, pageScheme)
            case .other: notice(file.name) { EmptyView() }
            }
        case .loading(let part):
            VStack(spacing: 12) {
                ProgressView(value: part).frame(maxWidth: 180)
                Button("Stop") { gateway.media.stop(file) }
            }
        case .waiting:
            notice(file.bytes == nil ? MediaSize.name(file.kind) : "\(MediaSize.name(file.kind)) · \(MediaSize.text(file))") {
                Button("Load") { gateway.media.load(file) }
            }
        case .failed(let reason):
            notice(reason) {
                if file.refused != true { Button("Try Again") { gateway.media.load(file) } }
            }
        }
    }

    private func notice(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        ContentUnavailableView {
            Label(text, systemImage: MediaSize.symbol(file.kind))
        } actions: {
            action()
        }
    }
}

private struct PictureSlide: View {
    let file: MediaFile
    let place: URL
    @Environment(\.displayScale) private var displayScale
    @State private var picture: Thumbnail.Picture?
    @State private var isUnreadable = false

    /// Of its longer side. By area, so the words on a screenshot of a long page stay sharp
    /// while three of them still fit in memory.
    private var maxPixels: Int {
        guard let width = file.width, let height = file.height, width > 0, height > 0 else { return 3000 }
        let scale = min(1, (12_000_000 / (Double(width) * Double(height))).squareRoot())
        return max(1, Int(Double(max(width, height)) * scale))
    }

    var body: some View {
        Group {
            if let picture {
                ZoomingImage(image: UIImage(cgImage: picture.image, scale: displayScale, orientation: .up))
                    .background { InkBacking(ink: picture.ink) }
            } else if isUnreadable {
                ContentUnavailableView("This picture can’t be shown.", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .task(id: place) {
            let made = await Thumbnail.of(place, maxPixels: maxPixels)
            guard !Task.isCancelled else { return }
            (picture, isUnreadable) = (made, made == nil)
        }
    }
}

private struct DrawingSlide: View {
    let drawing: Drawing
    let scheme: ColorScheme
    @State private var picture: UIImage?
    @State private var isMissing = false

    var body: some View {
        Group {
            if let picture {
                ZoomingImage(image: picture).id(ObjectIdentifier(picture))
            } else if isMissing {
                ContentUnavailableView("Couldn’t draw this", systemImage: "scribble.variable")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityLabel(drawing.title ?? "Drawing")
        .accessibilityValue(drawing.words)
        .accessibilityAddTraits(.isImage)
        .task(id: scheme) {
            let drawn = await drawing.image(isDark: scheme == .dark)
            guard !Task.isCancelled else { return }
            (picture, isMissing) = (drawn, drawn == nil)
        }
    }
}

/// Stops once the page is turned.
private struct PlayerSlide: View {
    let file: MediaFile
    let place: URL
    let isCurrent: Bool
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            // Made before the page is reached, so its first picture is there by then.
            if let player {
                VideoPlayer(player: player) {
                    if file.kind == .audio {
                        Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.white)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                Color.black
            }
        }
        .task(id: place) {
            // Or the silent switch would mute it. What dictation sets ignores the switch too, and
            // may be in use.
            let session = AVAudioSession.sharedInstance()
            if session.category != .playAndRecord { try? session.setCategory(.playback) }
            player = AVPlayer(url: place)
        }
        .onChange(of: isCurrent) { player?.pause() }
        .onDisappear { player?.pause() }
    }
}

private struct DocumentView: UIViewRepresentable {
    let file: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = PDFDocument(url: file)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}
