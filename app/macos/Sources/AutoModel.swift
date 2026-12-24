import Foundation

/// What Auto chose for a session, or would choose now, and why (`pcode.auto_model.AutoPick`).
struct AutoPickInfo: Codable, Hashable, Sendable {
    /// The `/model` entry that leaves the choice to Auto. Never a session's model once it started.
    static let spec = "auto"
    /// Before a host has said more: the choice waits for the session to start.
    static let undecided = AutoPickInfo(
        model: spec, reason: "Picks a model when the session starts, by what each subscription has left")

    let model: String
    let reason: String

    static func decode(_ value: Any?) -> AutoPickInfo? {
        guard let fields = value as? [String: Any],
              let model = fields["model"] as? String, !model.isEmpty,
              let reason = fields["reason"] as? String else { return nil }
        return AutoPickInfo(model: model, reason: reason)
    }

    /// The picker row's second line: what it would run on now, and what that plan has left.
    var rowDetail: String {
        guard model != Self.spec else { return "Picks by what each subscription has left" }
        let name = NativeSessionPaneContent.modelLabel(SessionMetadataDisplay.splitModel(model).name)
        // "Codex: 70% left (5h); passed over …" is "70% left (5h)" here: the row is narrow,
        // and the pill's tooltip and `/auto` have the rest.
        let left = reason.prefix { $0 != ";" }
        return "Now \(name) · \(left.firstIndex(of: ":").map { left[left.index($0, offsetBy: 2)...] } ?? left)"
    }

    /// The model pill's tooltip for a session on `running`.
    func tooltip(running: String, interactive: Bool) -> String {
        var text = model == Self.spec
            ? "Auto: \(reason)."
            : "Auto picked \(model).\n\(reason)."
        if model != Self.spec, running != Self.spec, running != model { text += "\nNow on \(running)." }
        guard interactive else { return text }
        return text + "\nClick to choose another model for this session (\(ShortcutAction.modelHint))"
    }
}

extension ComposerSession {
    /// What the picker's Auto row says, or nil to leave the row out. A session already on
    /// Auto keeps it.
    var cachedAutoChoice: AutoPickInfo? {
        guard !isConductor else { return nil }
        let live = connection == .attached && !state.startupPending
        return (live ? state.autoChoice : completion.catalog.snapshot.autoChoice)
            ?? (state.auto == nil ? nil : .undecided)
    }

    /// The `/model` entry the session is on: Auto, its team, or its model; "" for none.
    var modelChoice: String {
        guard !isConductor else { return state.model }
        return state.auto != nil ? AutoPickInfo.spec : state.team?.spec ?? state.model
    }
}
