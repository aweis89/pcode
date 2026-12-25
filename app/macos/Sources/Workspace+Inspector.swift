import AppKit

extension Workspace {
    func toggleInspector() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !browser.presentation.isPoppedOut {
            MainActor.assumeIsolated { browser.dismiss() }
            return
        }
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

    func selectInspectorTab(_ tab: InspectorTab) {
        guard !showingDirectoryPicker, let pane = selectedPane else { return }
        if showingGlobalBrowser && !browser.presentation.isPoppedOut {
            MainActor.assumeIsolated { browser.dismiss() }
        }
        MainActor.assumeIsolated {
            dismissDockedConductorIfNeeded()
            pane.inspectorState.selectTab(tab)
        }
    }

    func toggleInspectorExpanded() {
        guard !showingDirectoryPicker else { return }
        if showingGlobalBrowser && !browser.presentation.isPoppedOut {
            MainActor.assumeIsolated { browser.dismiss() }
            return
        }
        guard let pane = selectedPane else { return }
        MainActor.assumeIsolated {
            openFromRunningGrid(pane)
            dismissDockedConductorIfNeeded()
            pane.inspectorState.toggleExpanded()
        }
    }
}
