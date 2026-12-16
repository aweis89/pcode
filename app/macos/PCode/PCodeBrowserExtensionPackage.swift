import CryptoKit
import Foundation

/// A reviewed Firefox build, never a "latest" URL or a digest fetched from the network.
struct PCodeBrowserExtensionPackage: Sendable {
    let slug: String
    let version: String
    let file: String
    let sha256: String

    var id: String { "catalog-" + slug }
    var url: URL { URL(string: "https://addons.mozilla.org/firefox/downloads/file/" + file)! }

    enum Failure: LocalizedError {
        case response, digest, version, conflict

        var errorDescription: String? {
            switch self {
            case .response: "The tested extension download is unavailable."
            case .digest: "The download doesn’t match the tested extension’s SHA-256. Nothing was installed."
            case .version: "The extension version doesn’t match the catalog. Nothing was installed."
            case .conflict: "The extension folder has changed or belongs to a manual install. Check the profile before trying again."
            }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func download(_ url: URL) async throws -> (Data, URLResponse) {
        guard url.scheme == "https", url.host == "addons.mozilla.org" else { throw Failure.response }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (location, response) = try await session.download(from: url, delegate: NoRedirects())
        defer { try? FileManager.default.removeItem(at: location) }
        guard let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 8 * 1024 * 1024 else { throw Failure.response }
        return (try Data(contentsOf: location), response)
    }

    func verified(_ bytes: Data, response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
            throw Failure.response
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Failure.digest }
        return bytes
    }
}
