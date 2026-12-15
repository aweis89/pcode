import Foundation

/// Fills gaps in WebKit's extension APIs that would otherwise stop an extension's background
/// from starting, by patching Pcode's own unpacked copy of the extension before it loads.
///
/// WebKit omits several Chrome extension APIs — notably `chrome.notifications`,
/// `chrome.storage.managed`, `chrome.scripting.ExecutionWorld`, and some `chrome.webNavigation`
/// events such as `onCreatedNavigationTarget` — and rejects/throws (or sets `runtime.lastError`)
/// from `permissions.contains`/`request`/`remove` when asked about a Chrome permission name it
/// does not implement (such as `privacy`, which cross-browser extensions check under a Chrome UA).
/// For an extension whose manifest requests one of those permissions, a small shim
/// (`shimSource`) fills in only the missing namespaces/properties ahead of the background's own
/// code (no-op: notifications aren't shown and `getPermissionLevel` reports `denied`, managed
/// storage is empty, unsupported permission checks resolve to `false`). Modified WebKit
/// sub-namespace wrappers are pinned via a global symbol so
/// GC doesn't collect and recreate them without the added properties. Nothing else is touched,
/// a folder already patched is left as is, and ZIPs (which WebKit reads in place) are skipped.
/// Installing unpacks `.zip` and `.crx` archives into folders (`PCodeBrowserExtensionArchive`), so
/// only ZIPs from older installs or dropped into the managed folder by hand go unpatched.
enum PCodeBrowserExtensionCompat {
    static let shimFile = "__pcode_compat.js"
    static let scriptMarker = "/* pcode-compat */"
    static let scriptEndMarker = "/* /pcode-compat */"
    static let pageMarker = "<!-- pcode-compat -->"
    static let shimmedPermissions: Set<String> = ["notifications", "webNavigation", "scripting", "storage", "privacy"]

    static var shimSource: String { shimSource(includeNotifications: true) }

