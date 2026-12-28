import AppKit
import CoreImage
import Darwin
import GhosttyKit
import UniformTypeIdentifiers

/// Window snapshots and frame recordings for the debug socket, made inside the
/// app so they need no Screen Recording permission.
///
/// `CALayer.render(in:)` neither draws IOSurface contents (how terminals
/// draw) nor takes swapped-in images for them, so this walks the layer tree
/// itself: each layer is rendered alone (its sublayers hidden for the
/// moment), terminals are drawn from their IOSurface, and clips, opacity,
/// transforms and flipped geometry are applied on the way down, part way
/// through an animation of them that is running. Effects the window server adds
/// (blurs, vibrancy, backdrops, the window's own shadow), mask shapes other than
/// rounded rects, and animations of a layer's own content (colors, a shape's
/// path, the mask over it) are not in the picture. While its size is animated that
/// content is stretched, corners and borders too, and missing if the size ends at zero.
enum DebugSnapshot {
    typealias Reply = DebugCommands.Reply
    typealias Failure = DebugCommands.Failure

    static let ciContext = CIContext(options: [.cacheIntermediates: false])
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    /// How many terminal frames the last render drew, for the reply.
    static var lastSwapped = 0

    static func isIOSurface(_ contents: Any?) -> Bool {
        guard let contents else { return false }
        return CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID()
    }

    static func image(of contents: Any) -> CGImage? {
        let surface = unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        let image = CIImage(ioSurface: surface)
        return ciContext.createCGImage(image, from: image.extent)
    }

