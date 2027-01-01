import SwiftUI
import Testing

@testable import PcodeMobile

@MainActor
struct TableBlockTests {
    /// In a window, with text that can be selected, as in an answer: drawn off screen, or without
    /// selection, empty text lays out differently.
    private func picture(_ rows: [[String]]) async throws -> UIImage {
        let table = MarkdownBlock.Table(
            headers: ["Capability", "Filter", "Space"], alignments: [.left, .center, .center], rows: rows)
        let host = UIHostingController(rootView: TableBlock(table: table)
            .padding(16)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.white)
            .ignoresSafeArea())
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 392, height: 400)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    @Test func anEmptyCellLeavesItsRowInPlace() async throws {
        /// The first column, which is the same whatever the second has.
        func names(_ cell: String) async throws -> Data {
            let image = try await picture([["Persist", cell, "✓"], ["Remember", "✓", "✓"]])
            let left = try #require(image.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 800)))
            return try #require(UIImage(cgImage: left).pngData())
        }
        let filled = try await names("✓")
        #expect(try await names("✓") == filled)
        #expect(try await names("") == filled)
    }
}