    static func shimSource(includeNotifications: Bool, bitwardenFirefox: Bool = false) -> String {
        // The SDK defines [Symbol.dispose] methods as its modules load. Install the
        // keys before either bundle runs, not after TypeScript's `using` throws.
        // MV2 still constructs MV3 injection options before selecting tabs.executeScript.
        // Supply just the enum, never a script execution method or permission.
        let labCompatibility = bitwardenFirefox ? """
          for (const key of ['dispose', 'asyncDispose']) {
            if (Symbol[key] === undefined) {
              Object.defineProperty(Symbol, key, { value: Symbol.for('Symbol.' + key) });
            }
          }
          defineMissing(globalThis.chrome, 'scripting', { ExecutionWorld: executionWorld });
        """ : ""
        let notificationsLine = includeNotifications
            ? "        defineMissing(space, 'notifications', notifications);\n"
            : ""
        return """
        /* pcode-compat */
        (() => {
          'use strict';
          const spaces = [globalThis.browser, globalThis.chrome]
            .filter((space, index, all) => space && typeof space === 'object' && all.indexOf(space) === index);
          if (!spaces.length) return;
          const pins = [];
          const event = () => {
            const listeners = new Set();
            return {
              addListener: listener => { listeners.add(listener); },
              removeListener: listener => { listeners.delete(listener); },
              hasListener: listener => listeners.has(listener),
              hasListeners: () => listeners.size > 0,
            };
          };
          const answer = (value, callback) => {
            if (typeof callback !== 'function') return Promise.resolve(value);
            setTimeout(() => callback(value), 0);
          };
          const defineMissing = (target, name, value) => {
            if (!target || target[name] !== undefined) return false;
            try {
              Object.defineProperty(target, name, { value, configurable: true, enumerable: true });
              return true;
            } catch (_) {
              return false;
            }
          };
          let counter = 0;
          const notifications = {
            TemplateType: { BASIC: 'basic', IMAGE: 'image', LIST: 'list', PROGRESS: 'progress' },
            PermissionLevel: { GRANTED: 'granted', DENIED: 'denied' },
            create(id, options, callback) {
              if (typeof id !== 'string') { callback = options; id = ''; }
              return answer(id || 'pcode-notification-' + (++counter), callback);
            },
            update(id, options, callback) { return answer(false, callback); },
            clear(id, options, callback) {
              if (typeof options === 'function') { callback = options; }
              return answer(false, callback);
            },
            getAll(callback) { return answer({}, callback); },
            getPermissionLevel(callback) { return answer('denied', callback); },
            onClicked: event(), onClosed: event(), onButtonClicked: event(),
            onPermissionLevelChanged: event(), onShowSettings: event(),
          };
          const managedStorage = {
            get(keys, callback) {
              if (typeof keys === 'function') { callback = keys; keys = null; }
              const defaults = keys && typeof keys === 'object' && !Array.isArray(keys) ? Object.assign({}, keys) : {};
              return answer(defaults, callback);
            },
            getBytesInUse(keys, callback) {
              if (typeof keys === 'function') { callback = keys; }
              return answer(0, callback);
            },
            getKeys(callback) { return answer([], callback); },
            onChanged: event(),
          };
          const executionWorld = { ISOLATED: 'ISOLATED', MAIN: 'MAIN' };
        \(labCompatibility)
          const webNavEvents = {
            onCreatedNavigationTarget: event(),
            onHistoryStateUpdated: event(),
            onReferenceFragmentUpdated: event(),
            onTabReplaced: event(),
          };
          const permSym = Symbol.for('pcode.compat.permissions');
          const hasStringPermissions = details => {
            try {
              if (!details || typeof details !== 'object' || !Array.isArray(details.permissions)) return false;
              const arr = details.permissions;
              if (!arr.length) return false;
              for (let i = 0; i < arr.length; i++) {
                if (!(i in arr) || typeof arr[i] !== 'string') return false;
              }
              return true;
            } catch (_) {
              return false;
            }
          };
          const isUnsupportedPermError = err => {
            const msg = err && typeof err.message === 'string' ? err.message : String(err || '');
            return /is not a valid permission/i.test(msg);
          };
          const wrapPermissions = (space, perms) => {
            if (!perms || typeof perms !== 'object') return;
            pins.push(perms);
            if (perms[permSym]) return;
            for (const method of ['contains', 'request', 'remove']) {
              const orig = perms[method];
              if (typeof orig !== 'function') continue;
              const wrapped = function(...args) {
                const receiver = (this == null || this === globalThis) ? perms : this;
                const validCbArg = args.length < 2 || args[1] === undefined || typeof args[1] === 'function';
                const callArgs = args.slice();
                if (typeof args[1] === 'function') {
                  const userCb = args[1];
                  callArgs[1] = function(val) {
                    if (val === undefined && hasStringPermissions(args[0])) {
                      const lastErr = space.runtime && space.runtime.lastError;
                      if (lastErr && isUnsupportedPermError(lastErr)) {
                        setTimeout(() => userCb(false), 0);
                        return;
                      }
                    }
                    return userCb.apply(this, arguments);
                  };
                }
                try {
                  const res = orig.apply(receiver, callArgs);
                  if (res && typeof res.then === 'function') {
                    return res.catch(err => (
                      validCbArg && hasStringPermissions(args[0]) && isUnsupportedPermError(err) ? false : Promise.reject(err)
                    ));
                  }
                  return res;
                } catch (err) {
                  if (validCbArg && hasStringPermissions(args[0]) && isUnsupportedPermError(err)) {
                    return answer(false, typeof args[1] === 'function' ? args[1] : undefined);
                  }
                  throw err;
                }
              };
              try {
                Object.defineProperty(perms, method, {
                  value: wrapped, configurable: true, enumerable: true, writable: true,
                });
              } catch (_) {
                try { perms[method] = wrapped; } catch (_) {}
              }
            }
            try {
              Object.defineProperty(perms, permSym, { value: true, configurable: true });
            } catch (_) {}
          };
          for (const space of spaces) {
            pins.push(space);
        \(notificationsLine)    if (space.webNavigation && typeof space.webNavigation === 'object') {
              pins.push(space.webNavigation);
              for (const [name, ev] of Object.entries(webNavEvents)) {
                defineMissing(space.webNavigation, name, ev);
              }
            }
            if (space.scripting && typeof space.scripting === 'object') {
              pins.push(space.scripting);
              defineMissing(space.scripting, 'ExecutionWorld', executionWorld);
            }
            if (space.storage && typeof space.storage === 'object') {
              pins.push(space.storage);
              defineMissing(space.storage, 'managed', managedStorage);
            }
            if (space.permissions && typeof space.permissions === 'object') {
              wrapPermissions(space, space.permissions);
            }
          }
          // Keep strong references to patched WebKit namespace wrappers so GC does not drop
          // them and recreate fresh wrappers without our added properties.
          try {
            Object.defineProperty(globalThis, Symbol.for('pcode.compat.pins'), { value: pins, configurable: true });
          } catch (_) {}
          // WebKit's WKWebExtensionContext.errors only records the first argument of
          // console.error(...), hiding the Error passed by frameworks like Angular's
          // ErrorHandler (`console.error("Unhandled error in angular", err)`). Fold only
          // Error/DOMException metadata (first extension frame, name, message) onto the
          // first string argument so browser-extensions.log stays actionable without
          // serializing plain objects.
          try {
            const sym = Symbol.for('pcode.compat.consoleError');
            if (typeof console === 'object' && console && typeof console.error === 'function' && !console.error[sym]) {
              const origError = console.error;
              const toStr = Object.prototype.toString;
              const isErrorLike = val => {
                if (val instanceof Error) return true;
                if (typeof DOMException === 'function' && val instanceof DOMException) return true;
                const tag = toStr.call(val);
                if (tag === '[object Error]' || tag === '[object DOMException]') return true;
                return typeof val.name === 'string' && typeof val.message === 'string' && typeof val.stack === 'string';
              };
              const unwrapError = (val, depth = 0, seen) => {
                if (!val || typeof val !== 'object' || depth > 3) return null;
                const visited = seen || new Set();
                if (visited.has(val)) return null;
                visited.add(val);
                if (val.rejection) { const inner = unwrapError(val.rejection, depth + 1, visited); if (inner) return inner; }
                if (val.ngOriginalError) { const inner = unwrapError(val.ngOriginalError, depth + 1, visited); if (inner) return inner; }
                if (isErrorLike(val)) return val;
                if (val.cause) return unwrapError(val.cause, depth + 1, visited);
                return null;
              };
              const firstFrame = stack => {
                if (typeof stack !== 'string') return '';
                for (const raw of stack.split('\\n')) {
                  const line = raw.trim();
                  if (!line) continue;
                  const m = line.match(/(?:webkit|safari-web|chrome|moz)-extension:\\/\\/[^\\/]+\\/([^?#\\s)]+)(?:[?#][^\\s)]*)?:(\\d+(?::\\d+)?)/);
                  if (m && m[1] !== '__pcode_compat.js') return '[' + m[1] + ':' + m[2] + '] ';
                }
                return '';
              };
              const wrapped = function(...args) {
                try {
                  if (args.length > 1 && typeof args[0] === 'string') {
                    const details = [];
                    for (let i = 1; i < args.length; i++) {
                      try {
                        const err = unwrapError(args[i]);
                        if (!err) continue;
                        const name = typeof err.name === 'string' ? err.name : '';
                        const msg = typeof err.message === 'string' ? err.message : '';
                        const head = name ? (msg ? name + ': ' + msg : name) : msg;
                        if (head) {
                          const clean = head.replace(/\\s+/g, ' ').trim().replace(/%(?=[sdifoOc])/g, '% ').slice(0, 140);
                          details.push(firstFrame(err.stack) + clean);
                        }
                      } catch (_) {}
                    }
                    if (details.length) {
                      return origError.call(this, args[0] + ': ' + details.join('; '), ...args.slice(1));
                    }
                  }
                } catch (_) {}
                return origError.apply(this, args);
              };
              wrapped[sym] = true;
              console.error = wrapped;
            }
          } catch (_) {}
        })();
        /* /pcode-compat */

        """
    }

