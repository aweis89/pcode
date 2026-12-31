import AppKit

/// Files the user downloads in the live browser. Chrome puts them wherever the agent's side last
/// told it to, under a number for a name; the host says when one is done, and this puts it in Downloads.
enum LiveBrowserDownloads {
    static var folder: URL {
        // For tests, so they leave the user's alone.
        ProcessInfo.processInfo.environment["PCODE_LIVE_BROWSER_DOWNLOADS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    /// Copied, not moved: the agent's side may still be looking at it.
    static func save(_ file: URL, as name: String, in folder: URL) throws -> URL {
        let files = FileManager.default
        // Chrome put it there itself.
        if file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL { return file }
        let name = Self.name(name)
        var place = folder.appendingPathComponent(name)
        var number = 0
        while files.fileExists(atPath: place.path) {
            number += 1
            let (stem, ending) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
            place = folder.appendingPathComponent("\(stem) (\(number))" + (ending.isEmpty ? "" : ".\(ending)"))
        }
        try files.copyItem(at: file, to: place)
        // Chrome marks what it downloads, so macOS checks it before it is opened. Make sure.
        var marked = place
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        do { try marked.setResourceValues(values) } catch {
            try? files.removeItem(at: place)
            throw error
        }
        return place
    }

    /// A site picks the name, so only a plain visible one is taken.
    static func name(_ suggested: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        var name = suggested.components(separatedBy: unsafe).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        while name.utf8.count > 200 { name.removeFirst() }  // From the front: the end says what kind of file it is.
        return name.isEmpty ? "download" : name
    }
}
