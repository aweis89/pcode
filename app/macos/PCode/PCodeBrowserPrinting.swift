import AppKit
import Foundation
import PDFKit
import WebKit

/// Printing and "Save as PDF" helpers for browser tabs and popups.
enum PCodeBrowserPrint {
    /// Returns a fresh print configuration based on the user's shared macOS Page Setup.
    @MainActor
    static func makePrintInfo() -> NSPrintInfo {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.jobDisposition = .spool
        return info
    }

    /// Suggested print job / PDF filename derived from the page title or URL.
    static func jobTitle(pageTitle: String, url: URL?) -> String? {
        let trimmed = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        guard let url else { return nil }
        if url.isFileURL {
            let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        if let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return host
        }
        return nil
    }

    /// Builds an `NSPrintOperation` for `webView`, targeting `frame` via WebKit's private
    /// `_printOperationWithPrintInfo:forFrame:` when a frame handle is provided and supported,
    /// falling back to the public `WKWebView.printOperation(with:)` API.
    @MainActor
    static func makePrintOperation(
        for webView: WKWebView,
        frame: AnyObject?,
        printInfo: NSPrintInfo
    ) -> NSPrintOperation {
        if let frame {
            let selector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
            if webView.responds(to: selector), let imp = webView.method(for: selector) {
                typealias FramePrintOp = @convention(c) (
                    AnyObject, Selector, NSPrintInfo, AnyObject
                ) -> NSPrintOperation?
                if let op = unsafeBitCast(imp, to: FramePrintOp.self)(webView, selector, printInfo, frame) {
                    return op
                }
            }
        }
        return webView.printOperation(with: printInfo)
    }

    /// Bridges `NSPrintOperation.runModal(for:delegate:didRun:contextInfo:)` to a one-shot
    /// `@MainActor` completion closure without leaking the delegate.
    @MainActor
    private final class CompletionProxy: NSObject {
        private var retainSelf: CompletionProxy?
        private var completion: (@MainActor (Bool) -> Void)?

        init(completion: @escaping @MainActor (Bool) -> Void) {
            self.completion = completion
            super.init()
            self.retainSelf = self
        }

        @objc func printOperationDidRun(
            _ operation: NSPrintOperation,
            success: Bool,
            contextInfo: UnsafeMutableRawPointer?
        ) {
            let finish = completion
            completion = nil
            retainSelf = nil
            finish?(success)
        }
    }

    /// Presents `operation` as a print panel sheet on `window` (macOS's print panel provides
    /// "Save as PDF").
    @MainActor
    static func runOperation(
        _ operation: NSPrintOperation,
        jobTitle: String?,
        on window: NSWindow,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        if let jobTitle, !jobTitle.isEmpty {
            operation.jobTitle = jobTitle
        }
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        let proxy = CompletionProxy(completion: completion)
        operation.runModal(
            for: window,
            delegate: proxy,
            didRun: #selector(CompletionProxy.printOperationDidRun(_:success:contextInfo:)),
            contextInfo: nil
        )
    }
}

@MainActor
extension PCodeBrowserTab {
    /// Whether this tab currently has a document or web page that can be printed.
    var canPrint: Bool {
        guard !isClosed else { return false }
        if pdfDocument != nil { return true }
        guard let view = loadedWebView else { return false }
        if !currentURLString.isEmpty { return true }
        if let url = view.url, url.absoluteString != "about:blank" { return true }
        return false
    }

