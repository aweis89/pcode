import Testing

@testable import PcodeMobile

/// What a session's slideshow goes through, and the order of it.
struct SessionAssetsTests {
    private func answer(_ text: String, _ media: [MediaFile]? = nil, state: String? = "done") -> Row {
        Row(id: text, kind: "answer", text: text, state: state, media: media)
    }

    private func file(_ path: String, stamp: String = "1") -> MediaFile { MediaFile(path: path, stamp: stamp) }

    @Test func everyFileInTheOrderItWasShown() {
        let found = SessionAsset.collect([
            answer("""
                Look:

                ![The menu](/menu.png)

                - In a list ![Listed](/list.png)

                > ![Quoted](/quote.png)

                ```compare
                Before: /old.png | wide
                After: /new.png | narrow
                ```

                ```mermaid
                sequenceDiagram
                  Phone->>Mac: Ask for the file
                  Mac-->>Phone: Send a piece
                ```

                ```swift
                let x = 1
                ```
                """, ["/new.png", "/old.png", "/quote.png", "/list.png", "/menu.png"].map { file($0) }),
            answer("![](/clip.mp4)", [file("/clip.mp4")]),
        ])
        #expect(found.map(\.title) == ["The menu", "Listed", "Quoted", "Before", "After", "Drawing", "clip.mp4"])
    }

    @Test func aFileShownAgainKeepsItsPlaceAndIsAsItIsNow() {
        let found = SessionAsset.collect([
            answer("![](/a.png) ![B](/b.png)", [file("/a.png"), file("/b.png")]),
            answer("![Fixed](/a.png)", [file("/a.png", stamp: "2")]),
        ])
        #expect(found.map(\.title) == ["Fixed", "B"])
        #expect(found.first?.file?.stamp == "2")
    }

    @Test func picturesSentWithAMessageCountToo() {
        let path = "/Users/a/.local/state/pcode/pastes/paste-0123456789ab.png"
        let found = SessionAsset.collect([Row(id: "p", kind: "prompt", text: "Fix this\n\n\(path)", media: [file(path)])])
        #expect(found.map(\.id) == [path])
    }

    @Test func whatCannotBeShownIsLeftOut() {
        let gone = MediaFile(path: "/gone.png", missing: "This file is no longer on your Mac.")
        #expect(SessionAsset.collect([
            answer("![a](/gone.png) ![b](/later.png) ![c](/unknown.png)", [gone, MediaFile(path: "/later.png", pending: true)]),
            answer("![d](/d.png)", [file("/d.png")], state: "running"),
        ]).isEmpty)
    }

    @Test func itOpensAtWhatWasTapped() {
        let assets = SessionAsset.collect([answer("![A](/a.png) ![B](/b.png)", [file("/a.png"), file("/b.png")])])
        // Its stamp can have changed since.
        let slideshow = Slideshow(assets, at: .file(file("/b.png", stamp: "2")))
        #expect(slideshow.start == "/b.png" && slideshow.assets.count == 2)
        let alone = Slideshow(assets, at: .file(file("/c.png")))
        #expect(alone.start == "/c.png" && alone.assets.map(\.id) == ["/c.png"])
        #expect(Slideshow([]) == nil)
    }

    @Test func theDiffBeingReadStaysWhenItsFileIsNoLongerChanged() {
        let files = ["a", "b", "c"].map { Changes.File(id: $0, path: $0, kind: "modified", added: 1, removed: 0) }
        #expect(Changes.File.pages(files, keeping: files[1], at: 1) == files)
        #expect(Changes.File.pages([files[0], files[2]], keeping: files[1], at: 1) == files)
        #expect(Changes.File.pages([], keeping: files[2], at: 2) == [files[2]])
    }
}
