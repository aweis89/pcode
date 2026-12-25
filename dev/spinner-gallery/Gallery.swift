import AppKit
import Combine
import SwiftUI

private let slot = CGSize(width: 28, height: 22)
/// The provider logo in the model pill above the editor.
private let pillSlot = CGSize(width: 13, height: 13)

/// The phases a row steps through when clicked; the strings are real status
/// strip phases, so they run through the production classifier.
private let demoPhases = ["Waiting for model", "Thinking", "Running command", "Responding", "Retrying · 429"]
private let stateNames = ActivityState.allCases.map(\.label)

private struct Theme {
    let isLight: Bool

    var window: Color {
        isLight ? Color(.sRGB, red: 0.96, green: 0.965, blue: 0.975) : Color(.sRGB, red: 0.085, green: 0.09, blue: 0.11)
    }
    var card: Color {
        isLight ? Color(.sRGB, red: 1.0, green: 1.0, blue: 1.0) : Color(.sRGB, red: 0.115, green: 0.125, blue: 0.155)
    }
    var shelf: Color {
        isLight ? Color(.sRGB, red: 0.915, green: 0.92, blue: 0.935) : Color(.sRGB, red: 0.155, green: 0.165, blue: 0.20)
    }
    var text: Color { isLight ? .black : .white }
}

private struct SpinnerCell: View {
    let option: SpinnerOption
    let phase: String
    let palette: SpinPalette
    let isLight: Bool
    let zoom: CGFloat
    var size = slot

    var body: some View {
        let (c1, c2) = option.colors(palette, isLight: isLight)
        Group {
            switch option.kind {
            case .shipped:
                MorphSpinner(phase: phase, primary: c1.color(), secondary: c2.color(), isLight: isLight)
            case let .custom(draw):
                CanvasMorphSpinner(
                    draw: draw,
                    phase: phase,
                    primary: c1.color(),
                    secondary: c2.color(),
                    isLight: isLight
                )
            }
        }
        .frame(width: size.width * zoom, height: size.height * zoom)
    }
}

private struct OptionRow: View {
    let option: SpinnerOption
    let palette: SpinPalette
    let theme: Theme
    @Binding var step: Int

    private var phase: String { demoPhases[step % demoPhases.count] }
    private var attention: Bool { ActivityState.isAttention(phase) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.name)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(theme.text.opacity(0.92))
                    Text(option.blurb)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.text.opacity(0.55))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 4) {
                    strip
                    if let pill = option.pill { modelPill(pill) }
                }
            }
            .frame(height: 50, alignment: .top)

            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 4) {
                    SpinnerCell(option: option, phase: phase, palette: palette, isLight: theme.isLight, zoom: 4)
                        .background(RoundedRectangle(cornerRadius: 10).fill(theme.shelf))
                    Text(attention ? "RETRYING" : ActivityState.classify(phase).label.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(attention ? Color.orange : theme.text.opacity(0.62))
                }
                Spacer(minLength: 0)
                ForEach(0..<4, id: \.self) { k in
                    VStack(spacing: 4) {
                        SpinnerCell(option: option, phase: demoPhases[k], palette: palette, isLight: theme.isLight, zoom: 2.5)
                            .background(RoundedRectangle(cornerRadius: 7).fill(theme.shelf.opacity(0.6)))
                        Text(option.forms[k])
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(theme.text.opacity(0.5))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(width: slot.width * 2.5)
                    .padding(.top, 14)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 462)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.card))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { step = (step + 1) % demoPhases.count }
        .help("Click to morph \(option.name) to its next state")
    }

    /// The spinner at its real 28x22pt size, in a mock-up of the status strip.
    private var strip: some View {
        HStack(spacing: 5) {
            SpinnerCell(option: option, phase: phase, palette: palette, isLight: theme.isLight, zoom: 1)
            Text(phase)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(attention ? Color.orange : theme.text.opacity(0.84))
                .lineLimit(1)
            Spacer(minLength: 6)
            Text("0:04")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(theme.text.opacity(0.45))
        }
        .padding(.horizontal, 8)
        .frame(width: 196, height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(theme.shelf))
    }

    /// The logo at its real 13pt size, in a mock-up of the model pill above the editor.
    private func modelPill(_ name: String) -> some View {
        HStack(spacing: 5) {
            SpinnerCell(
                option: option, phase: phase, palette: palette, isLight: theme.isLight, zoom: 1, size: pillSlot)
            Text(name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.text.opacity(0.7))
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
    }
}

