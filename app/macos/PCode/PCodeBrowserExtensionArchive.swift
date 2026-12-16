import Foundation

/// Unpacks ZIP, Firefox XPI or CRX into a folder at install time. An XPI is a ZIP;
/// like CRX, importing it does not authenticate the publisher's signature.
///
/// WebKit can read a ZIP in place, but `PCodeBrowserExtensionCompat` only patches folders, so an
/// archive is unpacked once on install and the folder is what lands in the managed directory.
/// A `.crx` is a Chrome header (`Cr24`, version 2 or 3) in front of an ordinary ZIP; the header
/// is stripped first. Before anything is extracted, the ZIP's central directory is read and the
/// whole archive is refused if any entry is absolute, climbs out with `..`, or is a symlink, so
/// nothing can land outside the folder. A ZIP whose `manifest.json` sits inside one top-level
/// folder (the usual "zip the folder" result) is hoisted to that folder.
enum PCodeBrowserExtensionArchive {
    enum Failure: LocalizedError, Equatable {
        case notCRX
        case unsupportedCRXVersion(UInt32)
        case truncated
        case notZIP
        case unsafeEntry(String)
        case noManifest
        case extractFailed(String)

        var errorDescription: String? {
            switch self {
            case .notCRX: "Not a Chrome extension package (.crx)."
            case .unsupportedCRXVersion(let version): "Unsupported .crx version \(version)."
            case .truncated: "The extension archive is truncated or damaged."
            case .notZIP: "Not a ZIP archive."
            case .unsafeEntry(let name): "The archive has an unsafe entry: \(name)"
            case .noManifest: "The archive has no manifest.json at its top level."
            case .extractFailed(let message): "Couldn't unpack the archive: \(message)"
            }
        }
    }

    struct Entry: Equatable {
        let name: String
        let isSymlink: Bool
    }

    static func isArchive(_ url: URL) -> Bool {
        ["zip", "xpi", "crx"].contains(url.pathExtension.lowercased())
    }

    /// The ZIP inside a `.crx`. A file that is already a plain ZIP is returned unchanged, since
    /// some tools hand out renamed ZIPs as `.crx`.
    static func zipPayload(ofCRX data: Data) throws -> Data {
        let bytes = [UInt8](data)
        if bytes.starts(with: zipLocalHeader) { return data }
        guard bytes.starts(with: Array("Cr24".utf8)) else { throw Failure.notCRX }
        guard let version = uint32(bytes, 4) else { throw Failure.truncated }
        let offset: Int
        switch version {
        case 2:
            guard let keyLength = uint32(bytes, 8), let signatureLength = uint32(bytes, 12) else { throw Failure.truncated }
            offset = 16 + Int(keyLength) + Int(signatureLength)
        case 3:
            guard let headerLength = uint32(bytes, 8) else { throw Failure.truncated }
            offset = 12 + Int(headerLength)
        default:
            throw Failure.unsupportedCRXVersion(version)
        }
        guard offset < bytes.count else { throw Failure.truncated }
        return Data(bytes[offset...])
    }

