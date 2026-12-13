import AppKit
import PDFKit
import SwiftUI
import WebKit

/// Native PDF viewing for browser tabs. WebKit still loads the PDF (so history, back/forward,
/// downloads and the agent see a normal page), and once it finishes the tab re-reads the bytes
/// through the page's own network session and shows them in PDFKit on top: real text
/// selection, find, zoom, page controls and "Ask Agent About Selection".
enum PCodeBrowserPDF {
    /// Larger PDFs stay in WebKit's built-in viewer.
    static let maxBytes = 64 * 1024 * 1024

    /// Function body for `PCodeBrowserSelection.run`: the document's bytes as base64 when the
    /// main frame shows a PDF, else null. Same-origin fetch with the page's cookies, normally
    /// served from WebKit's cache.
    static let loadJS = """
        if (document.contentType !== 'application/pdf') return null;
        const r = await fetch(location.href, { credentials: 'include', cache: 'force-cache' });
        if (!r.ok) return null;
        const declared = Number(r.headers.get('content-length') || 0);
        if (declared > maxBytes) return null;
        const blob = await r.blob();
        if (blob.size > maxBytes) return null;
        return await new Promise((resolve, reject) => {
          const reader = new FileReader();
          reader.onload = () => resolve(String(reader.result).split(',')[1] || null);
          reader.onerror = () => reject(reader.error);
          reader.readAsDataURL(blob);
        });
        """

    /// PDF files start with `%PDF-`, though some generators put junk before it (the spec
    /// tolerates up to 1 KB).
    static func isPDFData(_ data: Data) -> Bool {
        let head = data.prefix(1024)
        return head.range(of: Data("%PDF-".utf8)) != nil
    }

    /// A document PDFKit can show unaided. Nil for non-PDF data and for password-locked
    /// files, which WebKit's viewer can prompt for.
    static func document(from data: Data) -> PDFDocument? {
        guard isPDFData(data), let document = PDFDocument(data: data), !document.isLocked,
              document.pageCount > 0
        else { return nil }
        return document
    }

    /// Reads a local PDF the tab loaded from a `file:` URL.
    static func localData(at url: URL) async -> Data? {
        guard url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes else {
                return nil
            }
            return try? Data(contentsOf: url, options: .mappedIfSafe)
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
    @Published var query = ""
    @Published private(set) var noMatch = false
    private weak var view: PDFView?
    private var lastMatch: PDFSelection?

    func attach(_ view: PDFView) {
        guard self.view !== view else { return }
        if let old = self.view { NotificationCenter.default.removeObserver(self, name: nil, object: old) }
        self.view = view
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewDocumentChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(sync), name: name, object: view)
        }
        sync()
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
    @FocusState private var findFocused: Bool

    var body: some View {
        PCodeBrowserPDFContainer(document: document, tab: tab, controls: controls)
            .overlay(alignment: .bottom) { controlBar.padding(.bottom, 10) }
    }

    private var controlBar: some View {
        HStack(spacing: 4) {
            button("chevron.up", help: "Previous page", enabled: controls.canGoBack, controls.previousPage)
            Text(controls.pageCount > 0 ? "\(controls.pageNumber) / \(controls.pageCount)" : "–")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44)
            button("chevron.down", help: "Next page", enabled: controls.canGoForward, controls.nextPage)
            Divider().frame(height: 14)
            button("minus.magnifyingglass", help: "Zoom out", enabled: true, controls.zoomOut)
            button("plus.magnifyingglass", help: "Zoom in", enabled: true, controls.zoomIn)
            button("arrow.up.left.and.arrow.down.right", help: "Fit to width", enabled: true, controls.fit)
            Divider().frame(height: 14)
            TextField("Find", text: $controls.query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .frame(width: 110)
                .focused($findFocused)
                .foregroundStyle(controls.noMatch ? Color.red : Color.primary)
                .onSubmit { controls.find(backwards: NSEvent.modifierFlags.contains(.shift)) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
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

    private func update(_ view: PCodeBrowserPDFKitView, context: Context) {
        context.coordinator.tab = tab
        view.browserTab = tab
        if view.document !== document { view.document = document }
        tab.pdfView = view
        controls.attach(view)
    }

    /// Links in the PDF open in the tab (web) or their app (`mailto:` and the like);
    /// in-document links are PDFKit's own.
    final class Coordinator: NSObject, PDFViewDelegate {
        weak var tab: PCodeBrowserTab?

        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            MainActor.assumeIsolated {
                guard let tab, !tab.isClosed else { return }
                if PCodeBrowserLinkTarget.isWebLink(url) {
                    tab.open(url)
                } else if PCodeBrowserTab.isExternalAppURL(url) {
                    _ = tab.externalURLOpener(url)
                }
            }
        }
    }
}
