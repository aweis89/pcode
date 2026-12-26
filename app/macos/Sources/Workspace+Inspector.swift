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
            // Likewise an open inspector hidden behind `/btw`: ⌘I brings it back.
            if pane.inspectorState.isOpen, pane.composer.btwDrawer.isOpen == true {
                pane.inspectorState.reveal()
                return
            }
            pane.inspectorState.toggle()
        }
    }

    /// Whether `tab` is what the reader sees beside `pane`: nothing else stands in its place.
    func isShowingPanel(_ tab: InspectorTab, of pane: SessionPane) -> Bool {
        MainActor.assumeIsolated {
            spaceLayout.visible.contains(.sessions) && runningGrid == nil && !conductor.isDockedVisible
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
            if tab == .live { return pane.showLiveBrowser() }
            state.activeTab = tab
            if state.isOpen || tab.isStage { state.reveal() } else { state.setOpenByUser(true) }
        }
    }

    func selectInspectorTab(_ tab: InspectorTab) {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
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
