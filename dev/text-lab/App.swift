import AppKit
import Combine
import MetalKit
import SwiftUI

// MARK: - Model

final class LabModel: ObservableObject {
    /// One style per pane; only the first is used unless comparing.
    @Published var styles: [LabStyle] { didSet { push() } }
    @Published var selected = 0
    @Published var compare = false {
        didSet {
            if !compare { selected = 0 }
            // Both engines already hold the same typed text; replaying would erase it.
            if !typing { replay() }
        }
    }
    @Published var paused = false
    /// Slow motion: 1 is real time.
    @Published var rate: Double = 1
    @Published var sampleIndex = 0 { didSet { replay() } }
    @Published var typing = false { didSet { if typing != oldValue { typing ? startTyping() : replay() } } }
    @Published var loops = true { didSet { engines.forEach { $0.loops = loops } } }
    @Published var tour = false { didSet { scheduleTour() } }

    let engines = [TextEngine(), TextEngine()]
    let renderers = [LabRenderer(), LabRenderer()]
    let meter = FrameMeter()
    private var tourTimer: Timer?

    init(style: LabStyle) {
        styles = [style, Preset.all[0].style]
        push()
        replay()
    }

    var style: LabStyle {
        get { styles[selected] }
        set { styles[selected] = newValue }
    }

    func presetName(_ pane: Int) -> String {
        Preset.all.first { $0.style == styles[pane] }?.name ?? "Custom"
    }

    func apply(_ preset: Preset) {
        style = preset.style
        if !typing { replay() }
    }

    func stepPreset(_ delta: Int) {
        let now = Preset.all.firstIndex { $0.style == style } ?? 0
        apply(Preset.all[(now + delta + Preset.all.count) % Preset.all.count])
    }

    func replay() {
        if typing { startTyping(); return }
        engines.forEach { $0.load(Sample.all[sampleIndex]) }
        paused = false
    }

    private func startTyping() {
        tour = false
        paused = false
        engines.forEach {
            $0.beginTyping()
            $0.insert("Type here. Click to move the cursor, delete to watch letters leave. ")
        }
    }

    private func push() {
        for (engine, style) in zip(engines, styles) { engine.style = style }
    }

    private func scheduleTour() {
        tourTimer?.invalidate()
        guard tour else { return }
        typing = false
        tourTimer = .scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            guard let self, !paused else { return }
            stepPreset(1)
        }
    }

    func copyStyle() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(style) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }
}

/// Published twice a second, apart from the model so it only redraws its own label.
final class FrameMeter: ObservableObject {
    @Published private(set) var text = " "
    private var frames = 0
    private var work: Double = 0
    private var since = CACurrentMediaTime()

    /// Also print each reading, for measuring from a script.
    var prints = false

    func add(work seconds: Double, glyphs: Int) {
        frames += 1
        work += seconds
        let now = CACurrentMediaTime()
        guard now - since > 0.5 else { return }
        text = String(format: "%.0f fps · %.1f ms", Double(frames) / (now - since), work / Double(frames) * 1000)
        if prints { print(text, "·", glyphs, "glyphs"); fflush(stdout) }
        frames = 0; work = 0; since = now
    }
}

// MARK: - Text view

final class LabView: MTKView, MTKViewDelegate {
    private let model: LabModel
    private let pane: Int
    private var last = CACurrentMediaTime()
    private var engine: TextEngine { model.engines[pane] }

    init(model: LabModel, pane: Int) {
        self.model = model
        self.pane = pane
        super.init(frame: .zero, device: LabRenderer.device)
        colorPixelFormat = LabRenderer.outputFormat
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        preferredFramesPerSecond = 120
        delegate = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let start = CACurrentMediaTime()
        // After a stall, carry on from where we were instead of leaping ahead.
        let dt = model.paused ? 0 : min(start - last, 0.05) * model.rate
        last = start
        guard let window, window.occlusionState.contains(.visible), bounds.width > 1,
              let drawable = currentDrawable, let buffer = model.renderers[pane].queue.makeCommandBuffer()
        else { return }
        engine.viewSize = bounds.size
        engine.step(dt)
        model.renderers[pane].render(engine, scale: CGFloat(drawable.texture.width) / bounds.width, dt: dt, to: drawable.texture, in: buffer)
        buffer.present(drawable)
        buffer.commit()
        if pane == 0 { model.meter.add(work: CACurrentMediaTime() - start, glyphs: model.renderers[0].drawnGlyphs) }
    }

