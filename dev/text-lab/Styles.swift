import AppKit
import simd

typealias RGBA = SIMD4<Float>

func rgb(_ hex: UInt32, _ alpha: Float = 1) -> RGBA {
    RGBA(Float(hex >> 16 & 0xFF) / 255, Float(hex >> 8 & 0xFF) / 255, Float(hex & 0xFF) / 255, alpha)
}

// MARK: - Options

/// How a glyph arrives. The order matches the reveal kinds in Shaders.metal.
enum Reveal: Int, CaseIterable, Codable {
    case instant, fade, rise, focus, ink, decode, drop, dust, burn, phosphor, glitch, flap

    var title: String {
        switch self {
        case .instant: "Instant"
        case .fade: "Fade"
        case .rise: "Fade + rise"
        case .focus: "Focus pull"
        case .ink: "Ink bleed"
        case .decode: "Decode"
        case .drop: "Drop + bounce"
        case .dust: "Stardust"
        case .burn: "Burn in"
        case .phosphor: "Phosphor flash"
        case .glitch: "Glitch slices"
        case .flap: "Split-flap"
        }
    }
}

enum RevealUnit: String, CaseIterable, Codable {
    case letter = "Letter", word = "Word", line = "Line"
}

enum CursorShape: String, CaseIterable, Codable {
    case none = "None", beam = "Beam", block = "Block", underline = "Line"
}

enum ParticleKind: String, CaseIterable, Codable {
    case none = "None", railgun = "Railgun", pixie = "Pixie dust", sparks = "Sparks"
    case sonic = "Sonic boom", bubbles = "Bubbles"
}

enum FontChoice: String, CaseIterable, Codable {
    case avenir = "Avenir", system = "SF Pro", rounded = "Rounded", serif = "New York", mono = "JetBrains"
}

// MARK: - Themes

struct Theme {
    let isLight: Bool
    let bg, text, muted, strong, accent, accent2, fill: RGBA
    let keyword, string, number, function: RGBA
}

enum ThemeName: String, CaseIterable, Codable {
    case midnight = "Midnight", carbon = "Carbon", dusk = "Dusk", abyss = "Abyss"
    case phosphor = "Phosphor", amber = "Amber", paper = "Paper", daylight = "Daylight"

    var theme: Theme {
        switch self {
        case .midnight:
            Theme(isLight: false, bg: rgb(0x14161D), text: rgb(0xD5D9E3), muted: rgb(0x788097), strong: rgb(0xFFFFFF),
                  accent: rgb(0x6EA8FE), accent2: rgb(0xB59CFF), fill: rgb(0x1D212C),
                  keyword: rgb(0xC792EA), string: rgb(0xA5D6A7), number: rgb(0xF7A072), function: rgb(0x7FB8FF))
        case .carbon:
            Theme(isLight: false, bg: rgb(0x0B0B0C), text: rgb(0xD9D4CC), muted: rgb(0x7D766C), strong: rgb(0xFFF6EA),
                  accent: rgb(0xFF6A1F), accent2: rgb(0xFFD58A), fill: rgb(0x171513),
                  keyword: rgb(0xFF9D5C), string: rgb(0xE8C882), number: rgb(0xFF7B6B), function: rgb(0xFFC37A))
        case .dusk:
            Theme(isLight: false, bg: rgb(0x191724), text: rgb(0xE0DEF4), muted: rgb(0x807B9C), strong: rgb(0xFFFFFF),
                  accent: rgb(0xEB6F92), accent2: rgb(0x9CCFD8), fill: rgb(0x232034),
                  keyword: rgb(0xC4A7E7), string: rgb(0xF6C177), number: rgb(0xEBBCBA), function: rgb(0x9CCFD8))
        case .abyss:
            Theme(isLight: false, bg: rgb(0x060A12), text: rgb(0xD3E4EE), muted: rgb(0x5D7687), strong: rgb(0xF2FCFF),
                  accent: rgb(0x2BE3C2), accent2: rgb(0x8B6BFF), fill: rgb(0x0C1522),
                  keyword: rgb(0x9D86FF), string: rgb(0x5FE8B5), number: rgb(0xFFB86B), function: rgb(0x55CFFF))
        case .phosphor:
            Theme(isLight: false, bg: rgb(0x04100A), text: rgb(0x4DF08A), muted: rgb(0x2A9A57), strong: rgb(0xA9FFC6),
                  accent: rgb(0x39FF88), accent2: rgb(0xC8FFDA), fill: rgb(0x07190F),
                  keyword: rgb(0x9DFFBF), string: rgb(0x4DF08A), number: rgb(0x9DFFBF), function: rgb(0xC8FFDA))
        case .amber:
            Theme(isLight: false, bg: rgb(0x120A02), text: rgb(0xFFB347), muted: rgb(0xA86F22), strong: rgb(0xFFDDA3),
                  accent: rgb(0xFF9F1C), accent2: rgb(0xFFE3B0), fill: rgb(0x1D1205),
                  keyword: rgb(0xFFD27F), string: rgb(0xFFB347), number: rgb(0xFFD27F), function: rgb(0xFFE3B0))
        case .paper:
            Theme(isLight: true, bg: rgb(0xF4EEE1), text: rgb(0x2B2722), muted: rgb(0x8A8072), strong: rgb(0x120F0C),
                  accent: rgb(0x9C3B2E), accent2: rgb(0x2F5D7C), fill: rgb(0xE9E1CF),
                  keyword: rgb(0x9C3B2E), string: rgb(0x4E6B2F), number: rgb(0x9A6412), function: rgb(0x2F5D7C))
        case .daylight:
            Theme(isLight: true, bg: rgb(0xFBFBFD), text: rgb(0x2A2D34), muted: rgb(0x858B98), strong: rgb(0x0B0D12),
                  accent: rgb(0x2F6BFF), accent2: rgb(0xB23CE0), fill: rgb(0xF0F1F5),
                  keyword: rgb(0xA0339E), string: rgb(0x2E7D4F), number: rgb(0xB35A00), function: rgb(0x2F6BFF))
        }
    }
}

