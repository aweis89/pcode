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
        case .tool, .toolGroup, .diff, .thinking, .note, .status, .continuation, .fork, .answerActions, .narration, .editFold: return false
        }
    }
}

/// Chooses what Find looks through.
final class FindScopeControl: NSSegmentedControl {
    private var onChange: (FindScope) -> Void = { _ in }

    convenience init(scope current: FindScope, onChange: @escaping (FindScope) -> Void) {
        self.init(labels: FindScope.allCases.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
        self.onChange = onChange
        target = self
        action = #selector(changed)
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        selectedSegment = FindScope.allCases.firstIndex(of: current) ?? 0
        setToolTip("Search what you and the agent wrote", forSegment: 0)
        setToolTip("Search commands, output and reasoning too", forSegment: 1)
        setAccessibilityLabel("Search in")
    }

    var showsWords = true {
        didSet {
            guard showsWords != oldValue else { return }
            for (segment, scope) in FindScope.allCases.enumerated() {
                setLabel(showsWords ? scope.label : "", forSegment: segment)
                setImage(showsWords ? nil : NSImage(
                    systemSymbolName: scope == .conversation ? "text.bubble" : "terminal",
                    accessibilityDescription: scope.label), forSegment: segment)
            }
        }
    }

    @objc private func changed() { onChange(FindScope.allCases[selectedSegment]) }
}