    /// Patches `folder` in place if it needs it. Failures are logged and leave the extension
    /// as it was; WebKit then reports whatever the extension does without the shim.
    static func prepare(_ folder: URL) {
        do {
            try patch(folder)
        } catch {
            NSLog("PCodeBrowserExtensionCompat: %@ not patched: %@", folder.lastPathComponent, "\(error)")
        }
    }

    static func patch(_ folder: URL, bitwardenTrial: Bool = false) throws {
        var isDirectory: ObjCBool = false
        let manifestURL = folder.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let rawData = FileManager.default.contents(atPath: manifestURL.path),
              let manifest = try? JSONSerialization.jsonObject(with: stripUTF8BOM(rawData)) as? [String: Any]
        else { return }
        let required = Set(((manifest["permissions"] as? [Any]) ?? []).compactMap { $0 as? String })
        let optional = Set(((manifest["optional_permissions"] as? [Any]) ?? []).compactMap { $0 as? String })
        guard !required.union(optional).isDisjoint(with: shimmedPermissions) else { return }
        let browserSettings = manifest["browser_specific_settings"] as? [String: Any]
        let firefox = browserSettings?["gecko"] as? [String: Any]
        let bitwardenFirefox = bitwardenTrial && manifest["manifest_version"] as? Int == 2
            && firefox?["id"] as? String == "{446900e4-71c2-419f-a6a7-df9c091e268b}"
        let source = shimSource(includeNotifications: required.contains("notifications"), bitwardenFirefox: bitwardenFirefox)
        try source.write(to: folder.appendingPathComponent(shimFile), atomically: true, encoding: .utf8)
        if let background = manifest["background"] as? [String: Any] {
            if let worker = background["service_worker"] as? String {
                let isModule = (background["type"] as? String) == "module"
                let line = isModule ? "import \"/\(shimFile)\";" : "importScripts(\"/\(shimFile)\");"
                try prependStatement(line, to: try resolve(worker, in: folder), isModule: isModule)
            } else if let scripts = background["scripts"] as? [String], let first = scripts.first {
                try prependBlock(source, to: try resolve(first, in: folder))
            } else if let page = background["page"] as? String {
                try insertScriptTag(into: try resolve(page, in: folder))
            }
        }
        // Popups, options pages, and onboarding tabs (e.g. Bitwarden's Angular popup or
        // 1Password's onboarding tab) can touch the same missing APIs during bootstrap.
        let sandboxed = sandboxPagePaths(in: manifest, folder: folder)
        for htmlURL in extensionHTMLFiles(in: folder) where !sandboxed.contains(htmlURL.path) {
            do {
                try insertScriptTagIfScripted(into: htmlURL)
            } catch {
                NSLog("PCodeBrowserExtensionCompat: skipped %@: %@", htmlURL.lastPathComponent, "\(error)")
            }
        }
    }

