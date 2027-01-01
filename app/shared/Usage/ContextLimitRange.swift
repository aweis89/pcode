import Foundation

/// The limits a session's context can have on its model, in tokens: how much the conversation
/// may fill before older messages are summarized.
protocol ContextLimitRange {
    var minimum: Int { get }
    /// The model's whole window.
    var maximum: Int { get }
}

extension ContextLimitRange {
    static var step: Int { 10_000 }

    /// The nearest round limit in range; the last stretch of the slider is the maximum itself.
    func snapped(_ tokens: Double) -> Int {
        if tokens >= Double(maximum - Self.step / 2) { return maximum }
        return clamped(Int((tokens / Double(Self.step)).rounded()) * Self.step)
    }

    func clamped(_ tokens: Int) -> Int { min(max(tokens, minimum), maximum) }

    /// As the Mac's context pill writes it (`compact_tokens`): `400k`, `1.05m`.
    static func label(_ tokens: Int) -> String {
        let (value, digits, suffix) = tokens >= 1_000_000
            ? (Double(tokens) / 1_000_000, 2, "m") : (Double(tokens) / 1_000, 1, "k")
        let text = value.formatted(
            .number.precision(.fractionLength(0...digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
        return text + suffix
    }
}
