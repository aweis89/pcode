import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Pcode

/// A short gray clip in the shape of a window, made the way recordings are.
enum TestClip {
    static func write(to file: URL, width: CGFloat, height: CGFloat) async throws {
        let display = CGSize(width: 3840, height: 2160)
        let writer = try GUIRecordingWriter(file: file, shot: GUIRecordingShot(
            display: display, scale: 2, windows: [CGRect(x: 60, y: 60, width: width, height: height)]))
        for second in 0..<3 {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(display.width), Int(display.height), kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(60 + second * 60), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            writer.push(buffer)
            for tick in 0..<15 {
                writer.tick(at: Double(second) + Double(tick) / 15)
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        _ = try #require(await writer.finish())
    }
}
