import Foundation

/// A dev server listening on this Mac.
struct LiveBrowserServer: Identifiable, Equatable, Sendable {
    let port: Int
    let command: String
    let directory: String

    var id: Int { port }
    var url: String { "http://localhost:\(port)" }
    var folder: String { (directory as NSString).lastPathComponent }

    /// This project's first, then the lowest port: where most tools start counting.
    static func ordered(_ servers: [LiveBrowserServer], project: String) -> [LiveBrowserServer] {
        func rank(_ server: LiveBrowserServer) -> (Int, Int) { (server.belongs(to: project) ? 0 : 1, server.port) }
        return servers.sorted { rank($0) < rank($1) }
    }

    func belongs(to project: String) -> Bool { directory == project || directory.hasPrefix(project + "/") }

    /// Every server the user runs from a folder of their own. Daemons and apps run from `/`,
    /// and ports the system hands out are private plumbing.
    static func running() async -> [LiveBrowserServer] {
        await Task.detached(priority: .userInitiated) {
            let listening = parse(lsof(["-nP", "-a", "-u", String(getuid()), "-iTCP", "-sTCP:LISTEN", "-Fpcn"]))
            guard !listening.isEmpty else { return [] }
            let pids = Set(listening.map(\.pid)).map(String.init).joined(separator: ",")
            let folders = Dictionary(
                parse(lsof(["-a", "-d", "cwd", "-p", pids, "-Fpcn"])).map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
            return combine(listening, folders: folders, home: NSHomeDirectory())
        }.value
    }

    struct Entry: Equatable { let pid: Int32, command: String, name: String }

    /// `lsof -F` output: a `p` line opens a process, `c` names it, and each `n` is one file.
    static func parse(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        var pid: Int32 = 0
        var command = ""
        for line in output.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": (pid, command) = (Int32(value) ?? 0, "")
            case "c": command = value
            case "n": entries.append(Entry(pid: pid, command: command, name: value))
            default: break
            }
        }
        return entries
    }

    static func combine(_ listening: [Entry], folders: [Int32: String], home: String) -> [LiveBrowserServer] {
        var found: [Int: LiveBrowserServer] = [:]
        for entry in listening {
            guard let port = entry.name.split(separator: ":").last.flatMap({ Int($0) }), (1024..<49152).contains(port),
                  let folder = folders[entry.pid], folder.hasPrefix(home + "/"), !folder.hasPrefix(home + "/Library/"),
                  found[port] == nil else { continue }
            found[port] = LiveBrowserServer(port: port, command: entry.command, directory: folder)
        }
        return Array(found.values)
    }

    private static func lsof(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Addresses typed into the live browser, newest first. Searches and links are not kept.
enum LiveBrowserRecents {
    static let key = "liveBrowser.recents"
    static let limit = 6

    static func all(_ defaults: UserDefaults = .standard) -> [String] { defaults.stringArray(forKey: key) ?? [] }

    static func add(_ typed: String, url: String, to defaults: UserDefaults = .standard) {
        guard LiveBrowserAddress.url(from: typed) != nil, url != "about:blank" else { return }
        // No query: it can carry tokens.
        let kept = String(url.prefix { $0 != "?" && $0 != "#" })
        defaults.set(Array(([kept] + all(defaults).filter { $0 != kept }).prefix(limit)), forKey: key)
    }
}