    /// Every entry in the ZIP's central directory (ZIP64 included).
    static func entries(inZIP data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.starts(with: zipLocalHeader) else { throw Failure.notZIP }
        // The end-of-central-directory record is 22 bytes plus a comment of up to 64 KiB.
        guard bytes.count >= 22 else { throw Failure.truncated }
        let lowest = max(0, bytes.count - 22 - 0xFFFF)
        guard let end = stride(from: bytes.count - 22, through: lowest, by: -1)
            .first(where: { uint32(bytes, $0) == 0x0605_4B50 }) else { throw Failure.truncated }
        guard var count = uint16(bytes, end + 10).map(UInt64.init),
              var offset = uint32(bytes, end + 16).map(UInt64.init) else { throw Failure.truncated }
        if count == 0xFFFF || offset == 0xFFFF_FFFF {
            // ZIP64: the locator sits just before the classic record and points at the real one.
            guard end >= 20, uint32(bytes, end - 20) == 0x0706_4B50,
                  let record = uint64(bytes, end - 12).flatMap(Int.init(exactly:)),
                  record >= 0, record <= bytes.count - 56,
                  uint32(bytes, record) == 0x0606_4B50,
                  let count64 = uint64(bytes, record + 32), let offset64 = uint64(bytes, record + 48)
            else { throw Failure.truncated }
            count = count64
            offset = offset64
        }
        guard var cursor = Int(exactly: offset), cursor <= bytes.count, count <= UInt64(bytes.count / 46)
        else { throw Failure.truncated }
        var result: [Entry] = []
        for _ in 0..<count {
            guard uint32(bytes, cursor) == 0x0201_4B50,
                  let madeBy = uint16(bytes, cursor + 4),
                  let nameLength = uint16(bytes, cursor + 28).map(Int.init),
                  let extraLength = uint16(bytes, cursor + 30).map(Int.init),
                  let commentLength = uint16(bytes, cursor + 32).map(Int.init),
                  let attributes = uint32(bytes, cursor + 38),
                  nameLength <= bytes.count - 46 - cursor
            else { throw Failure.truncated }
            let name = String(decoding: bytes[(cursor + 46)..<(cursor + 46 + nameLength)], as: UTF8.self)
            // Unix-made entries keep their mode in the high half of the external attributes.
            let isSymlink = madeBy >> 8 == 3 && (attributes >> 16) & 0o170000 == 0o120000
            result.append(Entry(name: name, isSymlink: isSymlink))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        return result
    }

    /// Whether extracting `name` stays inside the destination folder.
    static func isSafe(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.hasPrefix("\\"), !name.contains("\0") else { return false }
        let parts = name.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        if parts.first?.contains(":") == true { return false }
        return !parts.contains("..")
    }

    /// Extracts `archive` (`.zip`, `.xpi` or `.crx`) under `work`, which the caller owns and removes,
    /// and returns the folder holding `manifest.json`.
    static func unpack(_ archive: URL, in work: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        // Read once, unmapped, and extract that same copy: the bytes checked below are the
        // bytes `ditto` sees, even if the original changes meanwhile.
        var data = try Data(contentsOf: archive)
        if archive.pathExtension.lowercased() == "crx" { data = try zipPayload(ofCRX: data) }
        return try unpackZIP(data, in: work)
    }

    /// Catalog installs pass the exact bytes whose SHA-256 was checked, without reopening a file.
    static func unpackZIP(_ data: Data, in work: URL) throws -> URL {
        let fileManager = FileManager.default
        let zip = work.appendingPathComponent("payload.zip")
        try data.write(to: zip)
        for entry in try entries(inZIP: data) {
            guard isSafe(entry.name), !entry.isSymlink else { throw Failure.unsafeEntry(entry.name) }
        }
        let contents = work.appendingPathComponent("contents", isDirectory: true)
        try fileManager.createDirectory(at: contents, withIntermediateDirectories: false)
        try extract(zip, into: contents)
        do {
            try verifyExtraction(contents: contents, work: work, expected: ["contents", "payload.zip"])
        } catch {
            for item in (try? fileManager.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? [] {
                try? fileManager.removeItem(at: item)
            }
            throw error
        }
        return try manifestRoot(in: contents)
    }

    /// `folder` if it holds `manifest.json`, else its single visible subfolder that does.
    static func manifestRoot(in folder: URL) throws -> URL {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: folder.appendingPathComponent("manifest.json").path) { return folder }
        let children = try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
        guard children.count == 1, let only = children.first,
              (try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              fileManager.fileExists(atPath: only.appendingPathComponent("manifest.json").path)
        else { throw Failure.noManifest }
        return only
    }

    private static let zipLocalHeader: [UInt8] = [0x50, 0x4B, 0x03, 0x04]

    private static func extract(_ zip: URL, into folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, folder.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.extractFailed(text.isEmpty ? "ditto exited with \(process.terminationStatus)" : text)
        }
    }

    /// Belt and braces after the central-directory check, in case `ditto` reads the local
    /// headers differently from the central directory: no extracted item may be a symlink
    /// (an extension never needs one) or resolve outside `contents`, every folder must be
    /// readable so nothing hides, and the scratch `work` folder must hold nothing beyond the
    /// `expected` names (catching a one-level `../` escape). It detects after the fact; the
    /// central-directory check is what keeps entries from being written anywhere else.
    static func verifyExtraction(contents: URL, work: URL, expected: Set<String>) throws {
        let fileManager = FileManager.default
        let stray = try fileManager.contentsOfDirectory(atPath: work.path).filter { !expected.contains($0) }
        if let first = stray.sorted().first { throw Failure.unsafeEntry(first) }
        let root = contents.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        // Fail closed: a folder the enumerator can't open (say, mode 000) would hide its contents.
        var unreadable: URL?
        let enumerator = fileManager.enumerator(at: contents, includingPropertiesForKeys: [.isSymbolicLinkKey]) { url, _ in
            unreadable = url
            return false
        }
        guard let enumerator else { throw Failure.extractFailed("Couldn't read the unpacked files.") }
        while let url = enumerator.nextObject() as? URL {
            if (try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw Failure.unsafeEntry(url.lastPathComponent)
            }
            // Root and child get the same symlink resolution (e.g. /private stripped), so the
            // prefix test compares like with like.
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(prefix) else { throw Failure.unsafeEntry(url.lastPathComponent) }
        }
        if let unreadable { throw Failure.unsafeEntry(unreadable.lastPathComponent) }
    }

    private static func uint16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
        // Overflow-safe: offsets come from untrusted 64-bit fields.
        guard offset >= 0, offset <= bytes.count - 2 else { return nil }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
        // Overflow-safe: offsets come from untrusted 64-bit fields.
        guard offset >= 0, offset <= bytes.count - 4 else { return nil }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    private static func uint64(_ bytes: [UInt8], _ offset: Int) -> UInt64? {
        // Overflow-safe: offsets come from untrusted 64-bit fields.
        guard offset >= 0, offset <= bytes.count - 8 else { return nil }
        return (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
    }
}