    private static func stripUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3, data[0] == 0xEF, data[1] == 0xBB, data[2] == 0xBF {
            return data.dropFirst(3)
        }
        return data
    }

    private static func sandboxPagePaths(in manifest: [String: Any], folder: URL) -> Set<String> {
        guard let sandbox = manifest["sandbox"] as? [String: Any],
              let pages = sandbox["pages"] as? [Any] else { return [] }
        return Set(pages.compactMap { ($0 as? String).flatMap { try? resolve($0, in: folder).path } })
    }

    private static func extensionHTMLFiles(in folder: URL) -> [URL] {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var result: [URL] = []
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            guard ext == "html" || ext == "htm" else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(root + "/") else { continue }
            result.append(resolved)
        }
        return result
    }

    /// A path from the manifest, refused if it leaves the extension's folder.
    private static func resolve(_ path: String, in folder: URL) throws -> URL {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let url = folder.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root + "/") else { throw CocoaError(.fileReadInvalidFileName) }
        return url
    }

    /// True if `js` begins with a `"use strict"` / `'use strict'` directive prologue
    /// (allowing leading whitespace and JS comments).
    private static func startsWithUseStrict(_ js: String) -> Bool {
        let pattern = #"^(?:\s|//[^\n]*\n|/\*[\s\S]*?\*/)*["']use strict["']\s*(?:;|\r?\n|$)"#
        return js.range(of: pattern, options: .regularExpression) != nil
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    private static func prependStatement(_ statement: String, to url: URL, isModule: Bool) throws {
        let original = stripLeadingBOM(try String(contentsOf: url, encoding: .utf8))
        guard !original.hasPrefix(scriptMarker) else { return }
        let strictPrefix = (!isModule && startsWithUseStrict(original)) ? "\"use strict\"; " : ""
        let line = "\(scriptMarker) \(strictPrefix)\(statement)\n"
        try (line + original).write(to: url, atomically: true, encoding: .utf8)
    }

    /// Prepends an inline shim block, replacing an earlier version if one is already present.
    private static func prependBlock(_ block: String, to url: URL) throws {
        let original = stripLeadingBOM(try String(contentsOf: url, encoding: .utf8))
        let body: Substring
        if original.hasPrefix(scriptMarker) {
            guard let end = original.range(of: scriptEndMarker) else { return }
            var rest = original[end.upperBound...]
            while rest.first == "\n" { rest = rest.dropFirst() }
            body = rest
        } else {
            body = original[...]
        }
        let bodyStr = String(body)
        var effectiveBlock = block
        if startsWithUseStrict(bodyStr), effectiveBlock.hasPrefix(scriptMarker) {
            let afterMarker = effectiveBlock.dropFirst(scriptMarker.count)
            effectiveBlock = "\(scriptMarker) \"use strict\";\(afterMarker)"
        }
        let updated = effectiveBlock + bodyStr
        guard updated != original else { return }
        try updated.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func insertScriptTagIfScripted(into url: URL) throws {
        let original = try String(contentsOf: url, encoding: .utf8)
        guard !original.contains(pageMarker),
              original.range(of: "<script\\b", options: [.regularExpression, .caseInsensitive]) != nil
        else { return }
        try writeWithScriptTag(original, to: url)
    }

    private static func insertScriptTag(into url: URL) throws {
        let original = try String(contentsOf: url, encoding: .utf8)
        guard !original.contains(pageMarker) else { return }
        try writeWithScriptTag(original, to: url)
    }

    private static func writeWithScriptTag(_ original: String, to url: URL) throws {
        let tag = "\(pageMarker)<script src=\"/\(shimFile)\"></script>"
        var patched = original
        let comments = commentRanges(in: original)
        if let head = firstUncommentedMatch(#"<head(?:\s[^>]*)?>"#, in: original, comments: comments) {
            patched.insert(contentsOf: tag, at: head.upperBound)
        } else if let html = firstUncommentedMatch(#"<html(?:\s[^>]*)?>"#, in: original, comments: comments) {
            patched.insert(contentsOf: tag, at: html.upperBound)
        } else if let doctype = firstUncommentedMatch(#"<!doctype\b[^>]*>"#, in: original, comments: comments) {
            patched.insert(contentsOf: tag, at: doctype.upperBound)
        } else {
            patched = tag + original
        }
        try patched.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func commentRanges(in html: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: #"<!--[\s\S]*?-->"#) else { return [] }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.matches(in: html, range: nsRange).compactMap { Range($0.range, in: html) }
    }

    private static func firstUncommentedMatch(
        _ pattern: String, in html: String, comments: [Range<String.Index>]
    ) -> Range<String.Index>? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, range: nsRange) {
            guard let range = Range(match.range, in: html) else { continue }
            if !comments.contains(where: { $0.lowerBound <= range.lowerBound && range.lowerBound < $0.upperBound }) {
                return range
            }
        }
        return nil
    }
}