    /// The window's content at `scale` pixels per point, cropped to `crop`
    /// (top-left points) if given.
    static func render(_ window: NSWindow, scale: CGFloat, crop: CGRect?) throws -> CGImage {
        guard let content = window.contentView, let root = content.layer else {
            throw Failure("window content is not layer-backed")
        }
        let bounds = content.bounds
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0, let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw Failure("could not make a \(width)x\(height) bitmap") }
        // A dynamic color resolves for whatever appearance is current, which outside
        // drawing is the app's or the system's, not this window's.
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            ctx.setFillColor(window.backgroundColor.cgColor)
        }
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        var drawn = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        draw(root, in: ctx, flipped: false, terminals: &drawn)
        // The large view and Quick Look sit over the content view, not in it.
        if let preview = WorkspacePreview.active(in: window), let layer = preview.layer {
            ctx.saveGState()
            ctx.translateBy(x: preview.frame.minX, y: preview.frame.minY)
            draw(layer, in: ctx, flipped: false, terminals: &drawn)
            ctx.restoreGState()
        }
        // Child windows (floating cards, dropdowns) over the window, where they sit on screen.
        let origin = window.convertToScreen(content.frame).origin
        for child in window.childWindows ?? [] where child.isVisible {
            guard let childContent = child.contentView, let childRoot = childContent.layer else { continue }
            let frame = child.convertToScreen(childContent.frame)
            ctx.saveGState()
            ctx.translateBy(x: frame.minX - origin.x, y: frame.minY - origin.y)
            draw(childRoot, in: ctx, flipped: false, terminals: &drawn)
            ctx.restoreGState()
        }
        CATransaction.commit()
        lastSwapped = drawn

        guard let image = ctx.makeImage() else { throw Failure("render made no image") }
        guard let crop else { return image }
        let pixels = CGRect(x: crop.minX * scale, y: crop.minY * scale,
                            width: crop.width * scale, height: crop.height * scale).integral
        guard let cropped = image.cropping(to: pixels) else { throw Failure("crop is outside the window") }
        return cropped
    }

    /// What to read `layer`'s opacity and geometry from: while it is animated, the
    /// copy with the values now on screen, since its own are where they end up.
    private static func shown(_ layer: CALayer) -> CALayer {
        layer.animationKeys()?.isEmpty == false ? layer.presentation() ?? layer : layer
    }

    /// Draws `layer` and its sublayers into `ctx`, whose origin is at the
    /// bounds origin of the layer as shown. `flipped` is whether the coordinates are y-down.
    static func draw(_ layer: CALayer, in ctx: CGContext, flipped: Bool, terminals: inout Int) {
        let now = shown(layer)
        guard !now.isHidden, now.opacity > 0 else { return }
        let bounds = now.bounds
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if now.opacity < 1 {
            ctx.setAlpha(CGFloat(now.opacity))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer { if now.opacity < 1 { ctx.endTransparencyLayer() } }

        // A layer's geometry flip turns its own content as well as its sublayers,
        // and `render(in:)` leaves the flip of the layer it is called on to us.
        var flipped = flipped
        if layer.isGeometryFlipped {
            ctx.translateBy(x: 0, y: bounds.minY + bounds.maxY)
            ctx.scaleBy(x: 1, y: -1)
            flipped.toggle()
        }

        // The layer's own content. `render(in:)` draws it right way up in
        // flipped coordinates by itself; a terminal's image needs the flip undone.
        ctx.saveGState()
        if let contents = layer.contents, isIOSurface(contents) {
            if flipped {
                ctx.translateBy(x: 0, y: bounds.minY + bounds.maxY)
                ctx.scaleBy(x: 1, y: -1)
            }
            if let image = image(of: contents) {
                // Terminals use top-left gravity: pixels at contentsScale from the top.
                let scale = max(layer.contentsScale, 1)
                let size = layer.contentsGravity == .resize ? bounds.size  // A sandboxed app's picture.
                    : CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                ctx.clip(to: bounds)
                ctx.draw(image, in: CGRect(x: bounds.minX, y: bounds.maxY - size.height,
                                           width: size.width, height: size.height))
                terminals += 1
            }
        } else {
            // `render(in:)` draws at the layer's own size: stretch that to an animated one.
            let size = layer.bounds
            if size != bounds, !size.isEmpty {
                ctx.translateBy(x: bounds.minX, y: bounds.minY)
                ctx.scaleBy(x: bounds.width / size.width, y: bounds.height / size.height)
                ctx.translateBy(x: -size.minX, y: -size.minY)
            }
            if let plain = undrawnCopy(of: layer) {
                plain.render(in: ctx)
            } else {
                let sublayers = layer.sublayers ?? []
                let wasHidden = sublayers.map(\.isHidden)
                sublayers.forEach { $0.isHidden = true }
                // `render(in:)` applies the layer's own opacity, which is already in `ctx`.
                let opacity = layer.opacity
                if opacity != 1 { layer.opacity = 1 }
                layer.render(in: ctx)
                if opacity != 1 { layer.opacity = opacity }
                zip(sublayers, wasHidden).forEach { $0.isHidden = $1 }
            }
        }
        ctx.restoreGState()

        guard let sublayers = layer.sublayers, !sublayers.isEmpty else { return }
        if layer.masksToBounds {
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: now.cornerRadius,
                               cornerHeight: now.cornerRadius, transform: nil))
            ctx.clip()
        }
        if let mask = layer.mask {
            // A mask faded out hides everything; `maskImage` can't tell it from one it can't draw.
            guard shown(mask).opacity > 0 else { return }
            if let image = maskImage(mask, flipped: flipped) {
                // The image's first row is the mask's visual top; in y-down space
                // that edge is the rect's minY, so flip around the clip.
                let frame = shown(mask).frame
                if flipped {
                    ctx.translateBy(x: 0, y: frame.minY + frame.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                }
                ctx.clip(to: frame, mask: image)
                if flipped {
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.translateBy(x: 0, y: -(frame.minY + frame.maxY))
                }
            } else if let shape = shown(mask) as? CAShapeLayer, let path = shape.path, shape.fillColor != nil {
                // SwiftUI clips hosted NSViews with a zero-bounds CAShapeLayer whose path
                // holds the clip rect; maskImage sees 0x0 and mask.frame is empty.
                var transform = CGAffineTransform(translationX: shape.position.x, y: shape.position.y)
                if !CATransform3DIsIdentity(shape.transform), CATransform3DIsAffine(shape.transform) {
                    transform = CATransform3DGetAffineTransform(shape.transform).concatenating(transform)
                }
                transform = transform.translatedBy(
                    x: -shape.anchorPoint.x * shape.bounds.width - shape.bounds.minX,
                    y: -shape.anchorPoint.y * shape.bounds.height - shape.bounds.minY)
                if shape.isGeometryFlipped {
                    transform = transform.translatedBy(x: 0, y: shape.bounds.minY + shape.bounds.maxY)
                        .scaledBy(x: 1, y: -1)
                }
                if let moved = path.copy(using: &transform) {
                    ctx.addPath(moved)
                    ctx.clip(using: shape.fillRule == .evenOdd ? .evenOdd : .winding)
                }
            } else if case let now = shown(mask), !mask.frame.isEmpty || !now.frame.isEmpty {
                // An animated mask can be empty for now, which hides everything.
                let radius = now.cornerRadius
                ctx.addPath(CGPath(roundedRect: now.frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.clip()
            }
        }
        if !CATransform3DIsIdentity(now.sublayerTransform),
           CATransform3DIsAffine(now.sublayerTransform) {
            ctx.translateBy(x: bounds.midX, y: bounds.midY)
            ctx.concatenate(CATransform3DGetAffineTransform(now.sublayerTransform))
            ctx.translateBy(x: -bounds.midX, y: -bounds.midY)
        }
        for sub in sublayers.sorted(by: { $0.zPosition < $1.zPosition }) {
            ctx.saveGState()
            let place = shown(sub)
            ctx.translateBy(x: place.position.x, y: place.position.y)
            if !CATransform3DIsIdentity(place.transform), CATransform3DIsAffine(place.transform) {
                ctx.concatenate(CATransform3DGetAffineTransform(place.transform))
            }
            let anchor = place.anchorPoint
            ctx.translateBy(x: -anchor.x * place.bounds.width - place.bounds.minX,
                            y: -anchor.y * place.bounds.height - place.bounds.minY)
            draw(sub, in: ctx, flipped: flipped, terminals: &terminals)
            ctx.restoreGState()
        }
    }

    /// The class of the layers AppKit makes for views that don't bring their own.
    private static let viewLayerClass: AnyClass = type(of: NSView().makeBackingLayer())

    /// A plain layer that looks like `layer` does on screen, if its view only
    /// updates its layer and gave it no contents. `render(in:)` can run such a
    /// view's `draw(_:)`, which the screen never shows: a text field, whose text
    /// is in a subview, would get a second copy of it. A masked layer is left to
    /// `render(in:)`, which applies the mask.
    private static func undrawnCopy(of layer: CALayer) -> CALayer? {
        guard layer.contents == nil, layer.mask == nil, type(of: layer) == viewLayerClass,
              let view = layer.delegate as? NSView, view.wantsUpdateLayer else { return nil }
        let copy = CALayer()
        copy.bounds = layer.bounds
        copy.contentsScale = layer.contentsScale
        copy.isGeometryFlipped = layer.isGeometryFlipped
        copy.backgroundColor = layer.backgroundColor
        copy.cornerRadius = layer.cornerRadius
        copy.cornerCurve = layer.cornerCurve
        copy.maskedCorners = layer.maskedCorners
        copy.borderWidth = layer.borderWidth
        copy.borderColor = layer.borderColor
        copy.masksToBounds = layer.masksToBounds
        copy.shadowColor = layer.shadowColor
        copy.shadowOpacity = layer.shadowOpacity
        copy.shadowOffset = layer.shadowOffset
        copy.shadowRadius = layer.shadowRadius
        copy.shadowPath = layer.shadowPath
        return copy
    }

    /// `mask` drawn as a grayscale clip mask (its alpha as gray, first row at the
    /// visual top), so gradient masks such as SwiftUI's `.mask` fades show.
    static func maskImage(_ mask: CALayer, flipped: Bool) -> CGImage? {
        let scale: CGFloat = 2
        let bounds = shown(mask).bounds
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0, let rgba = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        rgba.scaleBy(x: scale, y: scale)
        if flipped {
            rgba.translateBy(x: 0, y: bounds.height)
            rgba.scaleBy(x: 1, y: -1)
        }
        rgba.translateBy(x: -bounds.minX, y: -bounds.minY)
        var ignored = 0
        draw(mask, in: rgba, flipped: flipped, terminals: &ignored)
        guard let pixels = rgba.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        // Little-endian premultipliedFirst is BGRA in memory: alpha is every fourth byte.
        var alpha = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) { alpha[i] = pixels[i * 4 + 3] }
        // A mask that drew nothing here (content render(in:) can't draw) would
        // blank its layer; fall back to the rounded-rect clip instead.
        guard alpha.contains(where: { $0 != 0 }), let provider = CGDataProvider(data: Data(alpha) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Writes `data` to `path` with `O_NOFOLLOW | O_CLOEXEC` and `0o600` permissions,
    /// failing on symlinks (`ELOOP`) or non-regular files.
    static func writePrivateFile(_ data: Data, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            if errno == ELOOP {
                throw Failure("output path cannot be a symlink")
            }
            throw Failure("cannot write \(path)")
        }

        var closed = false
        defer {
            if !closed {
                _ = Darwin.close(fd)
            }
        }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw Failure("output path must be a regular file")
        }
        guard fchmod(fd, mode_t(0o600)) == 0 else {
            throw Failure("cannot set permissions on \(path)")
        }

        let wroteAll: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteAll else {
            throw Failure("cannot write \(path)")
        }

        closed = true
        guard Darwin.close(fd) == 0 else {
            throw Failure("cannot write \(path)")
        }
    }

    static func writePNG(_ image: CGImage, to path: String) throws {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw Failure("cannot write \(path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure("cannot write \(path)") }
        try writePrivateFile(data as Data, to: path)
    }

    /// The crop `args` ask for: `rect` ([x, y, w, h] points), or a surface's
    /// on-screen part (`surface` with `crop: true`).
    static func crop(_ args: [String: Any]) throws -> CGRect? {
        if let rect = args["rect"] as? [NSNumber], rect.count == 4 {
            let v = rect.map { CGFloat($0.doubleValue) }
            return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        }
        guard args["crop"] as? Bool == true else { return nil }
        let view = try DebugCommands.surface(args["surface"] as? String)
        return DebugCommands.topLeftRect(view.visibleRect, of: view)
    }

    static func scale(_ args: [String: Any], _ window: NSWindow, default fallback: CGFloat) -> CGFloat {
        if args["retina"] as? Bool == true { return window.backingScaleFactor }
        // Bounded: the bitmap is width × height × scale², rendered on the main thread.
        let scale = (args["scale"] as? NSNumber)?.doubleValue ?? Double(fallback)
        return CGFloat(min(max(scale, 0.1), 4))
    }

    /// `name` in the user's own temporary directory (`$TMPDIR`, which only
    /// they can read), not `/tmp`: snapshots show whatever the terminals do.
    static func privateTemp(_ name: String) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent(name).path
    }

    enum OutputTargetKind {
        case pngFile
        case directory
    }

    static func defaultAllowedOutputRoots(homeDirectory: String = NSHomeDirectory()) -> [String] {
        var roots: [String] = ["/tmp", "/private/tmp"]
        if let envTmp = ProcessInfo.processInfo.environment["TMPDIR"], !envTmp.isEmpty {
            roots.append(envTmp)
        }
        roots.append(FileManager.default.temporaryDirectory.path)
        roots.append((homeDirectory as NSString).appendingPathComponent(".local/state/pcode/snapshots"))
        return roots
    }

    /// Validates an explicit `path` (`snap`) or `dir` (`record`) destination.
    ///
    /// Resolves symlinks on existing parent directories, rejects symlinks at the
    /// final target, requires a `.png` extension for `snap`, refuses hidden
    /// dotfile components beneath the allowed root as well as `~/.config`,
    /// `~/.ssh`, and `~/Library`, and restricts destinations to `/tmp`,
    /// `/private/tmp`, `$TMPDIR`, or `~/.local/state/pcode/snapshots`.
    static func validateOutputPath(
        _ rawPath: String,
        kind: OutputTargetKind,
        allowedRoots: [String]? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw Failure("invalid output path")
        }
        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            expanded = (homeDirectory as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        } else {
            expanded = trimmed
        }
        guard expanded.hasPrefix("/") else {
            throw Failure("output path must be absolute")
        }
        let rawComponents = expanded.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawComponents.isEmpty else {
            throw Failure("invalid output path")
        }
        if rawComponents.contains("..") || rawComponents.contains(".") {
            throw Failure("output path cannot contain relative segments")
        }
        let filename = rawComponents.last ?? ""
        switch kind {
        case .pngFile:
            guard !filename.hasPrefix("."),
                  (filename as NSString).pathExtension.lowercased() == "png",
                  filename.count > 4 else {
                throw Failure("snapshot path must end with .png and not be a hidden file")
            }
        case .directory:
            guard !filename.hasPrefix(".") else {
                throw Failure("recording directory cannot be a hidden path")
            }
        }

        let normalizedInput = "/" + rawComponents.joined(separator: "/")
        let canonical = try canonicalizeTargetPath(normalizedInput, rejectTargetSymlink: true)

        let forbiddenRoots = [".config", ".ssh", "Library"].compactMap { subdir -> String? in
            let path = (homeDirectory as NSString).appendingPathComponent(subdir)
            return try? canonicalizeTargetPath(path, rejectTargetSymlink: false)
        }
        for forbidden in forbiddenRoots {
            if canonical == forbidden || canonical.hasPrefix(forbidden + "/") {
                throw Failure("output path is inside a protected directory")
            }
        }

        let rawAllowed = allowedRoots ?? defaultAllowedOutputRoots(homeDirectory: homeDirectory)
        let canonicalRoots = rawAllowed.compactMap { root -> String? in
            let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRoot.isEmpty, trimmedRoot.hasPrefix("/") else { return nil }
            var clean = trimmedRoot
            while clean.count > 1, clean.hasSuffix("/") { clean.removeLast() }
            return try? canonicalizeTargetPath(clean, rejectTargetSymlink: false)
        }.sorted { $0.count > $1.count }

        var matchedRelative: [String]?
        for root in canonicalRoots {
            if canonical == root {
                if kind == .directory && root != "/tmp" && root != "/private/tmp" {
                    matchedRelative = []
                    break
                }
                continue
            }
            let prefix = root == "/" ? "/" : root + "/"
            if canonical.hasPrefix(prefix) {
                let remainder = String(canonical.dropFirst(prefix.count))
                matchedRelative = remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                break
            }
        }
        guard let relativeComponents = matchedRelative else {
            throw Failure("output path must be inside /tmp, $TMPDIR, or ~/.local/state/pcode/snapshots")
        }
        if relativeComponents.contains(where: { $0.hasPrefix(".") }) {
            throw Failure("output path cannot contain hidden dotfiles")
        }
        return canonical
    }

    private static func canonicalizeTargetPath(_ path: String, rejectTargetSymlink: Bool) throws -> String {
        var cursor = path
        var trailing: [String] = []
        var st = stat()
        while true {
            if lstat(cursor, &st) == 0 {
                if rejectTargetSymlink, cursor == path, (st.st_mode & S_IFMT) == S_IFLNK {
                    throw Failure("output path cannot be a symlink")
                }
                guard let resolved = realpath(cursor, nil) else {
                    throw Failure("output path contains an unresolvable symlink")
                }
                defer { free(resolved) }
                var base = String(cString: resolved)
                while base.count > 1, base.hasSuffix("/") { base.removeLast() }
                if trailing.isEmpty { return base }
                let suffix = trailing.reversed().joined(separator: "/")
                return base == "/" ? "/" + suffix : base + "/" + suffix
            }
            if errno != ENOENT {
                throw Failure("output path is not accessible")
            }
            if cursor == "/" {
                return path
            }
            let ns = cursor as NSString
            let last = ns.lastPathComponent
            let parent = ns.deletingLastPathComponent
            if last.isEmpty || parent == cursor {
                throw Failure("invalid output path")
            }
            trailing.append(last)
            cursor = parent
        }
    }

    /// A timestamp plus a random suffix: clients snapping in parallel within
    /// the same millisecond must not share (and delete) each other's file.
    static func uniqueStamp() -> String {
        "\(timestamp())-\(UUID().uuidString.prefix(8).lowercased())"
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: Date())
    }

    /// Runs `body` while `window`'s terminals render as if on screen. Ghostty
    /// stops updating and drawing a fully covered window, so a snapshot of one
    /// would show its last frame from before it was covered. `body` calls its
    /// argument when done, which puts back the window's real visibility.
    /// Requests keeping each window's terminals awake; only the last to
    /// finish puts back the window's real visibility.
    private static var wakes: [ObjectIdentifier: Int] = [:]

    static func rendering(_ window: NSWindow, _ body: @escaping (@escaping () -> Void) -> Void) {
        let key = ObjectIdentifier(window)
        if window.occlusionState.contains(.visible), wakes[key] == nil {
            body {}
            return
        }
        // Views, not their terminals: a pane closed meanwhile frees its
        // terminal, and the view then has none to restore.
        let views = DebugCommands.surfaces(in: window)
        let first = wakes[key] == nil
        wakes[key, default: 0] += 1
        let finish = {
            wakes[key, default: 1] -= 1
            guard wakes[key] == 0 else { return }
            wakes[key] = nil
            let visible = window.occlusionState.contains(.visible)
            views.compactMap(\.surface).forEach { ghostty_surface_set_occlusion($0, visible) }
        }
        guard first else {
            body(finish)
            return
        }
        views.compactMap(\.surface).forEach {
            ghostty_surface_set_occlusion($0, true)
            ghostty_surface_refresh($0)
        }
        // Becoming visible rebuilds and draws on the renderer thread.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { body(finish) }
    }

    static func snapFresh(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let window = try DebugCommands.window(args)
        rendering(window) { done in
            defer { done() }
            do {
                var body = try snap(args)
                body["on_screen"] = window.occlusionState.contains(.visible)
                reply(body)
            } catch let failure as Failure {
                reply(["ok": false, "error": failure.message])
            } catch {
                reply(["ok": false, "error": "\(error)"])
            }
        }
    }

    static func snap(_ args: [String: Any]) throws -> [String: Any] {
        let path: String
        if let requested = args["path"] as? String {
            path = try validateOutputPath(requested, kind: .pngFile)
        } else {
            path = privateTemp("ghostty-snap-\(uniqueStamp()).png")
        }
        if args["raw"] as? Bool == true {
            // A terminal's own last frame, its whole grid, before any clipping.
            let view = try DebugCommands.surface(args["surface"] as? String)
            guard let contents = view.layer?.contents, isIOSurface(contents), let image = image(of: contents) else {
                throw Failure("surface has no frame")
            }
            try writePNG(image, to: path)
            return ["path": path, "size": [image.width, image.height]]
        }
        let window = try DebugCommands.window(args)
        // One pixel per point by default: sharp enough to read, cheap to look at.
        let image = try render(window, scale: scale(args, window, default: 1), crop: crop(args))
        try writePNG(image, to: path)
        return ["path": path, "size": [image.width, image.height], "terminals": lastSwapped]
    }

    // MARK: Recording

    static func record(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let window = try DebugCommands.window(args)
        let dir: String
        if let requested = args["dir"] as? String {
            dir = try validateOutputPath(requested, kind: .directory)
        } else {
            dir = privateTemp("ghostty-record-\(uniqueStamp())")
        }
        let recording = Recording(
            window: window,
            dir: dir,
            seconds: min((args["seconds"] as? NSNumber)?.doubleValue ?? 2, 30),
            fps: min((args["fps"] as? NSNumber)?.doubleValue ?? 30, 120),
            scale: scale(args, window, default: 0.5),
            crop: try crop(args),
            reply: reply)
        try FileManager.default.createDirectory(atPath: recording.dir, withIntermediateDirectories: true)
        rendering(window) { done in
            recording.onFinish = done
            recording.start()
        }
    }

    /// Captures a frame whenever a terminal presents one (its layer's contents
    /// change) and on a timer for everything else (SwiftUI animations), then
    /// scores how much each frame differs from the last, and flags frames that
    /// differ from both neighbours while the neighbours match: one-frame flashes.
    final class Recording {
        let window: NSWindow
        let dir: String
        let seconds: Double
        let fps: Double
        let scale: CGFloat
        let crop: CGRect?
        let reply: Reply

        private var observers: [NSKeyValueObservation] = []
        private var timer: Timer?
        private var scheduled = false
        private var started = Date()
        private var frames: [(t: Double, sample: [UInt8], trigger: String)] = []
        private var failures = 0
        private let writer = DispatchQueue(label: "ghostty.debug-record", qos: .utility)
        private static var retained: [ObjectIdentifier: Recording] = [:]

        static let maxFrames = 900

        init(window: NSWindow, dir: String, seconds: Double, fps: Double, scale: CGFloat,
             crop: CGRect?, reply: @escaping Reply) {
            self.window = window
            self.dir = dir
            self.seconds = min(max(seconds, 0.1), 30)
            self.fps = min(max(fps, 1), 120)
            self.scale = scale
            self.crop = crop
            self.reply = reply
        }

        var onFinish: (() -> Void)?

        func start() {
            Self.retained[ObjectIdentifier(self)] = self
            started = Date()
            observeNewLayers()
            timer = Timer.scheduledTimer(withTimeInterval: 1 / fps, repeats: true) { [weak self] _ in
                // Terminals that appeared since (a popup, the dock) get watched too.
                self?.observeNewLayers()
                self?.schedule("timer")
            }
            capture("start")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.finish() }
        }

        private var observed: [CALayer] = []

        private func observeNewLayers() {
            var layers: [CALayer] = DebugCommands.surfaces(in: window).compactMap(\.layer)
            func collect(_ layer: CALayer) {
                if DebugSnapshot.isIOSurface(layer.contents) { layers.append(layer) }
                layer.sublayers?.forEach(collect)
            }
            if let root = window.contentView?.layer { collect(root) }
            for layer in layers where !observed.contains(where: { $0 === layer }) {
                observed.append(layer)
                observers.append(layer.observe(\.contents) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.schedule("present") }
                })
            }
        }

        /// Captures at most once per run-loop pass however many layers changed.
        private func schedule(_ trigger: String) {
            guard timer != nil, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.scheduled = false
                self?.capture(trigger)
            }
        }

        private func capture(_ trigger: String) {
            guard timer != nil, frames.count < Self.maxFrames else { return }
            guard let image = try? DebugSnapshot.render(window, scale: scale, crop: crop) else {
                failures += 1
                return
            }
            let index = frames.count
            frames.append((Date().timeIntervalSince(started), Self.sample(image), trigger))
            let path = (dir as NSString).appendingPathComponent(String(format: "%04d.png", index))
            writer.async { try? DebugSnapshot.writePNG(image, to: path) }
        }

        private func finish() {
            timer?.invalidate()
            timer = nil
            observers.forEach { $0.invalidate() }
            observers = []
            observed = []
            onFinish?()
            onFinish = nil

            let diffs = frames.indices.map { $0 == 0 ? 0 : Self.difference(frames[$0 - 1].sample, frames[$0].sample) }
            var flashes: [[String: Any]] = []
            if frames.count >= 3 {
                for i in 1..<(frames.count - 1) {
                    let inbound = diffs[i], outbound = diffs[i + 1]
                    let across = Self.difference(frames[i - 1].sample, frames[i + 1].sample)
                    let score = min(inbound, outbound) - across
                    if min(inbound, outbound) > 0.02, across < 0.5 * min(inbound, outbound) {
                        flashes.append(["frame": i, "score": score, "t": frames[i].t])
                    }
                }
            }
            flashes.sort { ($0["score"] as? Double ?? 0) > ($1["score"] as? Double ?? 0) }
            let index: [[String: Any]] = frames.indices.map { i in
                ["frame": i, "t": (frames[i].t * 1000).rounded() / 1000,
                 "diff": (diffs[i] * 10000).rounded() / 10000, "trigger": frames[i].trigger]
            }
            let result: [String: Any] = [
                "dir": dir, "frames": frames.count, "seconds": seconds, "failures": failures,
                "hit_frame_cap": frames.count >= Self.maxFrames,
                "flashes": Array(flashes.prefix(20)),
                "biggest_changes": index.sorted { ($0["diff"] as? Double ?? 0) > ($1["diff"] as? Double ?? 0) }
                    .prefix(10).map { $0["frame"] ?? 0 },
            ]
            let dir = self.dir, reply = self.reply
            writer.async {
                var file = result
                file["index"] = index
                if JSONSerialization.isValidJSONObject(file),
                   let data = try? JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys]) {
                    try? DebugSnapshot.writePrivateFile(
                        data,
                        to: (dir as NSString).appendingPathComponent("index.json")
                    )
                }
                DispatchQueue.main.async {
                    reply(result)
                    Self.retained[ObjectIdentifier(self)] = nil
                }
            }
        }

        static let sampleWidth = 128, sampleHeight = 80, block = 8

        /// The frame shrunk to a small RGBA grid, for comparing frames.
        static func sample(_ image: CGImage) -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
            pixels.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: sampleWidth, height: sampleHeight, bitsPerComponent: 8,
                    bytesPerRow: sampleWidth * 4, space: DebugSnapshot.srgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                ctx.interpolationQuality = .medium
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
            }
            return pixels
        }

        /// How much the most changed 8x8 block of two samples differs, 0...1:
        /// a small flash scores high even when the rest of the frame is still.
        static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
            guard a.count == b.count, !a.isEmpty else { return 1 }
            var worst = 0
            for by in stride(from: 0, to: sampleHeight, by: block) {
                for bx in stride(from: 0, to: sampleWidth, by: block) {
                    var total = 0
                    for y in by..<(by + block) {
                        let row = (y * sampleWidth + bx) * 4
                        for i in row..<(row + block * 4) where i % 4 != 3 {
                            total += abs(Int(a[i]) - Int(b[i]))
                        }
                    }
                    worst = max(worst, total)
                }
            }
            return Double(worst) / Double(block * block * 3 * 255)
        }
    }
}
