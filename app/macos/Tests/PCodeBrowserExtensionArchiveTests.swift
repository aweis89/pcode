import Foundation
import Testing
@testable import Ghostty

/// `.zip`, `.xpi` and `.crx` extensions are unpacked into folders on install, so the compat shims can
/// patch them, and nothing in an archive can land outside its folder.
@Suite(.serialized)
@MainActor
struct PCodeBrowserExtensionArchiveTests {
    typealias Archive = PCodeBrowserExtensionArchive

    static func makeTemp(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-ext-archive-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Zips `items` (paths relative to `directory`) with `/usr/bin/zip`, keeping symlinks as links.
    static func zip(_ items: [String], in directory: URL, to output: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-r", "-y", output.path] + items
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    static func writeManifest(in folder: URL, name: String = "Archive Probe") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
        {"manifest_version": 3, "name": "\(name)", "version": "1.0", "permissions": ["storage"]}
        """.write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "console.log('hi')".write(to: folder.appendingPathComponent("background.js"), atomically: true, encoding: .utf8)
    }

    /// A ZIP of one extension: flat (manifest at the top) or nested inside `Probe/`.
    static func makeExtensionZip(nested: Bool) throws -> URL {
        let dir = try makeTemp("src")
        let output = try makeTemp("out").appendingPathComponent("Probe.zip")
        if nested {
            try writeManifest(in: dir.appendingPathComponent("Probe"))
            try zip(["Probe"], in: dir, to: output)
        } else {
            try writeManifest(in: dir)
            try zip(["manifest.json", "background.js"], in: dir, to: output)
        }
        return output
    }

    static func littleEndian(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    static func littleEndian16(_ value: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }

    static func crx3(_ zip: Data, header: [UInt8] = [1, 2, 3, 4, 5]) -> Data {
        Data(Array("Cr24".utf8) + littleEndian(3) + littleEndian(UInt32(header.count)) + header) + zip
    }

    static func crx2(_ zip: Data, key: [UInt8] = [9, 9, 9], signature: [UInt8] = [7, 7]) -> Data {
        Data(Array("Cr24".utf8) + littleEndian(2) + littleEndian(UInt32(key.count))
            + littleEndian(UInt32(signature.count)) + key + signature) + zip
    }

    /// A stored (uncompressed) ZIP built by hand, so it can hold names `zip` would never write.
    /// The CRCs are wrong on purpose: these archives must be refused before extraction.
    /// `localNames` (default: the same as `names`) lets the local headers disagree with the
    /// central directory, the way a crafted archive might.
    static func handmadeZip(_ names: [String], localNames: [String]? = nil) -> Data {
        var local: [UInt8] = []
        var central: [UInt8] = []
        for (index, name) in names.enumerated() {
            let nameBytes = Array(name.utf8)
            let localBytes = Array((localNames?[index] ?? name).utf8)
            let offset = UInt32(local.count)
            local += littleEndian(0x0403_4B50) + littleEndian16(20) + littleEndian16(0) + littleEndian16(0)
                + littleEndian(0) + littleEndian(0) + littleEndian(0) + littleEndian(0)
                + littleEndian16(UInt16(localBytes.count)) + littleEndian16(0) + localBytes
            central += littleEndian(0x0201_4B50) + littleEndian16(0x0314) + littleEndian16(20)
                + littleEndian16(0) + littleEndian16(0) + littleEndian(0) + littleEndian(0)
                + littleEndian(0) + littleEndian(0) + littleEndian16(UInt16(nameBytes.count))
                + littleEndian16(0) + littleEndian16(0) + littleEndian16(0) + littleEndian16(0)
                + littleEndian(0o100644 << 16) + littleEndian(offset) + nameBytes
        }
        let end = littleEndian(0x0605_4B50) + littleEndian16(0) + littleEndian16(0)
            + littleEndian16(UInt16(names.count)) + littleEndian16(UInt16(names.count))
            + littleEndian(UInt32(central.count)) + littleEndian(UInt32(local.count)) + littleEndian16(0)
        return Data(local + central + end)
    }

    // MARK: - CRX header

    @Test func crxHeadersAreStrippedDownToTheZip() throws {
        let zip = try Data(contentsOf: Self.makeExtensionZip(nested: false))
        #expect(try Archive.zipPayload(ofCRX: Self.crx3(zip)) == zip)
        #expect(try Archive.zipPayload(ofCRX: Self.crx2(zip)) == zip)
        #expect(try Archive.zipPayload(ofCRX: zip) == zip, "a renamed plain ZIP is accepted as is")
    }

    @Test func malformedCrxIsRejected() {
        #expect(throws: Archive.Failure.notCRX) { try Archive.zipPayload(ofCRX: Data("nope, not a crx".utf8)) }
        #expect(throws: Archive.Failure.unsupportedCRXVersion(4)) {
            try Archive.zipPayload(ofCRX: Data(Array("Cr24".utf8) + Self.littleEndian(4) + Self.littleEndian(0)))
        }
        #expect(throws: Archive.Failure.truncated) { try Archive.zipPayload(ofCRX: Data("Cr24".utf8)) }
        #expect(throws: Archive.Failure.truncated) {
            try Archive.zipPayload(ofCRX: Data(Array("Cr24".utf8) + Self.littleEndian(3) + Self.littleEndian(1000) + [1, 2]))
        }
    }

    // MARK: - Entries

    @Test func entriesListTheCentralDirectory() throws {
        let zip = try Data(contentsOf: Self.makeExtensionZip(nested: true))
        let names = try Archive.entries(inZIP: zip).map(\.name)
        #expect(Set(names) == ["Probe/", "Probe/manifest.json", "Probe/background.js"])
        #expect(try Archive.entries(inZIP: Self.handmadeZip(["a.txt", "../b"])).map(\.name) == ["a.txt", "../b"])
        #expect(throws: Archive.Failure.notZIP) { try Archive.entries(inZIP: Data("plain text".utf8)) }
    }

    static func littleEndian64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// A classic end record that defers to ZIP64, preceded by a ZIP64 locator.
    static func zip64Tail(recordOffset: UInt64) -> [UInt8] {
        let locator = littleEndian(0x0706_4B50) + littleEndian(0) + littleEndian64(recordOffset) + littleEndian(1)
        let end = littleEndian(0x0605_4B50) + littleEndian16(0) + littleEndian16(0)
            + littleEndian16(0xFFFF) + littleEndian16(0xFFFF) + littleEndian(0xFFFF_FFFF) + littleEndian(0xFFFF_FFFF)
            + littleEndian16(0)
        return locator + end
    }

    @Test func hugeZip64OffsetsAreRefusedNotTrapped() {
        let header: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        // The locator points at an offset near Int.max: adding a field offset must not overflow.
        #expect(throws: Archive.Failure.truncated) {
            try Archive.entries(inZIP: Data(header + Self.zip64Tail(recordOffset: 0x7FFF_FFFF_FFFF_FFF0)))
        }
        // A real ZIP64 record whose central-directory offset is near Int.max.
        let record = Self.littleEndian(0x0606_4B50) + Self.littleEndian64(44) + Self.littleEndian16(45)
            + Self.littleEndian16(45) + Self.littleEndian(0) + Self.littleEndian(0)
            + Self.littleEndian64(1) + Self.littleEndian64(1) + Self.littleEndian64(46)
            + Self.littleEndian64(0x7FFF_FFFF_FFFF_FFF0)
        let bytes = header + record + Self.zip64Tail(recordOffset: UInt64(header.count))
        #expect(throws: Archive.Failure.truncated) { try Archive.entries(inZIP: Data(bytes)) }
    }

    @Test func unsafeNamesAreRecognised() {
        for name in ["manifest.json", "Probe/background.js", "a/b/c..d", "..hidden"] {
            #expect(Archive.isSafe(name), "\(name)")
        }
        for name in ["", "/etc/passwd", "../evil", "a/../../evil", "a\\..\\evil", "\\evil", "C:\\evil", "a\0b"] {
            #expect(!Archive.isSafe(name), "\(name)")
        }
    }

    // MARK: - Unpacking

    @Test func nestedZipIsHoistedToTheFolderWithTheManifest() throws {
        let work = try Self.makeTemp("work")
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try Archive.unpack(Self.makeExtensionZip(nested: true), in: work)
        #expect(root.lastPathComponent == "Probe")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("manifest.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("background.js").path))
    }

    @Test func crxUnpacksItsPayload() throws {
        let work = try Self.makeTemp("work")
        defer { try? FileManager.default.removeItem(at: work) }
        let crx = try Self.makeTemp("crx").appendingPathComponent("Probe.crx")
        try Self.crx3(Data(contentsOf: Self.makeExtensionZip(nested: false))).write(to: crx)
        let root = try Archive.unpack(crx, in: work)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("manifest.json").path))
    }

    @Test func zipSlipIsRefusedBeforeAnythingIsExtracted() throws {
        let parent = try Self.makeTemp("slip")
        defer { try? FileManager.default.removeItem(at: parent) }
        let work = parent.appendingPathComponent("work")
        let archive = parent.appendingPathComponent("evil.zip")
        try Self.handmadeZip(["manifest.json", "../escaped.txt"]).write(to: archive)
        #expect(throws: Archive.Failure.unsafeEntry("../escaped.txt")) { try Archive.unpack(archive, in: work) }
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("escaped.txt").path))
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("contents").path))
    }

    @Test func symlinksAreRefused() throws {
        let dir = try Self.makeTemp("link")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.writeManifest(in: dir)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("etc").path, withDestinationPath: "/etc")
        let archive = try Self.makeTemp("linkzip").appendingPathComponent("link.zip")
        try Self.zip(["manifest.json", "etc"], in: dir, to: archive)
        #expect(throws: Archive.Failure.unsafeEntry("etc")) { try Archive.unpack(archive, in: dir.appendingPathComponent("work")) }
    }

    @Test func extractionCheckRefusesStraysAndSymlinks() throws {
        let work = try Self.makeTemp("verify")
        defer { try? FileManager.default.removeItem(at: work) }
        let contents = work.appendingPathComponent("contents")
        try Self.writeManifest(in: contents.appendingPathComponent("Probe"))
        try Archive.verifyExtraction(contents: contents, work: work, expected: ["contents"])

        let stray = work.appendingPathComponent("escaped.txt")
        try "x".write(to: stray, atomically: true, encoding: .utf8)
        #expect(throws: Archive.Failure.unsafeEntry("escaped.txt")) {
            try Archive.verifyExtraction(contents: contents, work: work, expected: ["contents"])
        }
        try FileManager.default.removeItem(at: stray)

        try FileManager.default.createSymbolicLink(
            atPath: contents.appendingPathComponent("Probe/etc").path, withDestinationPath: "/etc")
        #expect(throws: Archive.Failure.unsafeEntry("etc")) {
            try Archive.verifyExtraction(contents: contents, work: work, expected: ["contents"])
        }
        try FileManager.default.removeItem(at: contents.appendingPathComponent("Probe/etc"))

        // A folder the check can't look into could hide a symlink: refused.
        let locked = contents.appendingPathComponent("Probe/locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: locked.appendingPathComponent("etc").path, withDestinationPath: "/etc")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(throws: Archive.Failure.unsafeEntry("locked")) {
            try Archive.verifyExtraction(contents: contents, work: work, expected: ["contents"])
        }
    }

    @Test func localHeaderThatDisagreesWithTheCentralDirectoryCannotEscape() throws {
        let parent = try Self.makeTemp("mismatch")
        defer { try? FileManager.default.removeItem(at: parent) }
        let work = parent.appendingPathComponent("work")
        let archive = parent.appendingPathComponent("mismatch.zip")
        try Self.handmadeZip(
            ["manifest.json", "a.txt", "b.txt"], localNames: ["manifest.json", "../escaped.txt", "../../escaped2.txt"]
        ).write(to: archive)
        // Whichever header `ditto` trusts, nothing may end up outside `contents`: either it
        // extracts the central names, or the post-extraction check refuses and cleans up.
        _ = try? Archive.unpack(archive, in: work)
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("escaped.txt").path))
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("escaped.txt").path))
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("escaped2.txt").path))
        #expect(!FileManager.default.fileExists(atPath: parent.deletingLastPathComponent().appendingPathComponent("escaped2.txt").path))
    }

    @Test func archiveWithoutAManifestIsRefused() throws {
        let dir = try Self.makeTemp("empty")
        defer { try? FileManager.default.removeItem(at: dir) }
        try "x".write(to: dir.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        let archive = dir.appendingPathComponent("none.zip")
        try Self.zip(["readme.txt"], in: dir, to: archive)
        #expect(throws: Archive.Failure.noManifest) { try Archive.unpack(archive, in: dir.appendingPathComponent("work")) }
    }

    // MARK: - Install

    @Test func installUnpacksArchivesIntoFolders() async throws {
        guard #available(macOS 15.4, *) else { return }
        let root = try Self.makeTemp("root")
        defer { try? FileManager.default.removeItem(at: root) }
        let prompts = PCodeBrowserExtensionTests.PromptCounter(answer: false)
        let host = PCodeBrowserExtensionTests.makeHost(directory: root, prompts: prompts)
        let profile = UUID()
        let zip = try Self.makeExtensionZip(nested: true)
        #expect(try await host.install(from: zip, profileID: profile, window: nil) == nil)
        #expect(host.installedURLs(profileID: profile).isEmpty, "a refused install keeps nothing")

        prompts.answer = true
        let fromZip = try #require(try await host.install(from: zip, profileID: profile, window: nil))
        let crx = try Self.makeTemp("crx").appendingPathComponent("Probe.crx")
        try Self.crx2(Data(contentsOf: zip)).write(to: crx)
        let fromCRX = try #require(try await host.install(from: crx, profileID: profile, window: nil))
        let xpi = zip.deletingPathExtension().appendingPathExtension("XPI")
        try FileManager.default.copyItem(at: zip, to: xpi)
        #expect(Archive.isArchive(xpi))
        let fromXPI = try #require(try await host.install(from: xpi, profileID: profile, window: nil))
        #expect(fromXPI == "Probe 3")
        #expect(fromZip == "Probe")
        #expect(fromCRX == "Probe 2")
        for url in host.installedURLs(profileID: profile) {
            #expect((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, "\(url.lastPathComponent)")
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("manifest.json").path))
        }
        #expect(await host.installed(profileID: profile).map(\.name) == ["Archive Probe", "Archive Probe", "Archive Probe"])

        let broken = try Self.makeTemp("broken").appendingPathComponent("Broken.xpi")
        try Self.handmadeZip(["../evil"]).write(to: broken)
        await #expect(throws: Archive.Failure.self) { try await host.install(from: broken, profileID: profile, window: nil) }
        #expect(host.installedURLs(profileID: profile).count == 3, "a refused archive leaves nothing behind")
    }
}
