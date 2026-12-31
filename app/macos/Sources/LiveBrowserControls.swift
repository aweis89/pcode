import AppKit
import SwiftUI

/// What hidden Chrome would open for a press, and never draws: Pcode opens its own instead.
enum LiveBrowserControl {
    case dropdown(LiveBrowserDropdown)
    case date(LiveBrowserDate)
    case color(NSColor)

    init?(_ value: Any?) {
        guard let value = value as? [String: Any] else { return nil }
        switch value["type"] as? String {
        case "select":
            guard let options = LiveBrowserDropdown(value) else { return nil }
            self = .dropdown(options)
        case "color": self = .color(NSColor(hex: value["value"] as? String ?? "") ?? .black)
        default:
            guard let date = LiveBrowserDate(value) else { return nil }
            self = .date(date)
        }
    }

    /// From a node up to `selector`, out of any web component or browser control it is part of.
    private static let up = """
        const up = (e, selector) => {
          while (e) {
            if (e.nodeType !== 1) e = e.parentElement ?? e.getRootNode().host;
            const found = e?.closest?.(selector);
            if (found) return found;
            e = e?.getRootNode?.().host;
          }
          return null;
        };
        """

    /// The control under a press, if it is one to open something for. Dates open from their
    /// icon and the space before it: a press on the text is for typing one.
    static let find = """
        function () { \(up)
          const c = up(this, 'select, input');
          if (!c || c.disabled || c.readOnly) return null;
          if (c.localName === 'select') {
            if (c.multiple || c.size > 1) return null;
            c.focus();
            const options = [];
            const add = (o, on) => options.push({ label: o.label, enabled: on && !o.disabled, index: o.index });
            for (const child of c.children) {
              if (child.localName !== 'optgroup') { if (child.localName === 'option') add(child, true); continue; }
              options.push({ label: child.label, enabled: false });
              for (const o of child.children) if (o.localName === 'option') add(o, !child.disabled);
            }
            return { type: 'select', options, selected: c.selectedIndex };
          }
          const { type, value, min, max, required } = c;
          if (type === 'color') return { type, value };
          const typing = this.nodeType !== 1 || this.closest('[pseudo="-webkit-datetime-edit-fields-wrapper"]');
          if (typing || !['date', 'time', 'datetime-local'].includes(type)) return null;
          return { type, value, min, max, required };
        }
        """

    static let choose = """
        function (index) { \(up)
          const s = up(this, 'select');
          if (!s || s.selectedIndex === index) return;
          s.selectedIndex = index;
          for (const type of ['input', 'change']) s.dispatchEvent(new Event(type, { bubbles: true }));
        }
        """

    /// With the browser's own setter: React replaces an input's, and ignores a value set through it.
    static let set = """
        function (value) { \(up)
          const c = up(this, 'input');
          if (!c || c.value === value) return;
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(c, value);
          for (const type of ['input', 'change']) c.dispatchEvent(new Event(type, { bubbles: true }));
        }
        """

    /// Before a right-click: `asked` says what to offer for it, or null if the page shows its own.
    static let expectMenu = """
        function () { \(up)
          const link = up(this, 'a[href]')?.href ?? '';
          const field = up(this, 'input, textarea, [contenteditable]:not([contenteditable=false])');
          const editable = !!field && !field.disabled && !field.readOnly
            && !['button', 'submit', 'reset', 'checkbox', 'radio', 'range', 'color', 'file', 'image'].includes(field.type);
          const view = (this.ownerDocument ?? this).defaultView;
          return { asked: new Promise((answer) => view.addEventListener('contextmenu', (event) => setTimeout(() => {
            const picked = editable && typeof field.selectionStart === 'number'
              ? field.type !== 'password' && field.selectionEnd > field.selectionStart : !!String(view.getSelection());
            answer(event.defaultPrevented ? null : { link, editable, picked });
          }), { once: true, capture: true })) };
        }
        """

    static let menu = "function () { return this.asked; }"
}

/// What a right-click can do here. Short on purpose: this is no replacement for a browser's own.
struct LiveBrowserMenu: Equatable {
    let link: URL?
    let editable: Bool
    let picked: Bool

    init?(_ value: Any?) {
        guard let value = value as? [String: Any] else { return nil }
        link = (value["link"] as? String).flatMap(URL.init(string:)).flatMap {
            ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil
        }
        editable = value["editable"] as? Bool ?? false
        picked = value["picked"] as? Bool ?? false
    }