    // MARK: Input

    /// Turning Compare off removes a pane; hand the keyboard to the one that stays.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil, let window, window.firstResponder === self else { return }
        DispatchQueue.main.async {
            if let other = window.contentView?.firstDescendant(of: LabView.self) { window.makeFirstResponder(other) }
        }
    }

    /// Lines wrap differently per pane, so this pane decides where the caret goes.
    private func shareCaret() {
        for other in model.engines where other !== engine { other.setCaret(engine.caret) }
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self))
    }

    private func point(_ event: NSEvent) -> Vec2 {
        let p = convert(event.locationInWindow, from: nil)
        return Vec2(Float(p.x), Float(p.y))
    }

    override func mouseMoved(with event: NSEvent) { engine.mouse = point(event) }
    override func mouseDragged(with event: NSEvent) { engine.mouse = point(event) }
    override func mouseExited(with event: NSEvent) { engine.mouse = nil }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        model.selected = pane
        engine.click(at: point(event))
        shareCaret()
    }

    override func scrollWheel(with event: NSEvent) {
        engine.scrollBy(Float(-event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1 : 24))
    }

    override func keyDown(with event: NSEvent) {
        if model.typing { interpretKeyEvents([event]); return }
        switch event.specialKey {
        case .leftArrow, .upArrow: model.stepPreset(-1)
        case .rightArrow, .downArrow: model.stepPreset(1)
        default:
            switch event.charactersIgnoringModifiers {
            case " ": model.paused.toggle()
            case "r": model.replay()
            default: super.keyDown(with: event)
            }
        }
    }

    /// Both panes take the keystrokes, so a comparison shows the same typing twice.
    override func insertText(_ insertString: Any) {
        guard let s = insertString as? String else { return }
        model.engines.forEach { $0.insert(s) }
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(deleteBackward(_:)): model.engines.forEach { $0.deleteBackward() }
        case #selector(insertNewline(_:)): model.engines.forEach { $0.insert("\n") }
        case #selector(moveLeft(_:)): engine.moveCaretLeft()
        case #selector(moveRight(_:)): engine.moveCaretRight()
        case #selector(moveUp(_:)): engine.moveCaretLine(-1)
        case #selector(moveDown(_:)): engine.moveCaretLine(1)
        default: return
        }
        shareCaret()
    }

    @objc func paste(_ sender: Any?) {
        guard model.typing, let s = NSPasteboard.general.string(forType: .string) else { return }
        insertText(String(s.prefix(4000)))
    }
}

private struct PaneView: NSViewRepresentable {
    let model: LabModel
    let pane: Int
    func makeNSView(context: Context) -> LabView { LabView(model: model, pane: pane) }
    func updateNSView(_ view: LabView, context: Context) {}
}

// MARK: - Panel

private struct Knob: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0 ... 1
    var format: (Double) -> String = { "\(Int(($0 * 100).rounded()))%" }

    var body: some View {
        HStack(spacing: 8) {
            Text(title).frame(width: 82, alignment: .leading)
            Slider(value: $value, in: range).controlSize(.small)
            Text(format(value)).monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
        .font(.system(size: 11.5))
    }
}

private struct Choice<T: Hashable>: View {
    let title: String
    @Binding var value: T
    let options: [(T, String)]

    var body: some View {
        HStack(spacing: 8) {
            Text(title).frame(width: 82, alignment: .leading)
            Picker(title, selection: $value) {
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden().controlSize(.small)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11.5))
    }
}

private struct Section<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { open.toggle() } label: {
                HStack {
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { content }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }
    }
}

private func seconds(_ v: Double) -> String { String(format: "%.2fs", v) }
private func points(_ v: Double) -> String { String(format: "%.1fpt", v) }

struct ControlPanel: View {
    @ObservedObject var model: LabModel

