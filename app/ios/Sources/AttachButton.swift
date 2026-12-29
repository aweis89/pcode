import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Adds screenshots, photos and files to a message.
struct AttachButton: View {
    let input: AttachmentInput
    var showsTitle = false

    @State private var isPickingPhotos = false
    @State private var isPickingFiles = false
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { isPickingPhotos = true }
            Button("Paste Image", systemImage: "doc.on.clipboard", action: { input.paste(from: .general) })
            Button("Choose File", systemImage: "folder") { isPickingFiles = true }
        } label: {
            if input.isLoading {
                ProgressView().frame(width: 32, height: 32).accessibilityLabel("Adding")
            } else if showsTitle {
                // The whole row of a form, not just the words.
                Label("Add Attachment", systemImage: "paperclip")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            } else {
                Image(systemName: "plus")
                    .font(.body.weight(.medium))
                    .frame(width: 32, height: 32)
                    .background(Color(.tertiarySystemFill), in: .circle)
                    .contentShape(.circle)
                    .accessibilityLabel("Add Attachment")
            }
        }
        .accessibilityIdentifier("attach")
        // A pcode from before this has nowhere to put them.
        .disabled(!input.canAdd)
        .photosPicker(isPresented: $isPickingPhotos, selection: $picked, maxSelectionCount: max(1, input.room), matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            input.add(items.enumerated().map { index, item in
                let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
                let name = "Image \(input.files.count + index + 1).\(type.preferredFilenameExtension ?? "jpg")"
                return (name, { try await item.loadTransferable(type: Data.self) })
            })
        }
        .fileImporter(isPresented: $isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let limit = input.limit ?? 0
                input.add(urls.map { url in (url.lastPathComponent, { try await Self.read(url, limit: limit) }) })
            case .failure(let error):
                input.problem = error.localizedDescription
            }
        }
    }

    /// Off the main thread, as it may first have to come from iCloud.
    @concurrent private static func read(_ url: URL, limit: Int) async throws -> Data {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        // Not read when it can't be sent; a picture is made smaller, so it may be larger.
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        if let size = values.fileSize, size > limit, values.contentType?.conforms(to: .image) != true {
            throw Attachment.Problem(
                text: "\(url.lastPathComponent) is too large. The limit is \(limit / 1_000_000) MB per file.")
        }
        return try Data(contentsOf: url)
    }
}

/// The attachment menu and the text field share the same limits and pending upload state.
@MainActor
struct AttachmentInput {
    @Binding var files: [Attachment]
    @Binding var problem: String?
    /// Something picked is not in `files` yet, so the message must wait for it.
    @Binding var isLoading: Bool
    let limit: Int?

    var room: Int { max(0, Attachment.most - files.count) }
    var canAdd: Bool { !isLoading && room > 0 && limit != nil }

    func paste(from board: UIPasteboard) {
        guard canAdd else { return }
        guard board.hasImages else {
            problem = "There is no image to paste."
            return
        }
        // Nil when iOS asked whether it may, and was refused.
        guard let picture = Self.picture(on: board) else { return }
        add([(picture.name, { @Sendable [data = picture.data] () async throws -> Data? in data })])
    }

    /// The picture on `board` as it was copied, so a screenshot stays a PNG.
    static func picture(on board: UIPasteboard) -> (name: String, data: Data)? {
        for type in [UTType.png, .jpeg, .heic, .gif, .webP] {
            if let data = board.data(forPasteboardType: type.identifier) {
                return ("Pasted image.\(type.preferredFilenameExtension ?? "png")", data)
            }
        }
        return board.image?.pngData().map { ("Pasted image.png", $0) }
    }

    typealias Source = (name: String, load: @Sendable () async throws -> Data?)

    func add(_ sources: [Source]) {
        guard !isLoading, let limit else { return }
        problem = sources.count > room ? "A message can have \(Attachment.most) attachments." : nil
        let sources = sources.prefix(room)
        isLoading = true
        Task {
            defer { isLoading = false }
            for (name, load) in sources {
                do {
                    guard let data = try await load() else { throw Attachment.Problem(text: "\(name) could not be read.") }
                    // Off the main thread: a large photo takes a moment to make smaller.
                    files.append(try await Task.detached { try Attachment(name: name, data: data, limit: limit) }.value)
                } catch let error as Attachment.Problem {
                    problem = error.text
                } catch {
                    problem = "\(name) could not be read: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// What is attached to a message not sent yet, each with a button to take it off.
struct AttachmentStrip: View {
    @Binding var files: [Attachment]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(files) { file in
                    AttachmentTile(file: file)
                        .overlay(alignment: .topTrailing) {
                            Button("Remove \(file.name)", systemImage: "xmark.circle.fill") {
                                files.removeAll { $0 == file }
                            }
                            .labelStyle(.iconOnly)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.6))
                            .frame(width: 32, height: 32, alignment: .topTrailing)
                            .padding(3)
                            .contentShape(.rect)
                            .buttonStyle(.plain)
                        }
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}

/// An attached picture, or a file's name.
struct AttachmentTile: View {
    let file: Attachment

    private static let side: CGFloat = 60

    var body: some View {
        if let thumbnail = file.thumbnail {
            Image(uiImage: thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: Self.side, height: Self.side)
                .clipShape(.rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator), lineWidth: 0.5))
                .accessibilityLabel(file.name)
        } else {
            Label(file.name, systemImage: "doc")
                .font(.footnote)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.leading, 10)
                .padding(.trailing, 32)
                .frame(maxWidth: 190, minHeight: Self.side, alignment: .leading)
                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
        }
    }
}