    @MainActor
    func items(for browser: LiveBrowser, at point: CGPoint) -> [NSMenuItem] {
        // Weakly throughout: the browser's surface may hold on to the menu.
        var items: [NSMenuItem] = []
        if let link {
            items += [
                BlockMenuItem("Open Link in New Tab") { [weak browser] in browser?.newTab(link.absoluteString) },
                BlockMenuItem("Copy Link") { LiveBrowserClipboard.write(.text(link.absoluteString), to: LiveBrowserClipboard.mac) },
                .separator(),
            ]
        }
        if picked, editable { items.append(BlockMenuItem("Cut") { [weak browser] in browser?.copy(cut: true) }) }
        if picked { items.append(BlockMenuItem("Copy") { [weak browser] in browser?.copy() }) }
        if editable { items.append(BlockMenuItem("Paste") { [weak browser] in browser?.paste() }) }
        if picked || editable { items.append(.separator()) }
        items.append(BlockMenuItem("Point at This") { [weak browser] in browser?.pick(at: point) })
        return items
    }
}

/// A date, time or both, as an input holds it: a wall clock's, with no time zone.
struct LiveBrowserDate: Equatable {
    let type: String
    let value: Date
    let range: ClosedRange<Date>
    let required: Bool

    /// Wall-clock times are kept as if in this zone, which skips no hour.
    static let zone = TimeZone.gmt
    static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }()

    var hasDay: Bool { type != "time" }
    var hasTime: Bool { type != "date" }

    init?(_ value: [String: Any], now: Date = .now, here: TimeZone = .current) {
        guard let type = value["type"] as? String, Self.formats[type] != nil else { return nil }
        self.type = type
        required = value["required"] as? Bool ?? false
        let min = Self.date(value["min"] as? String, type) ?? .distantPast
        let max = Self.date(value["max"] as? String, type) ?? .distantFuture
        range = min <= max ? min...max : .distantPast ... .distantFuture
        let clock = now.addingTimeInterval(TimeInterval(here.secondsFromGMT(for: now)))
        let start = Self.date(value["value"] as? String, type) ?? Self.date(Self.text(clock, type), type) ?? clock
        self.value = Swift.min(Swift.max(start, range.lowerBound), range.upperBound)
    }

    func text(_ date: Date) -> String { Self.text(date, type) }

    private static let formats = ["date": "yyyy-MM-dd", "time": "HH:mm", "datetime-local": "yyyy-MM-dd'T'HH:mm"]

    private static func formatter(_ type: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.dateFormat = formats[type]
        return formatter
    }

    private static func text(_ date: Date, _ type: String) -> String { formatter(type).string(from: date) }

    private static func date(_ text: String?, _ type: String) -> Date? {
        // An input may hold seconds too, which there is no choosing here.
        let length = ["date": 10, "time": 5, "datetime-local": 16][type] ?? 0
        return text.flatMap { formatter(type).date(from: String($0.prefix(length))) }
    }
}

struct LiveBrowserDateView: View {
    let date: LiveBrowserDate
    let set: (String) -> Void
    let close: () -> Void
    @State private var value: Date

    init(date: LiveBrowserDate, set: @escaping (String) -> Void, close: @escaping () -> Void) {
        (self.date, self.set, self.close) = (date, set, close)
        _value = State(initialValue: date.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if date.hasDay {
                DatePicker("Date", selection: $value, in: date.range, displayedComponents: .date)
                    .datePickerStyle(.graphical)
            }
            if date.hasTime {
                DatePicker("Time", selection: $value, in: date.range, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.stepperField)
            }
            HStack {
                if !date.required {
                    Button("Clear") {
                        set("")
                        close()
                    }
                }
                Spacer()
                Button("Done") {
                    set(date.text(value))
                    close()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .labelsHidden()
        .fixedSize()
        .padding(12)
        .environment(\.calendar, LiveBrowserDate.calendar)
        .environment(\.timeZone, LiveBrowserDate.zone)
        .onChange(of: value) { _, value in
            set(date.text(value))
            if !date.hasTime { close() }
        }
    }
}

extension NSColor {
    /// `#rrggbb`, the only way a color input spells one. `hexString` rounds down, so a color
    /// would change by being looked at.
    var inputHex: String {
        guard let color = usingColorSpace(.sRGB) else { return "#000000" }
        return "#" + [color.redComponent, color.greenComponent, color.blueComponent]
            .map { String(format: "%02x", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
    }
}