    private func swatch(_ c: RGBA) -> Color { Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z)) }

    private func effortColor(_ effort: Effort) -> Color {
        switch effort {
        case .shipping: .secondary
        case .today: .green
        case .gpu: .orange
        }
    }

    private func presetRow(_ preset: Preset) -> some View {
        let theme = preset.style.theme.theme
        let isOn = preset.style == model.style
        return Button { model.tour = false; model.apply(preset) } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 6).fill(swatch(theme.bg))
                    .overlay {
                        Text("Aa").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(LinearGradient(colors: [swatch(theme.accent), swatch(theme.accent2)], startPoint: .leading, endPoint: .trailing))
                    }
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.14)) }
                    .frame(width: 32, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(preset.name).font(.system(size: 12.5, weight: .medium))
                        Circle().fill(effortColor(preset.effort)).frame(width: 5, height: 5)
                    }
                    Text(preset.blurb).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(isOn ? Color.white.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(preset.effort.rawValue)
    }

    /// The panel without its scroll view, so a snapshot can show all of it.
    var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                if model.compare {
                    Picker("Pane", selection: $model.selected) {
                        Text("Left: \(model.presetName(0))").tag(0)
                        Text("Right: \(model.presetName(1))").tag(1)
                    }
                    .pickerStyle(.segmented).labelsHidden().padding(.bottom, 6)
                }
                ForEach(Preset.all) { presetRow($0) }
                HStack(spacing: 10) {
                    ForEach([Effort.today, .gpu], id: \.self) { effort in
                        HStack(spacing: 4) {
                            Circle().fill(effortColor(effort)).frame(width: 5, height: 5)
                            Text(effort.rawValue)
                        }
                    }
                }
                .font(.system(size: 10)).foregroundStyle(.secondary).padding(.leading, 8).padding(.top, 6)
            }
            .padding(8)

            Section(title: "Page") {
                Choice(title: "Theme", value: $model.style.theme, options: ThemeName.allCases.map { ($0, $0.rawValue) })
                Choice(title: "Font", value: $model.style.font, options: FontChoice.allCases.map { ($0, $0.rawValue) })
                Knob(title: "Size", value: $model.style.fontSize, range: 11 ... 34, format: points)
            }
            Section(title: "How text arrives") {
                Choice(title: "Effect", value: $model.style.reveal, options: Reveal.allCases.map { ($0, $0.title) })
                Choice(title: "By", value: $model.style.unit, options: RevealUnit.allCases.map { ($0, $0.rawValue) })
                Knob(title: "Speed", value: $model.style.speed, range: 10 ... 600) { "\(Int($0))/s" }
                Knob(title: "Duration", value: $model.style.duration, range: 0.05 ... 2, format: seconds)
                Knob(title: "Travel", value: $model.style.travel, range: 0 ... 24, format: points)
                Knob(title: "Blur", value: $model.style.blur, range: 0 ... 16, format: points)
            }
            Section(title: "Cursor") {
                Choice(title: "Shape", value: $model.style.cursor, options: CursorShape.allCases.map { ($0, $0.rawValue) })
                Knob(title: "Smear", value: $model.style.trail)
                Choice(title: "Particles", value: $model.style.particles, options: ParticleKind.allCases.map { ($0, $0.rawValue) })
                Knob(title: "Amount", value: $model.style.particleAmount)
            }
            Section(title: "Motion") {
                Toggle("Smooth scrolling", isOn: $model.style.smoothScroll)
                Toggle("Letters glide when text reflows", isOn: $model.style.smoothReflow)
                Knob(title: "Idle wave", value: $model.style.wave, range: 0 ... 5, format: points)
            }
            Section(title: "Light and colour") {
                Knob(title: "Fresh heat", value: $model.style.heat)
                Knob(title: "Cooling", value: $model.style.cooling, range: 0.1 ... 3, format: seconds)
                Knob(title: "Glow", value: $model.style.glow)
                Knob(title: "Bloom", value: $model.style.bloom)
                Knob(title: "Aurora text", value: $model.style.aurora)
                Knob(title: "Backdrop", value: $model.style.backdrop)
            }
            Section(title: "Screen") {
                Knob(title: "Scanlines", value: $model.style.scanlines)
                Knob(title: "Curved glass", value: $model.style.curvature)
                Knob(title: "Colour split", value: $model.style.chroma)
                Knob(title: "Grain", value: $model.style.grain)
                Knob(title: "Vignette", value: $model.style.vignette)
            }
            Section(title: "Pointer") {
                Knob(title: "Push", value: $model.style.repel)
                Knob(title: "Magnify", value: $model.style.lens)
                Toggle("Spotlight", isOn: $model.style.spotlight)
                Toggle("Ripple on click", isOn: $model.style.clickRipple)
            }
        }
        .toggleStyle(.checkbox)
        .font(.system(size: 11.5))
        .padding(.bottom, 16)
    }

    var body: some View {
        ScrollView { content }
            .frame(width: 300)
            .background(Color(.sRGB, red: 0.095, green: 0.1, blue: 0.12))
    }
}

