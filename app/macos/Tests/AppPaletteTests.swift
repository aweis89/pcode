import AppKit
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct AppPaletteTests {
    private func rgb(_ color: NSColor, dark: Bool) throws -> NSColor {
        var resolved: NSColor?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return try #require(resolved)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ color: NSColor) -> Double {
            func linear(_ v: CGFloat) -> Double {
                v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        let (low, high) = (min(luminance(a), luminance(b)), max(luminance(a), luminance(b)))
        return (high + 0.05) / (low + 0.05)
    }

    @Test(arguments: AppPalette.all) func everyRoleReadsOnBothCanvases(palette: AppPalette) throws {
        let darkCanvas = NSColor(srgbRed: 0.157, green: 0.173, blue: 0.204, alpha: 1)
        let ink = NSColor(srgbRed: 0x19 / 255, green: 0x17 / 255, blue: 0x2B / 255, alpha: 1)
        for role in AppPalette.Role.allCases where role != .runningTrail {
            #expect(contrast(try rgb(palette.color(role), dark: true), darkCanvas) >= 4.5, "\(role) dark")
            #expect(contrast(try rgb(palette.color(role), dark: false), .init(srgbRed: 1, green: 1, blue: 1, alpha: 1)) >= 4.5, "\(role) light")
        }
        #expect(AppPalette.inkOnAccent == 0x19172B)
        #expect(contrast(try rgb(palette.color(.accent), dark: true), ink) >= 4.5, "icons on a filled button")
    }

    /// Running, waiting, done and failed must not share a colour in any palette.
    @Test func statusColorsStayApartAndIDsAreUnique() {
        #expect(Set(AppPalette.all.map(\.id)).count == AppPalette.all.count)
        for palette in AppPalette.all {
            let status = [AppPalette.Role.running, .attention, .success, .error].map { palette.pair($0) }
            #expect(Set(status.map(\.dark)).count == 4, "\(palette.id)")
            #expect(Set(status.map(\.light)).count == 4, "\(palette.id)")
        }
    }

    /// `NSColor` equality is how a cached transcript theme notices a switch.
    @Test func themesOfTwoPalettesAreUnequal() {
        let base = TranscriptTheme.make(background: .black, foreground: .white)
        #expect(base.withAccent(AppPalette.violet.color(.accent)) == base.withAccent(AppPalette.violet.color(.accent)))
        // Violet and Aurora share an accent value; the palette still differs.
        #expect(base.withAccent(AppPalette.violet.color(.accent)) != base.withAccent(AppPalette.aurora.color(.accent)))
    }

    /// The asset colours controls AppKit draws itself, so it has to match the default palette.
    @Test func defaultAccentMatchesTheAssetCatalog() throws {
        struct Catalog: Decodable {
            struct Entry: Decodable {
                struct Value: Decodable { let components: [String: String] }
                let color: Value
                let appearances: [[String: String]]?
            }
            let colors: [Entry]
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../App/Assets.xcassets/AccentColor.colorset/Contents.json")
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file))
        #expect(catalog.colors.count == 2)
        for entry in catalog.colors {
            let accent = try rgb(AppPalette.violet.color(.accent), dark: entry.appearances != nil)
            for (name, value) in [
                ("red", accent.redComponent), ("green", accent.greenComponent), ("blue", accent.blueComponent),
            ] {
                let asset = try #require(entry.color.components[name].flatMap(Double.init))
                #expect(abs(asset - Double(value)) < 0.01, "\(name)")
            }
        }
    }

    @Test func choicePersistsAndResets() {
        let scratch = ScratchDefaults("palette")
        defer { scratch.remove() }
        let typography = Typography(defaults: scratch.defaults, codeFamilyAvailable: true)
        #expect(typography.palette == .violet)
        typography.palette = .ember
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).palette == .ember)
        typography.reset()
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).palette == .violet)
        scratch.defaults.set("no-such-palette", forKey: "PcodeColorPalette")
        #expect(Typography(defaults: scratch.defaults, codeFamilyAvailable: true).palette == .violet)
    }
}
