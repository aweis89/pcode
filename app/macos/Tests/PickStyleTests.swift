import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// pcode's optional list `style` and the colors the picker derives from it.
@Suite
struct PickStyleTests {
    private static let black = ThemeRGB(red: 0, green: 0, blue: 0)
    private static let white = ThemeRGB(red: 1, green: 1, blue: 1)

    @Test(arguments: [
        ("#000000", ThemeRGB(red: 0, green: 0, blue: 0)),
        ("#ffffff", ThemeRGB(red: 1, green: 1, blue: 1)),
        ("#FF8000", ThemeRGB(red: 1, green: 128.0 / 255, blue: 0)),
    ])
    func parsesHex(_ text: String, _ expected: ThemeRGB) {
        #expect(ThemeRGB(hex: text) == expected)
    }

    @Test(arguments: ["", "#", "fff000", "#fff", "#ffff000", "#gggggg", " #ffffff", "#ffffff ", "#ff ff0", "#+fffff", "#ＦＦＦＦＦＦ"])
    func rejectsBadHex(_ text: String) {
        #expect(ThemeRGB(hex: text) == nil)
    }

    // MARK: Decoding, through the picker's own list

    /// A list as pcode sends it, with `style` as given (left out when nil).
    private func list(style: String?) throws -> TerminalPicker.Payload {
        let styleField = style.map { #", "style": \#($0)"# } ?? ""
        let json = ##"""
        {"title": "t", "header": "", "empty": "", "query": "", "match": "fuzzy",
         "items": [{"id": "a", "label": "A", "detail": "", "marker": "", "depth": 0, "search": ["a"], "confirm": ""}],
         "actions": []\##(styleField)}
        """##
        return try JSONDecoder().decode(TerminalPicker.Payload.self, from: Data(json.utf8))
    }

    @Test func styleAbsentOrNull() throws {
        #expect(try list(style: nil).style == nil)
        #expect(try list(style: "null").style == nil)
    }

    @Test func styleDecodes() throws {
        let style = try list(style: ##"{"accent": "#ff0000", "selected": "#00ff00", "dim": "#0000ff", "new": "#123456"}"##).style
        #expect(style == PickStyle(
            accent: ThemeRGB(red: 1, green: 0, blue: 0),
            selected: ThemeRGB(red: 0, green: 1, blue: 0),
            dim: ThemeRGB(red: 0, green: 0, blue: 1)))
    }

    @Test(arguments: [#""red""#, "5", "[]", "true", ##"["#ff0000"]"##])
    func styleOfWrongTypeIsEmpty(_ value: String) throws {
        let list = try list(style: value)
        #expect(list.title == "t")
        #expect(list.items.count == 1)
        #expect(list.style == PickStyle())
    }

    @Test func badValuesAreIgnored() throws {
        let style = try list(style: ##"{"accent": 3, "selected": "#zzzzzz", "dim": {"x": 1}}"##).style
        #expect(style == PickStyle())
        let partial = try list(style: ##"{"accent": "red", "dim": "#808080"}"##).style
        #expect(partial?.accent == nil)
        #expect(partial?.dim == ThemeRGB(hex: "#808080"))
        let null = try list(style: ##"{"accent": null, "selected": "#000080"}"##).style
        #expect(null == PickStyle(selected: ThemeRGB(hex: "#000080")))
    }

    // MARK: Colors

    private static let cyan = ThemeRGB(hex: "#56d6e6")!
    private let dark = PickTheme.Base(background: black, foreground: white)
    private let light = PickTheme.Base(background: white, foreground: ThemeRGB(hex: "#202020")!)

    @Test func contrastRatio() {
        #expect(abs(Self.black.contrast(with: Self.white) - 21) < 0.01)
        #expect(Self.white.contrast(with: Self.white) == 1)
    }

    @Test func styleSetsTheSelectedRow() {
        let styled = PickTheme.selection(
            base: dark, style: PickStyle(accent: ThemeRGB(hex: "#ffff00"), selected: ThemeRGB(hex: "#000080")))
        #expect(styled.background == ThemeRGB(hex: "#000080"))
        #expect(styled.text == ThemeRGB(hex: "#ffff00"))
    }

    @Test func noSelectedIsTheTerminalListsReverseCyan() {
        var base = dark
        base.palette = [6: Self.cyan]
        let plain = PickTheme.selection(base: base, style: nil)
        #expect(plain.background == Self.cyan)
        #expect(plain.text == Self.black)
        let accented = PickTheme.selection(base: base, style: PickStyle(accent: ThemeRGB(hex: "#101040")))
        #expect(accented.background == Self.cyan)
        #expect(accented.text == ThemeRGB(hex: "#101040"))
    }

    @Test func selectedTooCloseToThePanelFallsBack() {
        var base = dark
        base.palette = [6: Self.cyan]
        let almostBlack = PickStyle(selected: ThemeRGB(hex: "#050505"))
        #expect(PickTheme.selection(base: base, style: almostBlack).background == Self.cyan)
        #expect(PickTheme.selection(base: dark, style: almostBlack).background == dark.background.mixed(with: dark.foreground, 0.22))
    }

    @Test func faintSelectedTextFallsBack() {
        // Grey on grey: whichever of the background (black) or foreground (white) stands out more.
        let lightGrey = PickTheme.selection(
            base: dark, style: PickStyle(accent: ThemeRGB(hex: "#aaaaaa"), selected: ThemeRGB(hex: "#a0a0a0")))
        #expect(lightGrey.text == Self.black)
        let darkGrey = PickTheme.selection(
            base: dark, style: PickStyle(accent: ThemeRGB(hex: "#303030"), selected: ThemeRGB(hex: "#333333")))
        #expect(darkGrey.text == Self.white)
    }

    @Test func unsetSelectionTintsTheForeground() {
        let selection = PickTheme.selection(base: dark, style: nil)
        #expect(selection.background == dark.background.mixed(with: dark.foreground, 0.22))
        #expect(selection.text == Self.white)
        #expect(selection.text.contrast(with: selection.background) >= PickTheme.minimumContrast)
    }

    @Test func lightBase() {
        let tint = PickTheme.selection(base: light, style: nil)
        #expect(tint.text == light.foreground)
        #expect(tint.text.contrast(with: tint.background) >= PickTheme.minimumContrast)
        var base = light
        base.palette = [6: Self.cyan]
        let cyan = PickTheme.selection(base: base, style: nil)
        #expect(cyan.background == Self.cyan)
        // The panel's white is too faint on cyan: the dark foreground reads instead.
        #expect(cyan.text == light.foreground)
    }

    @Test func dimNeedsContrastWithThePanel() {
        let readable = PickTheme.muted(base: dark, style: PickStyle(dim: ThemeRGB(hex: "#808080")))
        #expect(readable == ThemeRGB(hex: "#808080")!.color)
        let faint = PickTheme.muted(base: dark, style: PickStyle(dim: ThemeRGB(hex: "#202020")))
        #expect(faint == Self.white.color.opacity(PickTheme.mutedOpacity))
        #expect(PickTheme.muted(base: dark, style: nil) == Self.white.color.opacity(PickTheme.mutedOpacity))
    }
}