private struct MeterLabel: View {
    @ObservedObject var meter: FrameMeter
    var body: some View {
        Text(meter.text).monospacedDigit().font(.system(size: 11)).foregroundStyle(.secondary)
            .lineLimit(1).fixedSize().help("Frames per second, and CPU time per frame")
    }
}

private struct TransportBar: View {
    @ObservedObject var model: LabModel

    var body: some View {
        HStack(spacing: 14) {
            Button { model.replay() } label: { Image(systemName: "arrow.counterclockwise") }.help("Replay (R)")
            Button { model.paused.toggle() } label: {
                Image(systemName: model.paused ? "play.fill" : "pause.fill").frame(width: 12)
            }
            .help("Pause (Space)")
            Picker("Speed", selection: $model.rate) {
                Text("1×").tag(1.0); Text("½×").tag(0.5); Text("⅕×").tag(0.2); Text("1/20×").tag(0.05)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 170).help("Slow motion")
            Picker("Text", selection: $model.sampleIndex) {
                ForEach(Sample.all.indices, id: \.self) { Text(Sample.all[$0].name).tag($0) }
            }
            .labelsHidden().frame(width: 125).disabled(model.typing)
            Toggle("Type", isOn: $model.typing).help("Write your own text")
            Toggle("Compare", isOn: $model.compare).help("Two styles side by side")
            Toggle("Loop", isOn: $model.loops)
            Toggle("Tour", isOn: $model.tour).help("Step through every style")
            Spacer(minLength: 0)
            MeterLabel(meter: model.meter)
            Button("Copy style") { model.copyStyle() }.help("Copy these settings as JSON")
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .font(.system(size: 11.5))
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Color(.sRGB, red: 0.095, green: 0.1, blue: 0.12))
    }
}

private struct LabWindow: View {
    @ObservedObject var model: LabModel

    private func pane(_ index: Int) -> some View {
        PaneView(model: model, pane: index)
            .overlay(alignment: .topLeading) {
                if model.compare {
                    Text(model.presetName(index)).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(index == model.selected ? Color.accentColor : .black.opacity(0.55), in: Capsule())
                        .padding(10).allowsHitTesting(false)
                }
            }
    }

