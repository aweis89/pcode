import Foundation

/// The heading of a row that stands for some of a turn's rows (`EarlierSteps`), and how the
/// stretch of work after a message is named (`foldingWork`).
struct WorkSection: Equatable {
    let title: String

    static let idPrefix = "work-section-"

    /// Named after the first row of the message it follows, which keeps its ID for as long as
    /// the message is shown.
    static func id(forFirstRowID rowID: String) -> String { idPrefix + rowID }
}
