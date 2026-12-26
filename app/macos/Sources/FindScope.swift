import AppKit

/// What Find looks through.
enum FindScope: String, CaseIterable {
    /// What you and the agent said. Finished work stays folded.
    case conversation
    /// The work too, unfolded so it can be searched.
    case everything

    private static let key = "PcodeTranscriptFindScope"

    static var saved: FindScope {
        get { UserDefaults.standard.string(forKey: key).flatMap(FindScope.init) ?? .conversation }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var label: String { self == .conversation ? "Conversation" : "Everything" }

    func covers(_ item: TranscriptItem) -> Bool {
        guard self == .conversation else { return true }
        switch item.kind {
        case .prompt, .prose, .codeBlock, .figure, .table: return true
        case .tool, .toolGroup, .diff, .thinking, .note, .status, .continuation, .answerActions, .narration: return false
        }
    }
}

/// AppKit's find bar with the choice of what to look through at its end.
final class FindBarRow: NSView {
    let bar: NSView
    private let scope: NSSegmentedControl
    private let onChange: (FindScope) -> Void

    init(bar: NSView, scope current: FindScope, onChange: @escaping (FindScope) -> Void) {
        self.bar = bar
        self.onChange = onChange
        scope = NSSegmentedControl(
            labels: FindScope.allCases.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
        super.init(frame: bar.frame)
        scope.target = self
        scope.action = #selector(changed)
        scope.controlSize = .small
        scope.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        scope.selectedSegment = FindScope.allCases.firstIndex(of: current) ?? 0
        scope.setToolTip("Search what you and the agent wrote", forSegment: 0)
        scope.setToolTip("Search commands, output and reasoning too", forSegment: 1)
        scope.setAccessibilityLabel("Search in")
        autoresizingMask = [.width]
        addSubview(bar)
        addSubview(scope)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    @objc private func changed() { onChange(FindScope.allCases[scope.selectedSegment]) }

    override func layout() {
        super.layout()
        let size = scope.fittingSize
        // The bar needs its field and buttons; in a narrow pane the choice gives way.
        let fits = bounds.width > 420
        scope.isHidden = !fits
        let taken = fits ? size.width + 20 : 0
        bar.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - taken), height: bounds.height)
        scope.frame = CGRect(
            x: bounds.width - size.width - 10, y: ((min(bounds.height, 30) - size.height) / 2).rounded(),
            width: size.width, height: size.height)
    }
}
