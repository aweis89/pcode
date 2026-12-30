import AppKit
import QuartzCore

/// While a sent prompt is back in the composer, everything below it in the transcript is folded
/// into one chip: the prompt lands right above the composer, and what sending would leave behind
/// is put away. The chip shows it again, and so does giving up the edit.
struct EditFold {
    static let rowID = "edit-fold"

    let turnID: String
    /// The reader opened the chip: the rows show below it, and the edit goes on.
    var isExpanded = false
    /// The edit was sent. The rows stay away until the new branch replaces them.
    var isSent = false
    /// How far below the viewport's top the prompt was, to put it back there.
    var returnTop: CGFloat?
}

/// What the chip stands for.
struct EditFoldMark: Equatable {
    let laterTurns: Int
    let isExpanded: Bool

    var label: String {
        switch laterTurns {
        case 0: "Reply"
        case 1: "Reply and 1 later turn"
        default: "Reply and \(laterTurns) later turns"
        }
    }

    var tooltip: String { isExpanded ? "Fold what the edit would leave behind" : "Show what the edit would leave behind" }
}

// MARK: - The chip

final class EditFoldRowView: NSView, TranscriptRowHosting {
    static let rowHeight: CGFloat = 30
    private static let chipHeight: CGFloat = 24

    let itemKind: TranscriptItem.Kind = .editFold
    let chip = NSButton(title: "", target: nil, action: nil)
    let rules = [CALayer(), CALayer()]
    private var theme: TranscriptTheme?
    private var isRowHovered = false
    private var onToggle: (() -> Void)?

    var primaryTextView: TextKit2BlockView? { nil }
    var selectableTextLength: Int { 0 }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for rule in rules { layer?.addSublayer(rule) }
        chip.isBordered = false
        chip.wantsLayer = true
        chip.layer?.cornerRadius = Self.chipHeight / 2
        chip.layer?.cornerCurve = .continuous
        chip.layer?.borderWidth = 1
        chip.imagePosition = .imageTrailing
        chip.imageHugsTitle = true
        chip.target = self
        chip.action = #selector(toggle)
        addSubview(chip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func toggle() { onToggle?() }

    func setSelectedRange(_ range: NSRange?) {}

    func setHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        applyColors()
    }

    func resetForTranscriptReuse() {
        isRowHovered = false
        onToggle = nil
        for layer in [layer, chip.layer].compactMap({ $0 }) + rules { layer.removeAllAnimations() }
    }

    func configure(mark: EditFoldMark, width: CGFloat, theme: TranscriptTheme, onToggle: @escaping () -> Void) -> CGFloat {
        self.theme = theme
        self.onToggle = onToggle
        chip.attributedTitle = NSAttributedString(string: mark.label + "  ", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: theme.foreground.withAlphaComponent(0.82),
        ])
        chip.image = NSImage(
            systemSymbolName: mark.isExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
            accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        chip.contentTintColor = theme.accent
        chip.toolTip = mark.tooltip
        chip.setAccessibilityLabel("\(mark.label). \(mark.tooltip)")

        let chipWidth = min(width, ceil(chip.fittingSize.width) + 22)
        chip.frame = CGRect(
            x: floor((width - chipWidth) / 2), y: (Self.rowHeight - Self.chipHeight) / 2,
            width: chipWidth, height: Self.chipHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let gap: CGFloat = 10
        let ruleWidth = max(0, chip.frame.minX - gap)
        let middle = floor(Self.rowHeight / 2)
        // Each is anchored at the chip, which it grows out of.
        rules[0].anchorPoint = CGPoint(x: 1, y: 0.5)
        rules[1].anchorPoint = CGPoint(x: 0, y: 0.5)
        rules[0].frame = CGRect(x: 0, y: middle, width: ruleWidth, height: 1)
        rules[1].frame = CGRect(x: chip.frame.maxX + gap, y: middle, width: ruleWidth, height: 1)
        CATransaction.commit()
        applyColors()
        return Self.rowHeight
    }

    private func applyColors() {
        guard let theme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chip.layer?.backgroundColor = theme.accent.withAlphaComponent(isRowHovered ? 0.24 : 0.13).cgColor
            chip.layer?.borderColor = theme.accent.withAlphaComponent(isRowHovered ? 0.7 : 0.4).cgColor
            for rule in rules {
                rule.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.12 : 0.10).cgColor
            }
            CATransaction.commit()
        }
    }

    /// Swell into place as the rows arrive in it, glowing for a moment.
    fileprivate func pop(after delay: CFTimeInterval) {
        guard let layer = chip.layer, let theme else { return }
        let begin = CACurrentMediaTime() + delay
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = CATransform3D.shrinking(layer, to: 0.55, bringing: layer.middle, onto: layer.middle)
        spring.toValue = CATransform3DIdentity
        spring.stiffness = 340
        spring.damping = 17
        spring.duration = spring.settlingDuration
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = Motion.scaled(0.12)
        let glow = CABasicAnimation(keyPath: "backgroundColor")
        glow.fromValue = theme.accent.withAlphaComponent(0.65).cgColor
        glow.duration = Motion.scaled(0.6)
        glow.timingFunction = Motion.easeOut
        for (key, animation) in [("spring", spring), ("fade", fade), ("glow", glow)] {
            animation.beginTime = begin
            animation.fillMode = .backwards
            layer.add(animation, forKey: "pcode.edit.chip.\(key)")
        }
        for rule in rules {
            let grow = CABasicAnimation(keyPath: "transform.scale.x")
            grow.fromValue = 0
            grow.duration = Motion.scaled(0.36)
            grow.timingFunction = Motion.easeOutCubic
            grow.beginTime = begin
            grow.fillMode = .backwards
            rule.add(grow, forKey: "pcode.edit.rule")
        }
    }
}

