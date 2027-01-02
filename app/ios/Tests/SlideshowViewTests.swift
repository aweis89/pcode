import SwiftUI
import Testing
import UIKit

@testable import PcodeMobile

@MainActor struct SlideshowViewTests {
    private struct Conversation: View {
        let slideshow: Slideshow
        @State private var isOpen = false

        var body: some View {
            Color.white.ignoresSafeArea()
                .task { isOpen = true }
                .fullScreenCover(isPresented: $isOpen) { SlideshowView(slideshow) }
        }
    }

    /// How light the left edge of `window` is halfway down, from 0 to 255.
    private func edge(of window: UIWindow) throws -> Int {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let spot = CGRect(x: 2, y: window.bounds.midY, width: 1, height: 1)
        let picture = try #require(image.cgImage?.cropping(to: spot))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[0])
    }

    /// Neither hidden, which would be black or white, nor left as light as it was.
    @Test func theConversationIsDimmedBehindIt() async throws {
        let gateway = Gateway(phoneKey: { PhoneKey() })
        let file = MediaFile(path: "/gone.png", stamp: UUID().uuidString, missing: "This file is gone.")
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(
            rootView: Conversation(slideshow: Slideshow([], at: .file(file))).environment(gateway))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var light = 255
        for _ in 0..<100 where !(10...40).contains(light) {
            try await Task.sleep(for: .milliseconds(50))
            light = try edge(of: window)
        }
        // Once it has come to rest, and not on its way to black.
        try await Task.sleep(for: .seconds(1))
        light = try edge(of: window)
        #expect((10...40).contains(light), "\(light)")
    }
}