// MARK: - Style

/// Every knob in the lab. A preset is one of these; the panel edits a copy.
struct LabStyle: Codable, Equatable {
    var theme: ThemeName = .midnight
    var font: FontChoice = .avenir
    var fontSize: Double = 17

    var reveal: Reveal = .fade
    var unit: RevealUnit = .letter
    /// Characters per second.
    var speed: Double = 110
    var duration: Double = 0.35
    var travel: Double = 6
    var blur: Double = 5

    var cursor: CursorShape = .none
    /// 0 = the cursor jumps, 1 = long smear.
    var trail: Double = 0.5
    var particles: ParticleKind = .none
    var particleAmount: Double = 0.5

    var smoothScroll = true
    var smoothReflow = true
    var wave: Double = 0

    var heat: Double = 0
    /// Seconds for fresh text to cool.
    var cooling: Double = 0.6
    var glow: Double = 0
    var aurora: Double = 0
    var backdrop: Double = 0

    var bloom: Double = 0.7
    var scanlines: Double = 0
    var curvature: Double = 0
    var chroma: Double = 0
    var grain: Double = 0
    var vignette: Double = 0

    var repel: Double = 0
    var lens: Double = 0
    var spotlight = false
    var clickRipple = true
}

/// What it would take to ship a preset in Pcode.app.
enum Effort: String {
    case shipping = "Shipping now"
    case today = "Fits today's renderer"
    case gpu = "Needs GPU glyphs"
}

struct Preset: Identifiable {
    let name: String
    let blurb: String
    let effort: Effort
    let style: LabStyle
    var id: String { name }

    init(_ name: String, _ blurb: String, _ effort: Effort, _ edit: (inout LabStyle) -> Void) {
        var style = LabStyle()
        edit(&style)
        self.name = name
        self.blurb = blurb
        self.effort = effort
        self.style = style
    }