    var body: some View {
        HStack(spacing: 0) {
            ControlPanel(model: model)
            VStack(spacing: 0) {
                HStack(spacing: 1) {
                    pane(0)
                    if model.compare { pane(1) }
                }
                TransportBar(model: model)
            }
        }
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Launch

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: LabModel
    /// Show the window without taking focus from whatever the user is doing.
    private let background: Bool
    private var window: NSWindow?

    init(model: LabModel, background: Bool = false) {
        self.model = model
        self.background = background
    }

    func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Text Lab"
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: LabWindow(model: model))
        window.contentMinSize = NSSize(width: 1180, height: 480)
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        return window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.menu()
        let window = makeWindow()
        if background { window.orderFrontRegardless() } else { window.makeKeyAndOrderFront(nil) }
        if let text = window.contentView?.firstDescendant(of: LabView.self) { window.makeFirstResponder(text) }
        if !background { NSApp.activate() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private static func menu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            let item = NSMenuItem()
            item.submenu = menu
            bar.addItem(item)
        }
        add("Text Lab", [("Quit Text Lab", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [("Paste", #selector(LabView.paste(_:)), "v")])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f")])
        return bar
    }
}

private extension NSView {
    func firstDescendant<T: NSView>(of type: T.Type) -> T? {
        for view in subviews {
            if let hit = view as? T ?? view.firstDescendant(of: type) { return hit }
        }
        return nil
    }

    /// AppKit's own drawing of this view. Metal content is missing; callers add it.
    func picture() -> CGImage {
        layoutSubtreeIfNeeded()
        let rep = bitmapImageRepForCachingDisplay(in: bounds)!
        cacheDisplay(in: bounds, to: rep)
        return rep.cgImage!
    }
}

/// Pictures without a visible window, for checking the lab from a script.
private enum Snapshot {
    static let size = CGSize(width: 860, height: 620)

    static func settle(_ engine: TextEngine, _ size: CGSize, seconds: Double) {
        engine.loops = false
        engine.viewSize = size
        for _ in 0 ..< Int(seconds * 120) { engine.step(1.0 / 120) }
    }

    static func style(_ style: LabStyle, at seconds: Double, scale: CGFloat = 2) -> CGImage {
        let engine = TextEngine()
        engine.style = style
        engine.load(Sample.all[0])
        settle(engine, size, seconds: seconds)
        return LabRenderer().image(engine, size: size, scale: scale)
    }

    static func write(_ image: CGImage, to path: String) {
        let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
        do { try data.write(to: URL(fileURLWithPath: path)) } catch { fail("\(error.localizedDescription)") }
        print(path)
    }

    /// Every preset at the same moment, labelled, in one image.
    static func sheet(at seconds: Double, to path: String) {
        let columns = 4, rows = (Preset.all.count + 3) / 4
        let w = Int(size.width), h = Int(size.height) + 34
        let context = CGContext(data: nil, width: columns * w, height: rows * h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (i, preset) in Preset.all.enumerated() {
            let x = i % columns * w, y = (rows - 1 - i / columns) * h
            context.draw(style(preset.style, at: seconds, scale: 1), in: CGRect(x: x, y: y, width: w - 6, height: h - 34))
            (preset.name as NSString).draw(at: CGPoint(x: x + 8, y: y + h - 29),
                                           withAttributes: [.font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: NSColor.white])
        }
        write(context.makeImage()!, to: path)
    }

    static func window(_ model: LabModel, at seconds: Double, to path: String) {
        let window = AppDelegate(model: model).makeWindow()
        let root = window.contentView!
        RunLoop.main.run(until: Date() + 0.3)
        let picture = root.picture()
        let scale = CGFloat(picture.width) / root.bounds.width
        let context = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        func paint(_ view: NSView) {
            if let text = view as? LabView, let pane = panes(root).firstIndex(of: text) {
                settle(model.engines[pane], text.bounds.size, seconds: seconds)
                let r = text.convert(text.bounds, to: root)
                let y = root.isFlipped ? root.bounds.height - r.maxY : r.minY
                context.draw(model.renderers[pane].image(model.engines[pane], size: text.bounds.size, scale: scale),
                             in: CGRect(x: r.minX * scale, y: y * scale, width: r.width * scale, height: r.height * scale))
            }
            view.subviews.forEach(paint)
        }
        paint(root)
        write(context.makeImage()!, to: path)
    }

    private static func panes(_ view: NSView) -> [LabView] {
        (view as? LabView).map { [$0] } ?? view.subviews.flatMap(panes)
            .sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }
    }

    /// All of the control panel, past what fits in the window.
    static func panel(_ model: LabModel, to path: String) {
        let view = NSHostingView(rootView: ControlPanel(model: model).content.frame(width: 300)
            .background(Color(.sRGB, red: 0.095, green: 0.1, blue: 0.12)).environment(\.colorScheme, .dark))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame.size = view.fittingSize
        write(view.picture(), to: path)
    }
}

@main
enum TextLab {
    static func main() {
        let arguments = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag) else { return nil }
            guard arguments.indices.contains(i + 1) else { fail("\(flag) needs a value") }
            return arguments[i + 1]
        }
        if let dir = ProcessInfo.processInfo.environment["TEXT_LAB_FONTS"],
           let files = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil) {
            CTFontManagerRegisterFontURLs(files.filter { $0.pathExtension == "ttf" } as CFArray, .process, true, nil)
        }

        var preset = Preset.all[1]
        if let name = value("--style") {
            guard let match = Preset.all.first(where: { $0.name.lowercased() == name.lowercased() }) else {
                fail("no style \"\(name)\". Styles: \(Preset.all.map(\.name).joined(separator: ", "))")
            }
            preset = match
        }
        let seconds = value("--t").flatMap(Double.init) ?? 2

        let app = NSApplication.shared
        if let path = value("--sheet") { return Snapshot.sheet(at: seconds, to: path) }
        if let path = value("--shot") { return Snapshot.write(Snapshot.style(preset.style, at: seconds), to: path) }

        let model = LabModel(style: preset.style)
        model.compare = arguments.contains("--compare")
        if let path = value("--panel") { return Snapshot.panel(model, to: path) }
        if let path = value("--window") { return Snapshot.window(model, at: seconds, to: path) }

        model.meter.prints = arguments.contains("--stats")
        let delegate = AppDelegate(model: model, background: arguments.contains("--background"))
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
