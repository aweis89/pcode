import Dispatch
import Foundation

/// The app's one listener for macOS memory pressure. On each level change it trims the
/// app-wide caches (`trimAppCaches`), then tells its observers (the browser registry unloads
/// idle tabs). The system signals once per level change, so this doesn't thrash.
///
/// Nothing trimmed here is what a transcript on screen draws from: those keep their rows and
/// parsed text in their own document view, so trimming never reloads or moves what is shown.
@MainActor
final class PCodeMemoryPressure {
    enum Level {
        /// Memory is getting tight: shrink caches to a fraction.
        case warning
        /// The system is about to kill processes: keep only what can't be rebuilt cheaply.
        case critical
    }

    static let shared = PCodeMemoryPressure()

    private struct Observer {
        weak var owner: AnyObject?
        let handler: @MainActor (Level) -> Void
    }

    private var observers: [Observer] = []
    private var source: DispatchSourceMemoryPressure?
    private let trim: @MainActor (Level) -> Void

    /// `trim` shrinks the app-wide caches; tests pass their own so they never touch those.
    init(trim: @escaping @MainActor (Level) -> Void = PCodeMemoryPressure.trimAppCaches) {
        self.trim = trim
    }

    /// Run `handler` on every pressure change for as long as `owner` lives, starting the
    /// system listener on first use. `handler` should not retain `owner`.
    func addObserver(_ owner: AnyObject, handler: @escaping @MainActor (Level) -> Void) {
        observers.removeAll { $0.owner == nil }
        observers.append(Observer(owner: owner, handler: handler))
        start()
    }

    /// Begin listening, so app caches are trimmed even before any observer registers.
    func start() {
        guard source == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data, event.contains(.warning) || event.contains(.critical) else { return }
            MainActor.assumeIsolated {
                self?.handle(event.contains(.critical) ? .critical : .warning)
            }
        }
        source.activate()
        self.source = source
    }

    /// What a system pressure event does (called directly by tests).
    func handle(_ level: Level) {
        trim(level)
        observers.removeAll { $0.owner == nil }
        for observer in observers { observer.handler(level) }
    }

    /// Shrink the app-wide caches that rebuild from disk on demand.
    static func trimAppCaches(_ level: Level) {
        PCodeJournalCache.shared.trim(for: level)
        PCodePeekDigestCache.shared.trim(for: level)
        PCodePrismSyntaxHighlighter.shared.trim(for: level)
        PCodeFileIndex.releaseUnusedSharedIndexes()
        PCodeParkedTranscripts.shared.trim(for: level)
    }
}
