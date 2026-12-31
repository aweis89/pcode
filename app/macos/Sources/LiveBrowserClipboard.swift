import AppKit
import UniformTypeIdentifiers

/// Copy and paste between the Mac and hidden Chrome, which has a clipboard of its own.
///
/// Both are the real thing in the page, so its own handlers run. The Mac's clipboard goes in
/// only for a paste the user makes, and is wiped from Chrome's after it.
enum LiveBrowserClipboard {
    /// The Mac's, but one of its own in a build driven by a test, which mustn't touch the user's.
    @MainActor static let mac = ProcessInfo.processInfo.environment["GHOSTTY_DEBUG_SOCKET"] == nil
        ? NSPasteboard.general : NSPasteboard(name: .init("pcode-live-browser-test"))

    enum Content: Equatable {
        case text(String)
        case png(Data)

        /// Text if there is any: a copied table or filename comes with a picture of itself too.
        /// But a picture copied in Finder comes with its name, and is what was meant.
        init?(_ pasteboard: NSPasteboard) {
            let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            if let file = files?.first, UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true, let data = try? Data(contentsOf: file), let png = Self.png(data) {
                self = .png(png)
            } else if let text = pasteboard.string(forType: .string), !text.isEmpty {
                self = .text(text)
            } else if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff), let png = Self.png(data) {
                self = .png(png)
            } else {
                return nil
            }
        }

        private static func png(_ data: Data) -> Data? {
            if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return data }
            return NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
        }
    }

    enum Command: String {
        case copy, cut, paste

        var keys: [[String: Any]] {
            let (letter, code) = switch self {
            case .copy: ("c", 67)
            case .cut: ("x", 88)
            case .paste: ("v", 86)
            }
            let key: [String: Any] = [
                "key": letter, "code": "Key\(letter.uppercased())", "windowsVirtualKeyCode": code, "modifiers": 4,
            ]
            return [
                key.merging(["type": "rawKeyDown", "commands": [rawValue]]) { $1 },
                key.merging(["type": "keyUp"]) { $1 },
            ]
        }
    }

    /// Resolves to whether the browser took it.
    static func put(_ content: Content) -> String {
        switch content {
        case .text(let text):
            return "navigator.clipboard.writeText(\(literal(text))).then(() => true, () => false)"
        case .png(let data):
            return """
                (async () => {
                  const bytes = Uint8Array.from(atob('\(data.base64EncodedString())'), c => c.charCodeAt(0));
                  const type = 'image/png';
                  await navigator.clipboard.write([new ClipboardItem({ [type]: new Blob([bytes], { type }) })]);
                  return true;
                })().catch(() => false)
                """
        }
    }

    /// `text` as a script writes it. JSON is that, bar two line ends older engines refused.
    static func literal(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text) else { return "''" }
        return String(decoding: data, as: UTF8.self)
    }

    /// What the page copied, from `watchCopies`.
    static func copied(_ payload: String) -> Content? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String] else { return nil }
        if let text = value["text"], !text.isEmpty { return .text(text) }
        // Decoded, not just passed on: any page can say anything here.
        if let data = value["png"].flatMap({ Data(base64Encoded: $0) }), NSBitmapImageRep(data: data) != nil { return .png(data) }
        return nil
    }

    static func write(_ content: Content, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        switch content {
        case .text(let text): pasteboard.setString(text, forType: .string)
        case .png(let data): pasteboard.setData(data, forType: .png)
        }
    }

    static let binding = "__pcodeCopied"

    /// Tells the app what a page puts on the clipboard, by ⌘C or a Copy button. Runs before the
    /// page's own scripts, but `binding` may only come later (`LiveBrowserFrames.listen`): it is
    /// caught whenever it does, and never left for the page to call.
    static let watchCopies = """
        (() => {
          const name = '\(binding)', mark = Symbol.for('pcode.copied');
          if (self[mark]) return;
          Object.defineProperty(self, mark, { value: true });
          let tell = self[name];
          delete self[name];
          Object.defineProperty(self, name, { get: () => undefined, set: (given) => { tell = given; } });
          const say = (kind, data) => { try { if (data) tell?.(JSON.stringify({ [kind]: data })); } catch {} };
          for (const type of ['copy', 'cut']) addEventListener(type, (event) => {
            const data = event.clipboardData;
            if (!event.isTrusted || !data) return;
            let given;
            const set = data.setData;
            data.setData = (format, value) => {
              if (/^text(\\/plain)?$/i.test(format)) given = String(value);
              return set.call(data, format, value);
            };
            const field = document.activeElement;
            const inField = field && field.type !== 'password' && typeof field.selectionStart === 'number'
              && field.selectionEnd > field.selectionStart;
            const picked = inField ? field.value.slice(field.selectionStart, field.selectionEnd) : String(getSelection());
            // Once every handler has run.
            setTimeout(() => say('text', given ?? (event.defaultPrevented ? '' : picked)));
          }, true);
          const clipboard = self.Clipboard?.prototype;
          if (!clipboard) return;
          const { writeText, write } = clipboard;
          clipboard.writeText = function (text) {
            const done = writeText.apply(this, arguments);
            done.then(() => say('text', String(text)), () => {});
            return done;
          };
          clipboard.write = function (items) {
            const done = write.apply(this, arguments);
            done.then(async () => {
              for (const item of items) {
                if (item.types.includes('text/plain')) say('text', await (await item.getType('text/plain')).text());
                else if (item.types.includes('image/png')) {
                  const reader = new FileReader();
                  reader.onload = () => say('png', reader.result.split(',')[1]);
                  reader.readAsDataURL(await item.getType('image/png'));
                }
              }
            }).catch(() => {});
            return done;
          };
        })()
        """
}
