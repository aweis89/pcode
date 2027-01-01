import SwiftUI

/// A Space of Pcode.app: some of the Mac's projects, such as those for work.
struct Space: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    /// An SF Symbol's name or an emoji. Empty when it has none.
    var icon = ""
    /// Named as in the Mac's `SpaceColor`.
    var color = ""

    /// One whose project isn't known yet is in every Space, so it is never out of reach.
    func includes(_ session: Session) -> Bool { session.spaces?.contains(id) ?? true }

    private var isEmoji: Bool {
        icon.unicodeScalars.first.map { !$0.isASCII && $0.properties.isEmoji } ?? false
    }

    /// Its name, after its emoji: a menu shows only pictures as icons.
    var title: String { isEmoji ? "\(icon) \(name)" : name }

    static let dot = "circle.fill"

    /// Its symbol, or a dot for one without. Nil when the title has an emoji.
    var symbolName: String? { isEmoji ? nil : UIImage(systemName: icon) == nil ? Self.dot : icon }

    /// The symbol in its color, as a menu only keeps the color of a picture, with the title's
    /// orange dot on it when something here `needsUser`.
    func symbol(needsUser: Bool = false) -> UIImage? {
        guard let name = symbolName,
              let symbol = UIImage(systemName: name)?.withTintColor(tint, renderingMode: .alwaysOriginal)
        else { return nil }
        guard needsUser else { return symbol }
        let size = symbol.size, dot = size.height * 0.45
        let corner = CGRect(x: size.width - dot * 0.8, y: -dot * 0.2, width: dot, height: dot)
        let bounds = CGRect(origin: .zero, size: size).union(corner)
        return UIGraphicsImageRenderer(bounds: bounds).image { context in
            symbol.draw(at: .zero)
            // A gap around the dot keeps it apart from a symbol of the same color.
            context.cgContext.setBlendMode(.clear)
            context.cgContext.fillEllipse(in: corner.insetBy(dx: -1.5, dy: -1.5))
            context.cgContext.setBlendMode(.normal)
            UIColor.systemOrange.setFill()
            context.cgContext.fillEllipse(in: corner)
        }.withRenderingMode(.alwaysOriginal)
    }

    var tint: UIColor {
        switch color {
        case "blue": .systemBlue
        case "purple": .systemPurple
        case "pink": .systemPink
        case "red": .systemRed
        case "orange": .systemOrange
        case "yellow": .systemYellow
        case "green": .systemGreen
        case "teal": .systemTeal
        case "gray": .systemGray
        default: .tintColor
        }
    }
}

extension Gateway {
    /// The projects a session can start in, those of the chosen Space first.
    var projectsBySpace: [Project] {
        guard let space else { return projects }
        let isHere = { (project: Project) in project.spaces?.contains(space.id) == true }
        return projects.filter(isHere) + projects.filter { !isHere($0) }
    }
}

/// The name of the Space the list is narrowed to, in place of its title. Opens the others.
struct SpacePicker: View {
    let choose: (Space?) -> Void
    @Environment(Gateway.self) private var gateway

    var body: some View {
        let space = gateway.space
        let needed = space.map { space in count(.needs) { !space.includes($0) } } ?? 0
        Menu {
            // Not a Picker, which leaves out the second line.
            Toggle("All Spaces", systemImage: "square.stack", isOn: isChosen(nil))
            ForEach(gateway.spaces) { space in
                Toggle(isOn: isChosen(space)) {
                    Text(space.title)
                    if let news = news(in: space) { Text(news) }
                    if let symbol = space.symbol(needsUser: count(.needs, where: space.includes) > 0) {
                        Image(uiImage: symbol)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let space, let name = space.symbolName {
                    // A dot says only the color, so it can be small.
                    Image(systemName: name)
                        .font(name == Space.dot ? .caption2 : .body)
                        .foregroundStyle(Color(space.tint))
                }
                Text(space?.title ?? "All Spaces")
                    .font(.title3.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                // What another Space hides must still be noticed when it waits on the user.
                if needed > 0 { Circle().fill(.orange).frame(width: 8, height: 8) }
            }
            .padding(.leading, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Space")
        .accessibilityValue((space?.name ?? "All Spaces") + (needed > 0 ? ", \(needed) in other Spaces need you" : ""))
        .accessibilityIdentifier("space-picker")
    }

    private func isChosen(_ space: Space?) -> Binding<Bool> {
        Binding { gateway.space == space } set: { _ in choose(space) }
    }

    /// What waits in `space`, in words.
    private func news(in space: Space) -> String? {
        let needed = count(.needs, where: space.includes)
        let unread = gateway.sessions.count { space.includes($0) && gateway.isUnread($0) }
        let parts = [
            needed > 0 ? "\(needed) need\(needed == 1 ? "s" : "") you" : nil,
            unread > 0 ? "\(unread) unread" : nil,
        ].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    private func count(_ group: SessionGroup, where included: (Session) -> Bool) -> Int {
        gateway.sessions.count { included($0) && gateway.statusGroup(of: $0) == group }
    }
}
