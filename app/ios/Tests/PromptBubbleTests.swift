import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@Suite(.serialized) @MainActor struct PromptBubbleTests {
    private static let size = CGSize(width: 390, height: 260)

    /// How much of each row of points is the red of the picture, top to bottom.
    private func redRows(of image: UIImage) throws -> [Int] {
        let picture = try #require(image.cgImage)
        let (width, height) = (picture.width, picture.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { y in
            (0..<width).count { x in
                let at = (y * width + x) * 4
                return pixels[at] > 200 && pixels[at + 1] < 90 && pixels[at + 2] < 90
            }
        }
    }

    @Test func picturesAreAboveTheWords() async throws {
        let path = "/Users/a/.local/state/pcode/pastes/paste-0123456789ab.png"
        let png = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).pngData {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }
        let gateway = Gateway(phoneKey: { PhoneKey() })
        gateway.media.fetch = { _, _ in .data(png, total: png.count) }
        let file = MediaFile(path: path, bytes: png.count, stamp: UUID().uuidString, width: 80, height: 80)
        let words = "Instead of having to click file by file, if you want to review everything in order, can we enable a slideshow view?"
        let bubble = PromptBubble(text: "\(words)\n\n\(path)", media: [file])

        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: Self.size)
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(
            rootView: bubble.padding(.horizontal).frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea().environment(gateway))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        var rows: [Int] = []
        for _ in 0..<100 where !rows.contains(where: { $0 > 60 }) {
            try await Task.sleep(for: .milliseconds(50))
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            rows = try redRows(of: image)
        }
        // Only the bubble's padding is over it: the words take three lines.
        let top = try #require(rows.firstIndex { $0 > 60 })
        #expect(top < 20)
    }
}
