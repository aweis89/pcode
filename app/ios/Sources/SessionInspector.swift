import SwiftUI

/// What is open beside a session, wherever there is room for it: a column in a wide window,
/// a sheet in others. What is open outlives the move from one to the other.
///
/// A closing sheet reports that it closed, also when it was the window's new size
/// that closed it. Keep this in `@State`, so those reports are judged by where it is now.
struct SessionInspector: Equatable {
    /// Detail container width at or above which `/btw` docks as a right-hand column
    /// (covers 13" portrait iPad at 1024 pt and 11" landscape iPad with sidebar at ~882 pt,
    /// while 11" portrait iPad at 834 pt and iPhone use an interactive sheet).
    static let sideSplitThreshold: CGFloat = 880

    /// Column width for a docked `/btw` side panel, leaving at least ~540 pt for main.
    static func sideColumnWidth(for detailWidth: CGFloat) -> CGFloat {
        min(380, max(340, detailWidth - 540))
    }

    enum Panel: Equatable {
        case work(Work)
        case changes
        case side
    }

    /// Stays after closing, so that what slides away is not empty.
    private(set) var panel: Panel?
    /// The file whose diff was opened, which the others follow (`DiffPager`), always in the sheet: a column is too narrow for code.
    /// Stays until the sheet is gone, for the same reason.
    private(set) var file: Changes.File?
    private(set) var inColumn = false
    private(set) var sideInColumn = false
    private var isOpen = false
    private var isFileOpen = false

    /// Whether the active panel docks beside the conversation instead of opening in a sheet.
    var activePanelInColumn: Bool {
        panel == .side ? sideInColumn : inColumn
    }

    var showsColumn: Bool { isOpen && activePanelInColumn }

    /// Over the column it only holds a diff, so closing it goes back to the column.
    var showsSheet: Bool {
        get { isOpen && (!activePanelInColumn || isFileOpen) }
        set {
            guard !newValue else { return }
            if activePanelInColumn { isFileOpen = false } else { close() }
        }
    }

    /// Separate sheet bindings for Work/Changes vs `/btw` so their distinct sheet
    /// configurations (`.page` sizing vs interactive `.medium` detent) never swap on a live sheet.
    var showsInspectorSheet: Bool {
        get { panel != .side && showsSheet }
        set {
            guard !newValue, panel != .side else { return }
            showsSheet = false
        }
    }

    var showsSideSheet: Bool {
        get { panel == .side && isOpen && !sideInColumn }
        set {
            guard !newValue, panel == .side else { return }
            close()
        }
    }

    /// The sheet's navigation: the panel, then the diff.
    var path: [Changes.File] {
        get { file.map { [$0] } ?? [] }
        set {
            if let file = newValue.last {
                open(file)
            } else if isOpen {
                (file, isFileOpen) = (nil, false)
            }
        }
    }

    mutating func show(_ panel: Panel) {
        self.panel = panel
        (file, isFileOpen) = (nil, false)
        isOpen = true
    }

    mutating func open(_ file: Changes.File) {
        self.file = file
        isFileOpen = true
    }

    mutating func close() {
        isOpen = false
    }

    mutating func place(inColumn: Bool, sideInColumn: Bool? = nil) {
        // A diff on its way out must not come back in the sheet the panel moves to.
        if !isFileOpen { file = nil }
        self.inColumn = inColumn
        self.sideInColumn = sideInColumn ?? inColumn
    }

    mutating func sheetClosed() {
        if !showsInspectorSheet { (file, isFileOpen) = (nil, false) }
    }
}

/// The inspector beside the conversation. Its header is its own: toolbar items in here would
/// end up among the conversation's.
struct InspectorColumn<Content: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(title).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Done", action: close)
                    .fontWeight(.semibold)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .padding(.horizontal, 16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The inspector over the conversation, and any file's diff.
struct InspectorSheet<Content: View>: View {
    let session: String
    let title: String
    /// Whether the window is more than a phone's width.
    let isWide: Bool
    @Binding var inspector: SessionInspector
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack(path: $inspector.path) {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { done }
                .navigationDestination(for: Changes.File.self) { file in
                    DiffPager(session: session, file: file) { inspector.showsInspectorSheet = false }
                        .id(file.id)
                        .toolbar { done }
                        // The files are in the column behind, and Done goes back to them.
                        .navigationBarBackButtonHidden(inspector.inColumn)
                }
        }
        .presentationDetents(isWide ? [.large] : [.medium, .large])
        .presentationSizing(.page)
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { inspector.showsInspectorSheet = false }
        }
    }
}
