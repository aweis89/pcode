import AppKit
import PDFKit
import SwiftUI
import WebKit

/// Native PDF viewing for browser tabs. WebKit still loads the PDF (so history, back/forward,
/// downloads and the agent see a normal page), and once it finishes the tab reads the bytes
/// strictly from WebKit's cache (never issuing a repeat network request) and shows them in
/// PDFKit on top: real text selection, find, zoom, page controls and "Ask Agent About Selection".
enum PCodeBrowserPDF {
    /// Larger PDFs stay in WebKit's built-in viewer.
    static let maxBytes = 64 * 1024 * 1024

    /// Main-frame response facts captured in `decidePolicyFor navigationResponse`, so non-PDF
    /// pages and declared-oversized PDFs skip the JS read completely.
    struct ResponseInfo: Sendable {
        let isPDF: Bool
        let expectedContentLength: Int64

        init(response: URLResponse) {
            self.isPDF = PCodeBrowserPDF.isPDFMIMEType(response.mimeType)
            self.expectedContentLength = response.expectedContentLength
        }
    }

    static func isPDFMIMEType(_ mimeType: String?) -> Bool {
        mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/pdf"
    }

    /// Function body for `PCodeBrowserSelection.run`: the document's bytes as base64 when the
    /// main frame shows a PDF, else null. Uses `mode: 'same-origin'` and `cache: 'only-if-cached'`
    /// so it never triggers a second network request, and streams `r.body` to abort immediately if
    /// an unlabelled or chunked response exceeds `maxBytes`.
    static let loadJS = """
        if (String(document.contentType || '').toLowerCase() !== 'application/pdf') return null;
        const r = await fetch(location.href, {
          credentials: 'include',
          mode: 'same-origin',
          cache: 'only-if-cached',
        });
        if (!r.ok) return null;
        const declared = Number(r.headers.get('content-length') || 0);
        if (Number.isFinite(declared) && declared > maxBytes) return null;
        let blob;
        if (r.body && typeof r.body.getReader === 'function') {
          const reader = r.body.getReader();
          const chunks = [];
          let total = 0;
          while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            if (!value || !value.byteLength) continue;
            total += value.byteLength;
            if (total > maxBytes) {
              try { await reader.cancel(); } catch (_) {}
              return null;
            }
            chunks.push(value);
          }
          if (total === 0) return null;
          blob = new Blob(chunks, { type: 'application/pdf' });
        } else {
          blob = await r.blob();
          if (blob.size === 0 || blob.size > maxBytes) return null;
        }
        return await new Promise((resolve, reject) => {
          const reader = new FileReader();
          reader.onload = () => {
            const result = String(reader.result || '');
            const comma = result.indexOf(',');
            resolve(comma >= 0 ? result.slice(comma + 1) : null);
          };
          reader.onerror = () => reject(reader.error);
          reader.readAsDataURL(blob);
        });
        """

    /// Decodes a base64 payload returned by `loadJS`, rejecting oversized strings before
    /// allocating the decoded byte buffer.
    static func decodeBase64(_ raw: String, maxBytes: Int = maxBytes) -> Data? {
        guard maxBytes > 0, !raw.isEmpty else { return nil }
        let maxEncodedBytes = (Int64(maxBytes) + 2) / 3 * 4
        guard Int64(raw.utf8.count) <= maxEncodedBytes,
              let data = Data(base64Encoded: raw),
              !data.isEmpty,
              data.count <= maxBytes
        else { return nil }
        return data
    }

    /// PDF files start with `%PDF-`, though some generators put junk before it (the spec
    /// tolerates up to 1 KB).
    static func isPDFData(_ data: Data) -> Bool {
        let head = data.prefix(1024)
        return head.range(of: Data("%PDF-".utf8)) != nil
    }

    /// A document PDFKit can show unaided. Nil for non-PDF data, oversized files, and
    /// password-locked files (which WebKit's viewer can prompt for).
    static func document(from data: Data, maxBytes: Int = maxBytes) -> PDFDocument? {
        guard !data.isEmpty, data.count <= maxBytes, isPDFData(data),
              let document = PDFDocument(data: data), !document.isLocked,
              document.pageCount > 0
        else { return nil }
        return document
    }

