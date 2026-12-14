import Foundation

/// A tab's device viewport override: the web view is laid out at exactly `width`×`height`
/// CSS points (so media queries see that size), letterboxed in the pane. Nil on the tab
/// means Responsive: the page fills the pane as usual.
struct PCodeBrowserViewport: Equatable, Sendable {
    var width: Int
    var height: Int
    /// Also send a mobile Safari user agent (the Mobile preset), for sites that sniff it.
    var mobileUserAgent: Bool = false

    /// The named sizes the toolbar menu and the agent's `preset` offer.
    enum Preset: String, CaseIterable, Sendable {
        /// Responsive: no override.
        case desktop
        case mobile
        case tablet

        var title: String {
            switch self {
            case .desktop: return "Responsive"
            case .mobile: return "Mobile"
            case .tablet: return "Tablet"
            }
        }

        var symbol: String {
            switch self {
            case .desktop: return "macwindow"
            case .mobile: return "iphone"
            case .tablet: return "ipad"
            }
        }

        /// The override this preset applies (nil for Responsive).
        var viewport: PCodeBrowserViewport? {
            switch self {
            case .desktop: return nil
            case .mobile: return PCodeBrowserViewport(width: 390, height: 844, mobileUserAgent: true)
            case .tablet: return PCodeBrowserViewport(width: 820, height: 1180)
            }
        }
    }

    /// Accepted range for either side, in CSS points.
    static let sizeRange = 200...4000

    /// iOS Safari on an iPhone, sent with the Mobile preset.
    static let mobileUserAgentString =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// The preset this override matches exactly, or nil for a custom size.
    var preset: Preset? {
        Preset.allCases.first { $0.viewport == self }
    }

    /// "390×844".
    var sizeLabel: String { "\(width)×\(height)" }

    /// "Mobile 390×844", or just the size when custom.
    var label: String {
        guard let preset else { return sizeLabel }
        return "\(preset.title) \(sizeLabel)"
    }

    /// What an agent's viewport request asks for.
    enum Request: Equatable {
        /// No viewport keys at all: leave the tab as it is.
        case unchanged
        /// Apply this override, or clear it (nil).
        case set(PCodeBrowserViewport?)
        case invalid(String)
    }

    /// Parses `preset` ("mobile", "tablet", "desktop", or "reset") or `width` and `height`
    /// from an agent's params. A preset wins over a size given alongside it only when they
    /// agree; mixing a preset with a different size is refused rather than guessed at.
    static func parse(_ params: [String: Any]) -> Request {
        let rawPreset = params["preset"]
        let hasSize = params["width"] != nil || params["height"] != nil
        if rawPreset == nil && !hasSize { return .unchanged }

        if let rawPreset {
            guard let name = (rawPreset as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else {
                return .invalid("`preset` must be a string.")
            }
            let resolved: PCodeBrowserViewport?
            switch name {
            case "reset", "responsive", "off", "none":
                resolved = nil
            default:
                guard let preset = Preset(rawValue: name) else {
                    return .invalid("Unknown viewport preset `\(name)`. Use mobile, tablet, desktop, or reset.")
                }
                resolved = preset.viewport
            }
            if hasSize { return .invalid("Give either `preset` or `width` and `height`, not both.") }
            return .set(resolved)
        }

        guard let width = dimension(params["width"]), let height = dimension(params["height"]) else {
            return .invalid(
                "`width` and `height` must both be whole numbers from \(sizeRange.lowerBound) to \(sizeRange.upperBound)."
            )
        }
        var viewport = PCodeBrowserViewport(width: width, height: height)
        // A custom size equal to Mobile's still sends Mobile's user agent: same preset, same check.
        if let match = Preset.allCases.compactMap(\.viewport).first(where: { $0.width == width && $0.height == height }) {
            viewport = match
        }
        return .set(viewport)
    }

    /// Parses `screenshot`'s optional `viewport` param: a preset name, or an object with
    /// `preset` or `width`/`height`.
    static func parseScreenshotParam(_ raw: Any?) -> Request {
        switch raw {
        case nil, is NSNull:
            return .unchanged
        case let name as String:
            return parse(["preset": name])
        case let object as [String: Any]:
            let request = parse(object)
            return request == .unchanged ? .invalid("`viewport` needs a preset or a width and height.") : request
        default:
            return .invalid("`viewport` must be a preset name or an object with width and height.")
        }
    }

    /// A whole number in `sizeRange`; rejects booleans, fractions, and non-numbers.
    private static func dimension(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, !(raw is Bool) else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value.rounded() == value, let int = Int(exactly: value),
              sizeRange.contains(int)
        else { return nil }
        return int
    }

    /// The agent-facing description of `viewport`, merged into action results.
    static func resultFields(_ viewport: PCodeBrowserViewport?) -> [String: Any] {
        guard let viewport else { return ["viewport": "responsive"] }
        var fields: [String: Any] = [
            "viewport": viewport.preset?.rawValue ?? "custom",
            "width": viewport.width,
            "height": viewport.height,
        ]
        if viewport.mobileUserAgent { fields["mobile_user_agent"] = true }
        return fields
    }
}
