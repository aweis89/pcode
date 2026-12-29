import Foundation
import Testing
@testable import Pcode

struct ThemeTests {
    @Test func detectsExplicitColorsInIncludesAndArguments() {
        let files = ["/cfg/config": "config-file = extra", "/cfg/extra": "palette = 1=#abcdef"]
        #expect(AppTheme.userConfig(paths: ["/cfg/config"], read: { files[$0] }).setsColors)
        #expect(AppTheme.userConfig(paths: [], arguments: ["--foreground=#ffffff"]).setsColors)
        #expect(!AppTheme.userConfig(paths: [], arguments: ["--theme=Nord", "-e", "--background=red"]).setsColors)
    }

    @Test func quotesThemePaths() {
        #expect(AppTheme.quoted("A, \"B\"\\C\n") == "\"A, \\\"B\\\"\\\\C\"")
    }
}
