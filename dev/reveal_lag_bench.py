"""How far Pcode.app's text falls behind the model, by model speed.

    uv run python dev/reveal_lag_bench.py            # the speeds in dev/streaming-lag.md
    uv run python dev/reveal_lag_bench.py 128 400    # any others, in tokens a second

Compiles the app's own `RevealQueue` and `SmoothScrollGlide` with a small driver
that feeds them a scripted stream at 120 frames a second. Layout is simplified:
4 characters a token, 96-character lines, a reader following the bottom. It times
the pacing, not rendering, the network or the provider.
"""

import subprocess
import sys
import tempfile
from pathlib import Path

SOURCE = Path(__file__).parents[1] / "app/macos/Sources/TranscriptStreaming.swift"
SPEEDS = ["60", "80", "110", "128", "170", "200", "255", "330", "800"]

PRELUDE = """\
import Foundation
import QuartzCore
enum CurtainEdge {
    static func featherFraction(rowHeight: CGFloat) -> CGFloat {
        min(0.45, 30.0 / max(1, rowHeight))
    }
}
"""

DRIVER = r"""
let charWidth = 7.5, lineChars = 96, codeLineChars = 40
let lineHeight = 22.0, cardChrome = 48.0, gap = 12.0
let frame = 1.0 / 120

struct Block {
    var chars: Int
    var isCode = false
    /// Hidden until it is finished, as prose is in `rows`.
    var waits = false
}

/// Worst and median seconds from a character arriving to it showing.
func lag(
    _ speed: Double, _ blocks: [Block], burst: Double
) -> (median: Double, worst: Double) {
    let charsPerSecond = speed * 4
    var queue = RevealQueue(), glide = SmoothScrollGlide(lagLimit: RevealQueue.scrollLagLimit)
    var starts: [Int] = [], total = 0
    for block in blocks { starts.append(total); total += block.chars }
    var laidOut = [Int](repeating: 0, count: blocks.count), seen = laidOut
    var updatedAt = [Double](repeating: -9, count: blocks.count)
    var closed = [Bool](repeating: false, count: blocks.count)
    var lags: [Double] = [], time = 0.0, height = 0.0

    func content(_ i: Int) -> Double {
        blocks[i].isCode
            ? cardChrome + Double(laidOut[i] / codeLineChars) * lineHeight
            : (Double(laidOut[i]) / Double(lineChars)).rounded(.up) * lineHeight
    }
    func rowHeight(_ i: Int) -> Double { laidOut[i] == 0 ? 0 : content(i) + gap }
    func isCurtain(_ i: Int) -> Bool { blocks[i].isCode || blocks[i].waits }

    while time < 900, lags.count < total {
        time += frame
        let arrived = min(total, Int((time / burst).rounded(.down) * burst * charsPerSecond))
        for i in blocks.indices where !closed[i] {
            let here = min(blocks[i].chars, arrived - starts[i])
            if here <= 0 { break }
            let done = here == blocks[i].chars
            if blocks[i].waits, !done { continue }
            let interval = max(blocks[i].isCode ? 0.1 : 0.05, Double(laidOut[i]) / 40_000)
            guard done || time - updatedAt[i] >= interval else { continue }
            // Prose holds back its last word, and code its last line.
            let showable = done ? here
                : blocks[i].isCode ? here / codeLineChars * codeLineChars : max(0, here - 5)
            if showable > laidOut[i] {
                let isNew = laidOut[i] == 0
                laidOut[i] = showable
                updatedAt[i] = time
                let extent = isCurtain(i) ? content(i) : Double(showable) * charWidth
                if isNew {
                    queue.enqueue(
                        itemID: "\(i)", style: isCurtain(i) ? .curtain : .inkSweep,
                        targetExtent: extent, isOpen: !done)
                } else {
                    if done { queue.close(itemID: "\(i)") }
                    queue.updateExtent(for: "\(i)", targetExtent: extent)
                }
            }
            if done { queue.close(itemID: "\(i)"); closed[i] = true }
        }
        var tops: [Double] = [], newHeight = 0.0
        for i in blocks.indices { tops.append(newHeight); newHeight += rowHeight(i) }
        if newHeight > height { glide.addOffset(newHeight - height, at: time); height = newHeight }
        glide.step(dt: frame)
        let fold = height - glide.remainingOffset
        _ = queue.step(
            dt: frame, isVisible: { tops[Int($0)!] < fold - 2 },
            maxProgress: { entry in
                let i = Int(entry.itemID)!, visible = max(0, fold - tops[i])
                if visible >= content(i) { return nil }
                return isCurtain(i)
                    ? visible / (1 + CurtainEdge.featherFraction(rowHeight: content(i)))
                    : (visible / lineHeight).rounded(.down) * Double(lineChars) * charWidth
            })
        for i in blocks.indices where seen[i] < laidOut[i] {
            var shown = laidOut[i]
            if let entry = queue.entries.first(where: { $0.itemID == "\(i)" }) {
                if isCurtain(i) {
                    // Half way down the soft edge counts as shown.
                    let feather = CurtainEdge.featherFraction(rowHeight: entry.targetExtent)
                    let edge = entry.progress * (1 + feather) - 15
                    let above = blocks[i].isCode ? cardChrome - 10 : 0
                    let lines = Int(max(0, edge - above) / lineHeight)
                    shown = min(shown, lines * (blocks[i].isCode ? codeLineChars : lineChars))
                } else {
                    shown = min(shown, Int(entry.progress / charWidth))
                }
            }
            while seen[i] < shown {
                seen[i] += 1
                let at = Double(starts[i] + seen[i]) / charsPerSecond
                lags.append(time - (at / burst).rounded(.up) * burst)
            }
        }
    }
    precondition(lags.count == total, "not everything was shown")
    lags.sort()
    return (lags[lags.count / 2], lags[lags.count - 1])
}

let paragraphs = [60, 420, 700, 250, 900, 350, 520, 1500, 300, 640]
let prose = (paragraphs + paragraphs).map { Block(chars: $0) }
let held = prose.map { Block(chars: $0.chars, waits: true) }
func code(_ lines: Int) -> [Block] {
    [Block(chars: 400), Block(chars: lines * codeLineChars, isCode: true), Block(chars: 400)]
}
let columns: [(String, [Block], Double)] = [
    ("prose", prose, 0.03), ("prose, bursty", prose, 0.25), ("code, 300 lines", code(300), 0.03),
    ("prose in rows", held, 0.03),
]
print("| Tokens/s | " + columns.map { "\($0.0): typical / worst" }.joined(separator: " | ") + " |")
print("| --- |" + columns.map { _ in " --- |" }.joined())
for speed in CommandLine.arguments.dropFirst().compactMap(Double.init) {
    let cells = columns.map { _, blocks, burst in
        let result = lag(speed, blocks, burst: burst)
        return String(format: "%.1f / %.1f s", result.median, result.worst)
    }
    print("| \(Int(speed)) | " + cells.joined(separator: " | ") + " |")
}
"""


def main() -> None:
    source = SOURCE.read_text()
    start = source.index("struct RevealQueue {")
    end = source.index("/// Per-frame Markdown block differ")
    with tempfile.TemporaryDirectory() as folder:
        program = Path(folder) / "main.swift"
        program.write_text(PRELUDE + source[start:end] + DRIVER)
        binary = Path(folder) / "bench"
        subprocess.run(["swiftc", "-O", str(program), "-o", str(binary)], check=True)
        subprocess.run([str(binary), *(sys.argv[1:] or SPEEDS)], check=True)


if __name__ == "__main__":
    main()