    /// Reads a local PDF the tab loaded from a `file:` URL.
    static func localData(at url: URL, maxBytes: Int = maxBytes) async -> Data? {
        guard maxBytes > 0, url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 0, size <= maxBytes,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  data.count <= maxBytes
            else { return nil }
            return data
        }.value
    }
}

/// PDFKit view with "Ask Agent About Selection" at the top of its context menu.
final class PCodeBrowserPDFKitView: PDFView {
    weak var browserTab: PCodeBrowserTab?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let tab = browserTab, tab.canAskAgent,
              PCodeBrowserSelection.normalized(currentSelection?.string) != nil
        else { return menu }
        let item = NSMenuItem(title: "Ask Agent About Selection", action: #selector(askAgent(_:)), keyEquivalent: "")
        item.target = self
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    @objc private func askAgent(_ sender: Any?) {
        if browserTab?.askAgent(about: currentSelection?.string) != true { NSSound.beep() }
    }
}

/// Page position, zoom and find for the floating PDF controls.
@MainActor
final class PCodeBrowserPDFControlsModel: ObservableObject {
    @Published private(set) var pageNumber = 0
    @Published private(set) var pageCount = 0
    @Published var query = "" {
        didSet {
            if query != oldValue, noMatch { noMatch = false }
        }
    }
    @Published private(set) var noMatch = false
    private weak var view: PDFView?
    private var lastMatch: PDFSelection?

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func attach(_ view: PDFView) {
        guard self.view !== view else { return }
        if let old = self.view { NotificationCenter.default.removeObserver(self, name: nil, object: old) }
        self.view = view
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewDocumentChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(sync), name: name, object: view)
        }
        sync()
    }

    func detach(_ view: PDFView) {
        guard self.view === view else { return }
        NotificationCenter.default.removeObserver(self, name: nil, object: view)
        self.view = nil
        lastMatch = nil
    }

    @objc private func sync() {
        guard let view, let document = view.document else {
            pageNumber = 0
            pageCount = 0
            return
        }
        pageCount = document.pageCount
        pageNumber = view.currentPage.map { document.index(for: $0) + 1 } ?? 0
        if lastMatch?.pages.first?.document !== document { lastMatch = nil }
    }

    var canGoBack: Bool { view?.canGoToPreviousPage ?? false }
    var canGoForward: Bool { view?.canGoToNextPage ?? false }

    func previousPage() { view?.goToPreviousPage(nil) }
    func nextPage() { view?.goToNextPage(nil) }
    func zoomIn() { view?.zoomIn(nil) }
    func zoomOut() { view?.zoomOut(nil) }
    func fit() { view?.autoScales = true }

    /// Selects the next match for `query` (wrapping), or the previous one.
    func find(backwards: Bool = false) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let view, let document = view.document, !text.isEmpty else { return }
        var options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if backwards { options.insert(.backwards) }
        let from = lastMatch?.string?.localizedCaseInsensitiveCompare(text) == .orderedSame ? lastMatch : nil
        let match = document.findString(text, fromSelection: from, withOptions: options)
            ?? (from != nil ? document.findString(text, fromSelection: nil, withOptions: options) : nil)
        noMatch = match == nil
        lastMatch = match
        guard let match else { return }
        view.setCurrentSelection(match, animate: true)
        view.go(to: match)
    }
}

/// The PDF overlay: PDFKit plus small floating page/zoom/find controls.
struct PCodeBrowserPDFView: View {
    let document: PDFDocument
    let tab: PCodeBrowserTab
    @StateObject private var controls = PCodeBrowserPDFControlsModel()

    var body: some View {
        PCodeBrowserPDFContainer(document: document, tab: tab, controls: controls)
            .overlay(alignment: .bottom) {
                PCodeBrowserPDFControlBar(controls: controls, tab: tab)
                    .padding(.bottom, 10)
            }
    }
}