    static let all: [Preset] = [
        Preset("Today", "Close to the soft fade Pcode ships now, for comparison", .shipping) {
            $0.duration = 0.18
            $0.smoothScroll = false
            $0.smoothReflow = false
            $0.clickRipple = false
        },
        Preset("Clean Smooth", "Words float up and settle. Nothing calls attention to itself", .today) {
            $0.reveal = .rise
            $0.unit = .word
            $0.duration = 0.5
            $0.travel = 5
            $0.font = .system
        },
        Preset("Blue Edge", "Whole words appear at once; the newest few are tinted blue", .today) {
            $0.reveal = .instant
            $0.unit = .word
            $0.heat = 0.45
            $0.cooling = 0.5
            $0.bloom = 0
        },
        Preset("Neovide", "Springy smear cursor, railgun particles, hot-off-the-press text", .gpu) {
            $0.font = .mono
            $0.fontSize = 15
            $0.reveal = .instant
            $0.cursor = .block
            $0.trail = 0.7
            $0.particles = .railgun
            $0.particleAmount = 0.6
            $0.heat = 0.55
            $0.cooling = 0.35
            $0.theme = .dusk
            $0.speed = 70
        },
        Preset("Focus Pull", "Each word racks into focus like a camera lens", .today) {
            $0.reveal = .focus
            $0.unit = .word
            $0.duration = 0.7
            $0.blur = 9
            $0.travel = 2
            $0.speed = 90
        },
        Preset("Ink on Paper", "Letters soak into the page and dry", .gpu) {
            $0.theme = .paper
            $0.font = .serif
            $0.fontSize = 19
            $0.reveal = .ink
            $0.duration = 0.95
            $0.blur = 5
            $0.grain = 0.6
            $0.vignette = 0.25
            $0.speed = 60
            $0.bloom = 0
        },
        Preset("Decoder", "Text resolves out of scrambled cipher", .gpu) {
            $0.theme = .abyss
            $0.font = .mono
            $0.fontSize = 15
            $0.reveal = .decode
            $0.duration = 0.55
            $0.heat = 0.6
            $0.cooling = 0.4
            $0.cursor = .underline
            $0.trail = 0.3
            $0.speed = 130
        },
        Preset("Phosphor", "A warm CRT: flash, decay, scanlines, curved glass", .gpu) {
            $0.theme = .phosphor
            $0.font = .mono
            $0.fontSize = 15
            $0.reveal = .phosphor
            $0.duration = 0.8
            $0.cursor = .block
            $0.trail = 0
            $0.glow = 0.45
            $0.scanlines = 0.7
            $0.curvature = 0.6
            $0.chroma = 0.25
            $0.vignette = 0.6
            $0.grain = 0.4
            $0.speed = 70
        },
        Preset("Ember", "Letters burn in from a glowing edge and throw sparks", .gpu) {
            $0.theme = .carbon
            $0.reveal = .burn
            $0.duration = 0.7
            $0.travel = 3
            $0.heat = 0.8
            $0.cooling = 0.7
            $0.particles = .sparks
            $0.particleAmount = 0.6
            $0.bloom = 1
            $0.vignette = 0.35
            $0.speed = 65
        },
        Preset("Stardust", "Glittering grains gather into letters", .gpu) {
            $0.theme = .abyss
            $0.font = .rounded
            $0.reveal = .dust
            $0.duration = 1.1
            $0.travel = 9
            $0.particles = .pixie
            $0.particleAmount = 0.5
            $0.bloom = 1
            $0.backdrop = 0.25
            $0.speed = 75
        },
        Preset("Aurora", "Slow light flows through the words. Move the pointer over them", .gpu) {
            $0.theme = .abyss
            $0.font = .rounded
            $0.fontSize = 18
            $0.reveal = .focus
            $0.unit = .word
            $0.duration = 0.9
            $0.blur = 7
            $0.aurora = 0.85
            $0.backdrop = 0.6
            $0.wave = 0.8
            $0.lens = 0.6
            $0.speed = 80
        },
        Preset("Split-flap", "A departures board: every letter flips over", .gpu) {
            $0.theme = .amber
            $0.font = .mono
            $0.fontSize = 15
            $0.reveal = .flap
            $0.duration = 0.45
            $0.glow = 0.12
            $0.speed = 120
        },
        Preset("Gravity", "Letters drop and bounce. Push them around with the pointer", .gpu) {
            $0.theme = .daylight
            $0.font = .rounded
            $0.fontSize = 18
            $0.reveal = .drop
            $0.duration = 0.8
            $0.travel = 9
            $0.repel = 0.9
            $0.speed = 60
        },
        Preset("Signal", "Sliced, colour-split glitches that lock into place", .gpu) {
            $0.theme = .dusk
            $0.reveal = .glitch
            $0.unit = .word
            $0.duration = 0.45
            $0.travel = 8
            $0.chroma = 0.3
            $0.particles = .sonic
            $0.particleAmount = 0.4
            $0.cursor = .beam
            $0.trail = 0.4
        },
    ]
}

// MARK: - Samples

/// What a run of characters is; the engine turns it into a font and colour for the style.
enum Role: UInt8 {
    case body, bold, italic, h1, h2, bullet, inlineCode
    case code, codeKeyword, codeString, codeNumber, codeFunction, codeComment

    var isCodeBlock: Bool { rawValue >= Role.code.rawValue }
}

struct Sample {
    let name: String
    let markdown: String