private extension CALayer {
    var middle: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
}

private extension CATransform3D {
    /// `layer` scaled down with its own point `local` moved onto `target`, also given in the
    /// layer's coordinates. AppKit picks the anchor of a view's layer, so it is allowed for.
    static func shrinking(_ layer: CALayer, to scale: CGFloat, bringing local: CGPoint, onto target: CGPoint) -> CATransform3D {
        let anchor = CGPoint(x: layer.anchorPoint.x * layer.bounds.width, y: layer.anchorPoint.y * layer.bounds.height)
        let move = CGPoint(
            x: target.x - anchor.x - scale * (local.x - anchor.x),
            y: target.y - anchor.y - scale * (local.y - anchor.y))
        return CATransform3DScale(CATransform3DMakeTranslation(move.x, move.y, 0), scale, scale, 1)
    }
}

// MARK: - Folding

extension TranscriptDocumentView {
    /// Where the prompt ends up once the rows below it went or came back.
    private enum EditFoldLanding {
        /// At the bottom, right above the composer.
        case composer
        /// This far below the viewport's top.
        case top(CGFloat)
        /// Where it is, this far below the viewport's top, even if that takes extra room above.
        case still(CGFloat)
        /// Wherever this other row, that far below the viewport's top, stays where it is.
        case beside(row: String, CGFloat)
    }

    /// Mark the prompt that is back in the composer to be changed, until the edit is over, and
    /// fold what is below it. Not while a turn runs: its output must stay in sight.
    func setEditingTurn(_ turnID: String?) {
        guard menus.editingTurnID != turnID else { return }
        menus.editingTurnID = turnID
        invalidateTurnActionRowStates()
        guard let turnID else {
            if let fold = editFold, !fold.isSent { endEditFold(returningTo: fold.returnTop) }
            return
        }
        if editFold?.turnID == turnID {  // Sent and refused: the edit goes on.
            editFold?.isSent = false
            return
        }
        guard !isTurnLive, !menus.treeSnapshot.isBusy else { return }
        // With no rows yet, they fold as they load.
        guard items.isEmpty || editedPromptIndex(of: turnID) != nil else { return }
        let top = editedPromptIndex(of: turnID).map(screenTop(ofRow:))
        // Find reads what is below, so with it up the chip comes open.
        let landing = isFinding ? top.map(EditFoldLanding.still) : nil
        changeEditFold(landing: landing ?? .composer) {
            editFold = EditFold(turnID: turnID, isExpanded: isFinding, returnTop: top)
        }
    }

    /// The edit was sent: its end no longer brings the rows back, as they are about to go.
    func editWasSent() { editFold?.isSent = true }

    /// The edit is over without a new branch. Its rows come back.
    func releaseSentEdit() {
        guard let fold = editFold, fold.isSent else { return }
        endEditFold(returningTo: fold.returnTop)
    }