struct GalleryView: View {
    @State private var steps = [Int](repeating: 0, count: spinnerOptions.count)
    @State private var isLight = false
    @State private var palette = SpinPalette.cyanViolet
    @State private var autoCycle = true

    private let ticker = Timer.publish(every: 2.6, on: .main, in: .common).autoconnect()

    var body: some View {
        let theme = Theme(isLight: isLight)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Activity indicators")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(theme.text.opacity(0.94))
                Text("click a card to morph it · top right: actual size · large: 4x · small: every state")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.text.opacity(0.5))
                Spacer()
            }

            HStack(spacing: 8) {
                Text("All cards:")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.text.opacity(0.6))
                ForEach(Array(demoPhases.enumerated()), id: \.offset) { k, _ in
                    Button(k < 4 ? stateNames[k] : "Retrying") {
                        autoCycle = false
                        steps = [Int](repeating: k, count: steps.count)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(k + 1)")), modifiers: [])
                }
                Toggle("Auto-cycle", isOn: $autoCycle)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                    .foregroundStyle(theme.text.opacity(0.8))
                    .padding(.leading, 6)
                Spacer()
                Picker("", selection: $palette) {
                    ForEach(SpinPalette.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(width: 150)
                Picker("", selection: $isLight) {
                    Text("Dark").tag(false)
                    Text("Light").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 120)
            }

            ScrollView {
                LazyVGrid(columns: [GridItem(.fixed(462), spacing: 10), GridItem(.fixed(462))], spacing: 10) {
                    ForEach(Array(spinnerOptions.enumerated()), id: \.element.id) { index, option in
                        OptionRow(option: option, palette: palette, theme: theme, step: $steps[index])
                    }
                }
            }
        }
        .padding(18)
        .frame(minWidth: 970, minHeight: 560)
        .background(theme.window)
        .environment(\.colorScheme, isLight ? .light : .dark)
        .preferredColorScheme(isLight ? .light : .dark)
        .onReceive(ticker) { _ in
            guard autoCycle else { return }
            // Skip the retry state when cycling on its own; it is one click away.
            steps = steps.map { ($0 + 1) % 4 }
        }
    }
}

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("spinner-gallery: \(message)\n".utf8))
    exit(status)
}

// MARK: - Contact sheets

