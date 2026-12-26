import AppKit

extension Workspace {
    func toggleInspector() {
        guard !showingDirectoryPicker else { return }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            if runningGrid != nil {
                // A tile has no room for one, whatever its session's own view had open.
                openFromRunningGrid(pane)
                pane.inspectorState.reveal()
                return
            }
            if conductor.isDockedVisible {
                dismissConductor()
                // If Inspector was already open (just suppressed by docked Conductor),
                // dismissing Conductor reveals it without toggling it back off.
                if !pane.inspectorState.isOpen {
                    pane.inspectorState.toggle()
                }
                return
            }
            if makeRoomForPanel() {
                pane.inspectorState.reveal()
                return
            }
            // Likewise an open inspector hidden behind `/btw`: ⌘I brings it back.
            if pane.inspectorState.isOpen, pane.composer.btwDrawer.isOpen == true {
                pane.inspectorState.reveal()
                return
            }
            pane.inspectorState.toggle()
        }
    }

    /// Where the panel has no room beside the Board or Terminal, give this session the window.
    /// Its Restore button brings the rest back. False when there was room.
    @discardableResult
    func makeRoomForPanel() -> Bool {
        guard spaceLayout.visible.contains(.sessions),
              hidesPanel(sessionsWidth: proposedSessionsWidth(in: spaceLayout)) else { return false }
        spaceLayout.activate(.sessions)
        spaceLayout.maximize()
        // The other sessions of a split would take the room straight back.
        if sessionSplit.isSplit, !sessionSplit.zoomed { sessionSplit.toggleZoom() }
        sessionColumnsChanged()
        return true
    }

    /// Whether `tab` is what the reader sees beside `pane`: nothing else stands in its place.
    func isShowingPanel(_ tab: InspectorTab, of pane: SessionPane) -> Bool {
        MainActor.assumeIsolated {
            spaceLayout.visible.contains(.sessions) && runningGrid == nil && !conductor.isDockedVisible
                && !hidesPanel(sessionsWidth: proposedSessionsWidth(in: spaceLayout))
                && !pane.composer.btwDrawer.isOpen
                && pane.inspectorState.isOpen && pane.inspectorState.activeTab == tab
        }
    }

    /// Show a tab of the selected session's panel, or close the panel if it is the one showing.
    /// The browser starts if there is none, and keeps running once put away.
    func togglePanel(_ tab: InspectorTab) {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            let state = pane.inspectorState
            if isShowingPanel(tab, of: pane) {
                // Where new sessions start is about the lists, not a page or an app put away.
                if tab.isStage { state.close() } else { state.setOpenByUser(false) }
                // A page or app had the keyboard.
                if tab.isStage { pane.focusInput() }
                return
            }
            // It sits beside the conversation, so from the Board or Terminal go there first.
            if !spaceLayout.visible.contains(.sessions) { spaceLayout.activate(.sessions) }
            openFromRunningGrid(pane)
            dismissDockedConductorIfNeeded()
            makeRoomForPanel()
            if tab == .live { return pane.showLiveBrowser() }
            state.activeTab = tab
            if state.isOpen || tab.isStage { state.reveal() } else { state.setOpenByUser(true) }
        }
    }

    func selectInspectorTab(_ tab: InspectorTab) {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            makeRoomForPanel()
            pane.inspectorState.selectTab(tab)
        }
    }

    /// Select `pane` and show `tab` of its panel, clearing anything in its way.
    func showPanel(_ tab: InspectorTab, of pane: SessionPane) {
        MainActor.assumeIsolated {
            if let owner = otherOwner(of: pane) {
                pendingSelection.settle()
                WorkspaceController.focus(owner)
                return owner.showPanel(tab, of: pane)
            }
            if !includesProject(projectPath(for: pane)) {
                let target = revealProject(projectPath(for: pane))
                if target !== self {
                    pendingSelection.settle()
                    return target.showPanel(tab, of: pane)
                }
            }
            if showingDirectoryPicker { showingDirectoryPicker = false }
            if !spaceLayout.visible.contains(.sessions) { spaceLayout.activate(.sessions) }
            if runningGrid != nil { openFromRunningGrid(pane) } else { select(pane) }
            dismissDockedConductorIfNeeded()
            makeRoomForPanel()
            if sessionSplit.isSplit, !sessionSplit.zoomed, detailSize.width > 0,
               InspectorState.shouldUseOverlay(
                   containerWidth: sessionColumnWidth(of: pane.id, in: detailSize.width))
            {
                sessionSplit.toggleZoom()
                sessionColumnsChanged()
            }
            if pane.composer.btwDrawer.isOpen { pane.composer.closeBtw() }
            pane.inspectorState.selectTab(tab)
        }
    }

    func toggleInspectorExpanded() {
        guard !showingDirectoryPicker else { return }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            openFromRunningGrid(pane)
            dismissDockedConductorIfNeeded()
            pane.inspectorState.toggleExpanded()
        }
    }
}