    /// A turn started by itself (a waiting message, a worker's report). Its output has to be in
    /// the transcript, below the prompt, which stays where it is.
    ///
    /// The composer can hear that a sent edit is running before the transcript has the new
    /// branch, so a sent one waits for that, or for a turn after the old rows (`evenIfSent`).
    func endEditFoldForLiveTurn(evenIfSent: Bool = false) {
        guard let fold = editFold, evenIfSent || !fold.isSent, !isReloadingHistory,
              let index = editedPromptIndex(of: fold.turnID) else { return }
        changeEditFold(landing: .still(screenTop(ofRow: index)), animated: false) { editFold = nil }
    }

    /// Whether the rows below the edited prompt are put away now.
    var hidesRowsBelowEdit: Bool {
        guard let editFold, !editFold.isExpanded else { return false }
        return itemIndexByID[EditFold.rowID] != nil
    }

    func toggleEditFold() {
        guard let fold = editFold, let index = editedPromptIndex(of: fold.turnID) else { return }
        if fold.isExpanded {
            let top = screenTop(ofRow: index)
            // Find can't read what is put away.
            if isFinding { (enclosingScrollView as? TranscriptScrollView)?.isFindBarVisible = false }
            changeEditFold(landing: .composer) {
                editFold?.isExpanded = false
                editFold?.returnTop = top
            }
        } else {
            changeEditFold(landing: .top(fold.returnTop ?? screenTop(ofRow: index))) { editFold?.isExpanded = true }
        }
    }

    /// Something asked for a row that is put away: open the chip, without a show.
    func showRowsBelowEdit(for isWanted: (TranscriptItem) -> Bool) {
        guard hidesRowsBelowEdit, let fold = editFold, let index = editedPromptIndex(of: fold.turnID),
              let prompt = rawItems.firstIndex(where: { $0.id == items[index].id }),
              rawItems[(prompt + 1)...].contains(where: isWanted) else { return }
        changeEditFold(landing: .still(screenTop(ofRow: index)), animated: false) { editFold?.isExpanded = true }
    }

    /// The whole transcript is being replaced, and laid out anew after this. The edit's fold is
    /// done once its prompt is gone. No rows at all are the new branch of a first prompt that was
    /// sent; otherwise they are only on their way.
    func editFoldRowsReplaced(by rows: [TranscriptItem]) {
        layoutEngine.topPadding = Self.baseTopPadding
        guard let fold = editFold, fold.isSent || !rows.isEmpty,
              !rows.contains(where: { $0.isMainTurnPrompt && $0.turnID == fold.turnID }) else { return }
        editFold = nil
    }

    /// Bring the result under the rows, and the room above them, in line with what is put away.
    func refitEditFold() {
        let hidesResult = isTurnLive || hidesRowsBelowEdit
        if let footer = resultFooterView, footer.isHidden != hidesResult {
            footer.isHidden = hidesResult
            updateFooterLayout()
        }
        fitEditFoldRoom()
    }

    /// An early prompt has too little above it to reach the composer: room above pushes it down.
    /// Returns whether that changed.
    @discardableResult
    func fitEditFoldRoom() -> Bool {
        guard hidesRowsBelowEdit, let scrollView = enclosingScrollView else { return false }
        let old = layoutEngine.topPadding
        let content = layoutEngine.totalHeight - (old - Self.baseTopPadding)
        let room = TranscriptViewport(scrollView).unobstructedHeight - content
        layoutEngine.setTopPadding(Self.baseTopPadding + max(0, room))
        return abs(layoutEngine.topPadding - old) > 0.5
    }

    /// The window, the composer or a row's height changed.
    func refitEditFoldRoom() {
        guard following.followsBottom, fitEditFoldRoom() else { return }
        settleAtTrueBottom()
    }

    /// Room that kept a prompt still (`EditFoldLanding.still`) goes once it is out of sight.
    func dropSpareTopRoom() {
        let spare = layoutEngine.topPadding - Self.baseTopPadding
        guard spare > 0, editFold == nil, let scrollView = enclosingScrollView,
              clipOriginY + TranscriptViewport(scrollView).topInset >= layoutEngine.topPadding else { return }
        layoutEngine.setTopPadding(Self.baseTopPadding)
        applyDocumentHeight(
            layoutEngine.totalHeight, scrollOriginDelta: -spare, pinIfNeeded: following.followsBottom,
            allowSmoothGlide: false, pinnedShiftAbove: -spare)
        mountViews(in: pcodeClipViewportRect)
    }