/// Writes one PNG per custom option: every state in three poses, the four
/// transitions between neighbouring states frozen half-way, the retry colours, and
/// the real 28x22 slot (13pt too for a logo) blown up pixel for pixel. Exits non-zero if a file cannot be written.
@MainActor
func renderSheets(to directory: String, isLight: Bool, t0: Double) {
    let theme = Theme(isLight: isLight)
    do {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    } catch {
        fail("cannot create \(directory): \(error.localizedDescription)")
    }

    func weights(_ a: Int, _ b: Int? = nil) -> [Double] {
        var w = [0.0, 0.0, 0.0, 0.0]
        if let b {
            w[a] = 0.5
            w[b] = 0.5
        } else {
            w[a] = 1.0
        }
        return w
    }

    func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(theme.text.opacity(0.6))
    }

    for option in spinnerOptions {
        guard case let .custom(draw) = option.kind else { continue }
        let (c1, c2) = option.colors(.cyanViolet, isLight: isLight)

        func cell(_ w: [Double], _ t: Double, zoom: CGFloat, retrying: Bool = false) -> some View {
            let amber = ActivityState.attentionColors(isLight: isLight)
            return StaticSpinnerView(
                draw: draw, weights: w, t: t, c1: retrying ? amber.primary : c1,
                c2: retrying ? amber.secondary : c2, isLight: isLight, attention: retrying ? 1 : 0)
                .frame(width: slot.width * zoom, height: slot.height * zoom)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.shelf))
        }

        func pixels(_ w: [Double], size: CGSize = slot) -> some View {
            let small = ImageRenderer(
                content: StaticSpinnerView(draw: draw, weights: w, t: t0, c1: c1, c2: c2, isLight: isLight)
                    .frame(width: size.width, height: size.height)
                    .background(theme.shelf)
            )
            small.scale = 2.0
            return Group {
                if let cg = small.cgImage {
                    Image(decorative: cg, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: size.width * 5, height: size.height * 5)
                }
            }
        }

        let sheet = VStack(alignment: .leading, spacing: 8) {
            Text("\(option.name)  ·  \(isLight ? "light" : "dark")")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.text.opacity(0.9))
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { state in
                    VStack(spacing: 3) {
                        HStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { k in
                                cell(weights(state), t0 + Double(k) * 0.37, zoom: 4)
                            }
                        }
                        label("\(stateNames[state]) · \(option.forms[state])")
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { state in
                    VStack(spacing: 3) {
                        cell(weights(state, (state + 1) % 4), t0, zoom: 4)
                        label("\(stateNames[state]) → \(stateNames[(state + 1) % 4])")
                    }
                }
                VStack(spacing: 3) {
                    cell(weights(ActivityState.classify("Retrying").rawValue), t0, zoom: 4, retrying: true)
                    label("Retrying")
                }
                Spacer().frame(width: 12)
                ForEach(0..<4, id: \.self) { state in
                    VStack(spacing: 3) {
                        pixels(weights(state))
                        label("\(stateNames[state]) 1x @2x pixels")
                    }
                }
                if option.pill != nil {
                    ForEach(0..<4, id: \.self) { state in
                        VStack(spacing: 3) {
                            pixels(weights(state), size: pillSlot)
                            label("13pt")
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(theme.window)
        .environment(\.colorScheme, isLight ? .light : .dark)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2.0
        let path = "\(directory)/\(option.id)-\(isLight ? "light" : "dark").png"
        guard let cg = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { fail("could not render \(option.id)") }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            fail("cannot write \(path): \(error.localizedDescription)")
        }
        print("wrote \(path) (\(cg.width)x\(cg.height))")
    }
}

// MARK: - App

final class GalleryDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    /// When set, write one picture of the window here and quit, without
    /// taking focus: a way to check the layout from a shell.
    var snapshotPath: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 970, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "pcode spinner gallery"
        window.contentView = NSHostingView(rootView: GalleryView())
        window.center()
        self.window = window
        guard let snapshotPath else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        window.orderBack(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            guard let view = window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { fail("could not capture the window") }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                fail("could not encode the snapshot")
            }
            do {
                try png.write(to: URL(fileURLWithPath: snapshotPath))
            } catch {
                fail("cannot write \(snapshotPath): \(error.localizedDescription)")
            }
            print("wrote \(snapshotPath)")
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
enum GalleryMain {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        let app = NSApplication.shared
        /// The value after `flag`, nil if the flag is absent; a flag with no
        /// value is an error rather than a silent fall-through to the window.
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag) else { return nil }
            guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                fail("\(flag) needs a value (usage: [--sheet DIR [--light] [--t SECONDS]] [--snapshot PNG])", status: 2)
            }
            return args[i + 1]
        }
        if let directory = value("--sheet") {
            let t0 = value("--t").flatMap(Double.init) ?? 3.7
            renderSheets(to: directory, isLight: args.contains("--light"), t0: t0)
            return
        }
        let delegate = GalleryDelegate()
        delegate.snapshotPath = value("--snapshot")
        app.delegate = delegate
        app.setActivationPolicy(delegate.snapshotPath == nil ? .regular : .accessory)
        app.run()
    }
}