/// Floating page/zoom/find controls for the native PDF viewer.
struct PCodeBrowserPDFControlBar: View {
    @ObservedObject var controls: PCodeBrowserPDFControlsModel
    let tab: PCodeBrowserTab
    @FocusState private var findFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            button("chevron.up", help: "Previous page", enabled: controls.canGoBack, controls.previousPage)
            Text(controls.pageCount > 0 ? "\(controls.pageNumber) / \(controls.pageCount)" : "–")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.75))
                .frame(minWidth: 36)
            button("chevron.down", help: "Next page", enabled: controls.canGoForward, controls.nextPage)
            Divider().frame(height: 14)
            button("minus.magnifyingglass", help: "Zoom out", enabled: true, controls.zoomOut)
            button("plus.magnifyingglass", help: "Zoom in", enabled: true, controls.zoomIn)
            button("arrow.up.left.and.arrow.down.right", help: "Fit to width", enabled: true, controls.fit)
            Divider().frame(height: 14)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.65))
                TextField(
                    "Find",
                    text: $controls.query,
                    prompt: Text("Find").foregroundStyle(Color.primary.opacity(0.7))
                )
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .frame(width: 88)
                .focused($findFocused)
                .foregroundStyle(controls.noMatch ? Color.red : Color.primary)
                .onSubmit { controls.find(backwards: NSEvent.modifierFlags.contains(.shift)) }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(colorScheme == .dark ? Color.black.opacity(0.24) : Color.primary.opacity(0.07))
            )
            .overlay(
                Capsule().strokeBorder(
                    findFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12),
                    lineWidth: 1
                )
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background {
            Capsule()
                .fill(.thickMaterial)
                .overlay(
                    Capsule().fill(
                        colorScheme == .dark
                            ? Color(white: 0.14).opacity(0.65)
                            : Color(white: 0.96).opacity(0.55)
                    )
                )
        }
        .overlay(Capsule().strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12)))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        // ⌘F on a PDF lands in this find field (`PCodeBrowserShortcut.find`), unless hidden by an error overlay.
        .onReceive(tab.find.$focusRequest.dropFirst()) { _ in
            if tab.navigationError == nil { findFocused = true }
        }
        .onReceive(tab.$navigationError) { error in
            if error != nil { findFocused = false }
        }
    }

    private func button(_ symbol: String, help: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct PCodeBrowserPDFContainer: NSViewRepresentable {
    let document: PDFDocument
    let tab: PCodeBrowserTab
    let controls: PCodeBrowserPDFControlsModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PCodeBrowserPDFKitView {
        let view = PCodeBrowserPDFKitView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.delegate = context.coordinator
        update(view, context: context)
        return view
    }

    func updateNSView(_ view: PCodeBrowserPDFKitView, context: Context) {
        update(view, context: context)
    }

    static func dismantleNSView(_ view: PCodeBrowserPDFKitView, coordinator: Coordinator) {
        coordinator.controls?.detach(view)
        coordinator.controls = nil
        if coordinator.tab?.pdfView === view { coordinator.tab?.pdfView = nil }
        coordinator.tab = nil
        view.delegate = nil
        view.browserTab = nil
        view.document = nil
    }

    private func update(_ view: PCodeBrowserPDFKitView, context: Context) {
        context.coordinator.tab = tab
        context.coordinator.controls = controls
        view.browserTab = tab
        if view.document !== document { view.document = document }
        tab.pdfView = view
        controls.attach(view)
    }

    /// Links in the PDF open in the tab (web) or their app (`mailto:` and the like);
    /// in-document links are PDFKit's own.
    final class Coordinator: NSObject, PDFViewDelegate {
        weak var tab: PCodeBrowserTab?
        weak var controls: PCodeBrowserPDFControlsModel?

        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            MainActor.assumeIsolated {
                guard let tab, !tab.isClosed else { return }
                if PCodeBrowserLinkTarget.isWebLink(url) {
                    tab.open(url)
                } else if PCodeBrowserTab.isExternalAppURL(url) {
                    tab.handleExternalAppURL(url, from: sender.window)
                }
            }
        }
    }
}