    func invalidateTurnActionRowStates() {
        var invalidated = false
        for item in items {
            switch item.payload {
            case .prompt, .answerActions:
                if appliedStates.removeValue(forKey: item.id) != nil {
                    invalidated = true
                }
            case .prose(_, _, _, let showCopy, _, _):
                if showCopy, appliedStates.removeValue(forKey: item.id) != nil {
                    invalidated = true
                }
            default:
                break
            }
        }
        if invalidated, !isReloadingHistory {
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// The last step of a projection: put the chip under the edited prompt, in place of the rows
    /// there. Returns the first row this changed.
    func foldRowsBelowEdit(in rows: inout [TranscriptItem]) -> Int? {
        guard let editFold,
              let index = rows.firstIndex(where: { $0.isMainTurnPrompt && $0.turnID == editFold.turnID }),
              index + 1 < rows.count else { return nil }
        let below = (index + 1)..<rows.count
        let mark = EditFoldMark(
            laterTurns: rows[below].count { $0.isMainTurnPrompt }, isExpanded: editFold.isExpanded)
        let chip = TranscriptItem(id: EditFold.rowID, payload: .editFold(mark), spacingAfter: 14, revision: 0)
        rows.replaceSubrange(editFold.isExpanded ? below.lowerBound..<below.lowerBound : below, with: [chip])
        return below.lowerBound
    }

    private func editedPromptIndex(of turnID: String) -> Int? {
        items.firstIndex { $0.isMainTurnPrompt && $0.turnID == turnID }
    }

    private var clipOriginY: CGFloat { enclosingScrollView?.contentView.bounds.origin.y ?? 0 }

    private func screenTop(ofRow index: Int) -> CGFloat { layoutEngine.entries[index].yOffset - clipOriginY }

    private func endEditFold(returningTo top: CGFloat?, animated: Bool = true) {
        guard let fold = editFold else { return }
        if fold.isExpanded {  // Only the chip goes; the reader may be anywhere in the rows.
            return changeEditFold(landing: landingInPlace, animated: false) { editFold = nil }
        }
        let landing = (top ?? editedPromptIndex(of: fold.turnID).map(screenTop(ofRow:))).map(EditFoldLanding.top)
        changeEditFold(landing: landing ?? .composer, animated: animated) { editFold = nil }
    }

    /// The first row in sight, other than the chip, stays put; so does a view at the bottom.
    private var landingInPlace: EditFoldLanding {
        guard !following.followsBottom, let clip = enclosingScrollView?.contentView.bounds else { return .composer }
        let visible = layoutEngine.visibleRange(in: clip)
        guard let index = visible.first(where: { items[$0].id != EditFold.rowID }) else { return .composer }
        return .beside(row: items[index].id, screenTop(ofRow: index))
    }

    private func changeEditFold(landing: EditFoldLanding, animated: Bool = true, _ change: () -> Void) {
        flushPendingProjection()
        let turnID = editFold?.turnID ?? menus.editingTurnID
        let hid = hidesRowsBelowEdit
        let wasShown = editFold.map { _ in itemIndexByID[EditFold.rowID] != nil } ?? false
        clearActiveFoldGhostLayers()
        let start = animated ? captureEditFoldMotion(of: turnID) : nil
        change()
        reprojectForEditFold()
        guard hid != hidesRowsBelowEdit || wasShown != (itemIndexByID[EditFold.rowID] != nil) else { return }

        layoutEngine.setTopPadding(Self.baseTopPadding)
        refitEditFold()
        updateFooterLayout()
        land(landing, turnID: turnID)
        if let start, let turnID { play(from: start, turnID: turnID) }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    private func land(_ landing: EditFoldLanding, turnID: String?) {
        guard let scrollView = enclosingScrollView else { return }
        switch landing {
        case .composer:
            fitEditFoldRoom()
            scrollToBottomAndPin()
            refitEditFoldRoom()  // Its rows are measured now.
        case .top(let top), .still(let top), .beside(_, let top):
            var row = turnID.flatMap(editedPromptIndex(of:))
            if case .beside(let id, _) = landing { row = itemIndexByID[id] }
            guard let index = row else { return }
            unpinFromBottom()
            // Mounting measures the rows that came back, which can make room to scroll further.
            for _ in 0..<2 {
                let lacking = top - TranscriptViewport(scrollView).topInset - layoutEngine.entries[index].yOffset
                if case .still = landing, lacking > 0 {
                    layoutEngine.setTopPadding(layoutEngine.topPadding + lacking)
                }
                applyDocumentHeight(
                    layoutEngine.totalHeight, scrollOriginDelta: 0, pinIfNeeded: false, allowSmoothGlide: false)
                scrollClip(toY: layoutEngine.entries[index].yOffset - top, in: scrollView)
                mountViews(in: pcodeClipViewportRect)
            }
            refreshJumpToBottomVisibility()
        }
    }

    // MARK: The show

    /// Where things were on screen (from the viewport's top) before the fold changed.
    private struct EditFoldMotion {
        var promptTop: CGFloat
        var chipFrame: CGRect?
        /// The rows below the prompt, as pictures, top to bottom.
        var rows: [EditFoldPicture] = []
        /// The rows above it. AppKit draws none that end up out of sight, so their pictures
        /// make the trip for them.
        var above: [String: EditFoldPicture] = [:]
    }

    /// The part of a row that was in sight, and where.
    private typealias EditFoldPicture = (layer: CALayer, frame: CGRect)

    private func picture(of view: NSView, in viewport: CGRect) -> EditFoldPicture? {
        // Only that part: a long answer would be an enormous picture.
        let part = view.convert(viewport, from: self).intersection(view.bounds)
        guard part.width > 1, part.height > 1,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: part) else { return nil }
        view.cacheDisplay(in: part, to: bitmap)
        let layer = CALayer()
        layer.contents = bitmap.cgImage
        layer.contentsScale = window?.backingScaleFactor ?? 2
        return (layer, convert(part, from: view).offsetBy(dx: 0, dy: -viewport.minY))
    }

    private func captureEditFoldMotion(of turnID: String?) -> EditFoldMotion? {
        let turnID = turnID ?? ""
        guard window != nil, !Motion.appKitReduceMotion, let scrollView = enclosingScrollView,
              let index = editedPromptIndex(of: turnID) else { return nil }
        let viewport = scrollView.contentView.bounds
        var motion = EditFoldMotion(promptTop: screenTop(ofRow: index))
        if let chip = mountedViews[EditFold.rowID] {
            motion.chipFrame = chip.frame.offsetBy(dx: 0, dy: -viewport.minY)
        }
        for item in items[..<index] {
            motion.above[item.id] = mountedViews[item.id].flatMap { picture(of: $0, in: viewport) }
        }
        guard !hidesRowsBelowEdit else { return motion }
        var below: [NSView] = items[(index + 1)...].compactMap { $0.id == EditFold.rowID ? nil : mountedViews[$0.id] }
        if let footer = resultFooterView, !footer.isHidden, resultFooterHeight > 0 { below.append(footer) }
        motion.rows = below.compactMap { picture(of: $0, in: viewport) }
        return motion
    }

    private func play(from start: EditFoldMotion, turnID: String) {
        guard let index = editedPromptIndex(of: turnID), mountedViews[items[index].id] != nil else { return }
        let origin = clipOriginY
        let glide = Motion.scaled(Motion.editFoldDuration)

        // The prompt and all above it travel as one piece.
        let shift = start.promptTop - screenTop(ofRow: index)
        for item in items[...index] {
            mountedViews[item.id]?.layer?.glideRow(
                from: shift, limit: .infinity, duration: glide, timing: Motion.editFoldTiming)
        }

        let sight = enclosingScrollView?.contentView.bounds ?? .zero
        let leaving = start.above.filter { mountedViews[$0.key]?.frame.intersects(sight) != true }.values
        if !leaving.isEmpty {
            let group = CALayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for row in leaving {
                row.layer.frame = row.frame.offsetBy(dx: 0, dy: origin - shift)
                group.addSublayer(row.layer)
            }
            CATransaction.commit()
            showGhost(group) {
                group.glideRow(from: shift, limit: .infinity, duration: glide, timing: Motion.editFoldTiming)
            }
        }

        let chip = mountedViews[EditFold.rowID] as? EditFoldRowView
        if let chip, hidesRowsBelowEdit {
            tuck(start.rows, into: CGPoint(x: chip.frame.midX, y: chip.frame.midY), origin: origin)
            if let old = start.chipFrame {
                chip.layer?.glideRow(
                    from: old.minY + origin - chip.frame.minY, limit: .infinity, duration: glide,
                    timing: Motion.editFoldTiming)
            }
            chip.pop(after: glide * 0.5)
        } else if let source = start.chipFrame {
            chip?.layer?.glideRow(
                from: source.minY + origin - (chip?.frame.minY ?? 0), limit: .infinity, duration: glide,
                timing: Motion.editFoldTiming)
            let below = items[(index + 1)...].compactMap { $0.id == EditFold.rowID ? nil : mountedViews[$0.id] }
            untuck(
                (below + [resultFooterView].compactMap { $0 }).filter { !$0.isHidden && $0.frame.intersects(pcodeClipViewportRect) },
                from: CGPoint(x: source.midX, y: source.midY + origin))
        }
    }

    /// How small the sheet of rows is as it goes into the chip, or comes out of it.
    private static let editFoldScale: CGFloat = 0.05

    /// Draw the pictured rows into the chip as one sheet. Its top keeps to the prompt's bottom
    /// all the way, as both move on the same curve.
    private func tuck(_ rows: [EditFoldPicture], into target: CGPoint, origin: CGFloat) {
        guard let first = rows.first else { return }
        let area = rows.reduce(first.frame) { $0.union($1.frame) }
        let sheet = CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheet.anchorPoint = CGPoint(x: 0.5, y: 0)
        sheet.bounds = CGRect(origin: .zero, size: area.size)
        sheet.position = target
        sheet.opacity = 0
        sheet.zPosition = -1
        for row in rows {
            row.layer.frame = row.frame.offsetBy(dx: -area.minX, dy: -area.minY)
            sheet.addSublayer(row.layer)
        }
        CATransaction.commit()

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = CGPoint(x: area.midX, y: area.minY + origin)
        move.toValue = target
        let shrink = CABasicAnimation(keyPath: "transform.scale")
        shrink.fromValue = 1
        shrink.toValue = Self.editFoldScale
        showGhost(sheet) {
            sheet.add(Self.editFoldGroup([move, shrink], fading: [1, 1, 0]), forKey: "pcode.edit.tuck")
        }
    }

    /// Show `ghost` behind the rows for as long as what `animate` adds to it runs.
    private func showGhost(_ ghost: CALayer, animate: () -> Void) {
        guard let host = layer else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            ghost.removeFromSuperlayer()
            self?.activeFoldGhostLayers.removeAll { $0 === ghost }
        }
        host.insertSublayer(ghost, at: 0)
        activeFoldGhostLayers.append(ghost)
        animate()
        CATransaction.commit()
    }

    /// The way back: the rows grow out of where the chip was, as one sheet.
    private func untuck(_ views: [NSView], from source: CGPoint) {
        guard let first = views.first else { return }
        let area = views.reduce(first.frame) { $0.union($1.frame) }
        let scale = Self.editFoldScale
        for view in views {
            guard let layer = view.layer else { continue }
            let corner = CGPoint(
                x: source.x + scale * (view.frame.minX - area.midX), y: source.y + scale * (view.frame.minY - area.minY))
            let grow = CABasicAnimation(keyPath: "transform")
            grow.fromValue = CATransform3D.shrinking(
                layer, to: scale, bringing: .zero, onto: view.convert(corner, from: self))
            grow.toValue = CATransform3DIdentity
            layer.add(Self.editFoldGroup([grow], fading: [0, 1, 1]), forKey: "pcode.edit.untuck")
        }
    }

    private static func editFoldGroup(_ animations: [CAAnimation], fading opacities: [Float]) -> CAAnimationGroup {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = opacities
        fade.keyTimes = opacities.first == 0 ? [0, 0.35, 1] : [0, 0.65, 1]
        let group = CAAnimationGroup()
        group.animations = animations + [fade]
        group.duration = Motion.scaled(Motion.editFoldDuration)
        group.timingFunction = Motion.editFoldTiming
        return group
    }

    // MARK: Expanded groups

    func animateExpandedGroupChildren(_ childIDs: [String]) {
        let timing = Motion.easeOutCubic
        for (idx, childID) in childIDs.prefix(12).enumerated() {
            guard let view = mountedViews[childID], let viewLayer = view.layer else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0

            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = -6.0
            slide.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [fade, slide]
            group.duration = Motion.scaled(Motion.chevronDuration)
            group.beginTime = CACurrentMediaTime() + Double(idx) * Motion.scaled(0.012)
            group.timingFunction = timing
            group.fillMode = .backwards
            viewLayer.add(group, forKey: "pcode.group.childReveal")
        }
    }
}