    /// Prints this tab's active document (native PDF overlay or loaded web page) as a sheet
    /// on its hosting window. Returns `true` when a print operation was started.
    @discardableResult
    func printPage(completion: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        guard canPrint, !isPrinting else {
            completion?(false)
            return false
        }

        if let document = pdfDocument {
            let title = PCodeBrowserPrint.jobTitle(
                pageTitle: pageTitle,
                url: loadedWebView?.url ?? URL(string: currentURLString)
            )
            if let handler = printPDFRequestHandler {
                isPrinting = true
                var finished = false
                handler(document, title) { [weak self] success in
                    guard !finished else { return }
                    finished = true
                    self?.isPrinting = false
                    completion?(success)
                }
                return true
            }
            guard let window = pdfView?.window ?? loadedWebView?.window,
                  window.attachedSheet == nil,
                  let operation = document.printOperation(
                      for: PCodeBrowserPrint.makePrintInfo(),
                      scalingMode: .pageScaleToFit,
                      autoRotate: true
                  )
            else {
                completion?(false)
                return false
            }
            isPrinting = true
            PCodeBrowserPrint.runOperation(operation, jobTitle: title, on: window) { [weak self] success in
                self?.isPrinting = false
                completion?(success)
            }
            return true
        }

        guard let view = loadedWebView else {
            completion?(false)
            return false
        }
        return printWebView(view, frame: nil, initiatedByPage: false, completion: completion)
    }

    /// Prints `webView` (either this tab's main view or one of its popup windows), invoked by
    /// `⌘P`, the toolbar menu, or a page's `window.print()` via `WKUIDelegate`.
    /// Guarantees `completion` runs at most once; returns `true` iff printing started.
    @discardableResult
    func printWebView(
        _ webView: WKWebView,
        frame: AnyObject? = nil,
        initiatedByPage: Bool = false,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        guard !isClosed, !isPrinting else {
            completion?(false)
            return false
        }

        if initiatedByPage {
            if suppressedDialogViews.contains(ObjectIdentifier(webView)) {
                completion?(false)
                return false
            }
            if webView === _webView, agentIsActing {
                appendConsoleEntry(level: "warn", message: "Page print() dismissed automatically")
                completion?(false)
                return false
            }
        }

        let title = PCodeBrowserPrint.jobTitle(
            pageTitle: webView === _webView ? pageTitle : (webView.title ?? ""),
            url: webView.url ?? (webView === _webView ? URL(string: currentURLString) : nil)
        )

        if let handler = printRequestHandler {
            isPrinting = true
            var finished = false
            handler(webView, frame, title) { [weak self] success in
                guard !finished else { return }
                finished = true
                self?.isPrinting = false
                completion?(success)
            }
            return true
        }

        guard let window = webView.window, window.attachedSheet == nil else {
            completion?(false)
            return false
        }

        let operation = PCodeBrowserPrint.makePrintOperation(
            for: webView,
            frame: frame,
            printInfo: PCodeBrowserPrint.makePrintInfo()
        )
        isPrinting = true
        PCodeBrowserPrint.runOperation(operation, jobTitle: title, on: window) { [weak self] success in
            self?.isPrinting = false
            completion?(success)
        }
        return true
    }
}

// MARK: - App Menu Integration

/// Installs `Print Page…` in the `File` menu without a key equivalent so `⌘P` stays
/// context-sensitive: Quick File Picker in workspaces and Print only while a browser tab
/// has focus (`PCodeBrowserShortcut.print`).
final class PCodeBrowserPrintMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeBrowserPrintMenu()
    static let title = "Print Page…"

    func installInFileMenu(_ fileMenu: NSMenu) {
        guard !fileMenu.items.contains(where: { $0.action == #selector(printBrowserPage(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(printBrowserPage(_:)), keyEquivalent: "")
        item.target = self
        if !fileMenu.items.isEmpty, fileMenu.items.last?.isSeparatorItem != true {
            fileMenu.addItem(.separator())
        }
        fileMenu.addItem(item)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(printBrowserPage(_:)) else { return true }
        return MainActor.assumeIsolated {
            Self.activePrintableTab()?.canPrint ?? false
        }
    }

    @objc private func printBrowserPage(_ sender: Any?) {
        MainActor.assumeIsolated {
            if Self.activePrintableTab()?.printPage() != true {
                NSSound.beep()
            }
        }
    }

    @MainActor
    private static func activePrintableTab() -> PCodeBrowserTab? {
        guard let window = NSApp.keyWindow,
              let workspace = PCodeWorkspaceController.existing?.workspace
        else { return nil }
        return workspace.printableBrowserTab(in: window)
    }
}