    static let all: [Sample] = [
        Sample(name: "Agent answer", markdown: """
        # Why the build was slow

        The cache key included a **timestamp**, so every run looked brand new. Nothing was ever reused, \
        and each push paid for a full compile.

        I changed the key to hash `Package.resolved` and the toolchain version instead:

        ```
        func cacheKey(for lock: URL) throws -> String {
            let data = try Data(contentsOf: lock)
            // Same inputs, same key. No clocks.
            return "build-" + SHA256.hash(data: data).hex
        }
        ```

        ## What changed

        - Clean builds take *about the same time* as before.
        - Warm builds dropped from **6m 40s** to **48s**.
        - The old entries expire on their own, so there is nothing to clean up.

        ## Worth knowing

        If you bump the toolchain, the first build after it will be cold again. That is on purpose: \
        mixing compiler versions in one cache is how you get failures that `make clean` fixes and \
        nobody can explain.
        """),
        Sample(name: "Prose", markdown: """
        # The lighthouse

        Nobody had asked the lighthouse to be beautiful. It was built to be *seen*, which is a \
        different thing, and for eighty years it did that one job without complaint.

        Then the ships learned to listen to satellites, and the light went on turning for no one. \
        The keeper stayed. He said the lamp kept better time than any clock he had owned.

        ## Winter

        On the coldest night of the year the sea went **perfectly flat**. The beam swept out over it \
        and, for once, came all the way back.
        """),
        Sample(name: "Code", markdown: """
        ## A critically damped spring

        ```
        struct Spring {
            var value = 0.0, velocity = 0.0

            mutating func step(to target: Double, omega: Double, dt: Double) {
                let offset = value - target
                let a = velocity + omega * offset
                let decay = exp(-omega * dt)
                // Lands on target without overshooting.
                value = target + (offset + a * dt) * decay
                velocity = (velocity - omega * a * dt) * decay
            }
        }

        var cursor = Spring()
        for frame in 0 ..< 120 {
            cursor.step(to: 1.0, omega: 18, dt: 1.0 / 120)
            print("frame", frame, cursor.value)
        }
        ```

        The same few lines drive the cursor, the scrolling and the reflow in this window.
        """),
    ]

    /// Markdown-lite: headings, bullets, bold, italic, inline code and fenced code.
    func parse() -> (text: [UInt16], roles: [Role]) {
        var text: [UInt16] = []
        var roles: [Role] = []
        func add(_ s: some StringProtocol, _ role: Role) {
            let units = Array(s.utf16)
            text += units
            roles += Array(repeating: role, count: units.count)
        }
        var inFence = false
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("```") { inFence.toggle(); continue }
            if inFence {
                Self.highlight(line, add: add)
                add("\n", .code)
                continue
            }
            // Paragraph spacing separates blocks, so blank lines are dropped.
            if line.isEmpty { continue }
            if line.hasPrefix("## ") {
                add(line.dropFirst(3), .h2); add("\n", .h2)
            } else if line.hasPrefix("# ") {
                add(line.dropFirst(2), .h1); add("\n", .h1)
            } else if line.hasPrefix("- ") {
                add("•  ", .bullet)
                Self.inline(line.dropFirst(2), add: add); add("\n", .body)
            } else {
                Self.inline(line[...], add: add); add("\n", .body)
            }
        }
        if text.last == 0x0A { text.removeLast(); roles.removeLast() }
        return (text, roles)
    }

    private static func inline(_ line: Substring, add: (Substring, Role) -> Void) {
        let pattern = #/\*\*(.+?)\*\*|\*(.+?)\*|`(.+?)`/#
        var rest = line
        while let m = rest.firstMatch(of: pattern) {
            add(rest[..<m.range.lowerBound], .body)
            if let b = m.1 { add(b, .bold) } else if let i = m.2 { add(i, .italic) } else if let c = m.3 { add(c, .inlineCode) }
            rest = rest[m.range.upperBound...]
        }
        add(rest, .body)
    }

    private static func highlight(_ line: String, add: (Substring, Role) -> Void) {
        let pattern = #/(\/\/.*)|("[^"]*")|\b(func|let|var|return|try|throws|struct|mutating|for|in)\b|\b(\d[\d.]*)\b|\b([A-Za-z_]\w*)(?=\()/#
        var rest = line[...]
        while let m = rest.firstMatch(of: pattern) {
            add(rest[..<m.range.lowerBound], .code)
            let role: Role = m.1 != nil ? .codeComment : m.2 != nil ? .codeString
                : m.3 != nil ? .codeKeyword : m.4 != nil ? .codeNumber : .codeFunction
            add(rest[m.range], role)
            rest = rest[m.range.upperBound...]
        }
        add(rest, .code)
    }
}
