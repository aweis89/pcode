import CryptoKit
import Foundation
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized)
struct PCodeBrowserExtensionPackageTests {
    typealias Package = PCodeBrowserExtensionPackage
    typealias Fixtures = PCodeBrowserExtensionArchiveTests

    @Test func onlyTestedGeneralExtensionsHavePins() {
        let picks = PCodeBrowserExtensionPick.all.filter { $0.package != nil }
        #expect(picks.map(\.name) == ["Dark Reader", "Refined GitHub", "Tranquility Reader", "Vimium"])
        for pick in picks {
            guard let package = pick.package else { continue }
            #expect(pick.status == .tested)
            #expect(pick.archive == "Firefox XPI · \(package.version)")
            #expect(package.url.scheme == "https")
            #expect(package.url.host == "addons.mozilla.org")
            #expect(package.url.lastPathComponent.hasSuffix("-\(package.version).xpi"))
            #expect(package.sha256.count == 64 && package.sha256.allSatisfy(\.isHexDigit))
        }
    }

    private static func response(_ url: URL, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private static func package(_ bytes: Data, version: String = "1.0") -> Package {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return Package(slug: "probe", version: version, file: "1/probe.xpi", sha256: digest)
    }

    @Test func rejectRedirectsHTTPAndErrorPagesEvenWhenBytesMatch() throws {
        let bytes = Data("payload".utf8)
        let package = Self.package(bytes)
        for url in ["http://addons.mozilla.org/firefox/downloads/file/1/probe.xpi", "https://example.org/other.xpi"] {
            #expect(throws: Package.Failure.response) {
                try package.verified(bytes, response: Self.response(URL(string: url)!))
            }
        }
        #expect(throws: Package.Failure.response) {
            try package.verified(bytes, response: Self.response(package.url, status: 302))
        }
    }

    @available(macOS 15.4, *)
    @Test func verifiedUpdatesRequireConsentAndReplaceOnlyTheSelectedProfile() async throws {
        let dir = try Fixtures.makeTemp("catalog")
        defer { try? FileManager.default.removeItem(at: dir) }
        let profile = UUID()
        let prompts = PCodeBrowserExtensionTests.PromptCounter(answer: false)
        let host = PCodeBrowserExtensionTests.makeHost(directory: dir, prompts: prompts)
        let first = try Data(contentsOf: Fixtures.makeExtensionZip(nested: false))
        let second = try Data(contentsOf: Fixtures.makeExtensionZip(nested: true))
        let package = Self.package(first)
        let update = Self.package(second)
        func install(_ pin: Package, bytes: Data) async throws -> String? {
            try await host.install(pin, profileID: profile, window: nil) { url in
                (bytes, Self.response(url))
            }
        }
        await #expect(throws: Package.Failure.digest) { try await install(package, bytes: second) }
        await #expect(throws: Package.Failure.version) { try await install(Self.package(first, version: "2.0"), bytes: first) }
        #expect(prompts.requests.isEmpty)
        #expect(try await install(package, bytes: first) == nil)
        #expect(host.installedURLs(profileID: profile).isEmpty)
        #expect(host.decisions.records.isEmpty)
        prompts.answer = true
        #expect(try await install(package, bytes: first) == package.id)
        let folder = try #require(host.installedURLs(profileID: profile).first)
        let marker = folder.appendingPathComponent("marker")
        try Data().write(to: marker)
        let old = try #require(host.decisions.record(package.id, profileID: profile))
        #expect(old.catalogDigest == package.sha256)
        prompts.answer = false
        await #expect(throws: Package.Failure.digest) { try await install(update, bytes: first) }
        #expect(try await install(update, bytes: second) == nil)
        #expect(host.decisions.record(package.id, profileID: profile) == old)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        prompts.answer = true
        #expect(try await install(update, bytes: second) == package.id)
        #expect(prompts.requests.count == 4)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(host.installedURLs(profileID: profile) == [folder])
        #expect(host.decisions.record(package.id, profileID: profile)?.catalogDigest == update.sha256)
        #expect(host.decisions.records.count == 1)

        // An identically named folder without catalog provenance is not an update target.
        host.decisions.forget(package.id, profileID: profile)
        await #expect(throws: Package.Failure.conflict) { try await install(package, bytes: first) }
        #expect(prompts.requests.count == 4)
        #expect(host.installedURLs(profileID: profile) == [folder])
    }
}
