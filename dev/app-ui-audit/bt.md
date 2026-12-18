# Pcode.app UI Audit — Area `bt` (Browser, Board, Terminal, Settings)

## Browser

### Navigation failures (DNS / invalid host) silently revert to blank "Where to?" screen with no error page  [severity: high] [fixed 08b4ab21]
- Where: Browser tab -> click `+` New Tab -> type `https://nonexistent.invalid/` in address bar -> press Return (reproduced twice).
- Seen: After WebKit fails provisional navigation, no error page, banner, or message is shown. The typed URL is erased from the address bar, the tab remains titled "New Tab", and the view reverts to the blank "Where to?" start page (or silently stays on the prior page if navigating from an existing page).
- Expected: Display an in-tab error page explaining why the page could not be loaded (e.g., server not found), keep the attempted URL in the address bar so the user can fix typos, and offer a Retry button.
- Evidence: `tmp/ui-audit/shots/bt-2-nav-error-silent.png`
- Likely source: `PCodeBrowserTab+NavigationDelegate.swift:webView(_:didFailProvisionalNavigation:withError:)` and `webView(_:didFail:withError:)` (only call `syncNavigationState()` and `resolveNavigation(.failure(error))`, never store or render an error state; contrast with `PCodeBrowserPopupWindow.recordFailure(_:)`).

### Plain `http://` websites are blocked by App Transport Security and fail silently  [severity: high] [fixed 08b4ab21]
- Where: Browser tab -> type `http://neverssl.com/` or `http://httpforever.com/` -> press Return; also verified via `browser` RPC `navigate` to `http://example.com/`.
- Seen: Every non-localhost plain `http://` site fails to load. `browser navigate` to `http://example.com/` returns `"The resource could not be loaded because the App Transport Security policy requires the use of a secure connection."` In the UI, because provisional navigation errors are not rendered, the address bar is silently cleared and the tab stays on "Where to?". Both `http://neverssl.com/` and `http://httpforever.com/` return `HTTP/1.1 200 OK` from `curl`.
- Expected: A general-purpose web browser should set `NSAllowsArbitraryLoadsInWebContent` (or handle plain HTTP with a clear insecure-connection indicator/warning) rather than silently blocking all non-localhost `http://` URLs.
- Evidence: `tmp/ui-audit/shots/bt-3-http-ats-silent.png`
- Likely source: `app/macos` `Info.plist` (missing `NSAppTransportSecurity` / `NSAllowsArbitraryLoadsInWebContent`).

### Clicking `+` (New Tab) in Browser sidebar does not focus the address bar  [severity: medium] [fixed 08b4ab21]
- Where: Browser sidebar -> click `+` ("New tab") button at top-right of the Tabs header (reproduced repeatedly while opening 9 tabs).
- Seen: A new blank tab ("Where to? Search or enter a URL in the address bar.") opens, but window first responder remains `NSWindow`; the address bar is not focused. Typing immediately does nothing until the user explicitly clicks the address bar or presses ⌘L.
- Expected: Creating a new blank tab should immediately focus the address bar so the user can start typing a URL or search query.
- Evidence: `tmp/ui-audit/shots/bt-1-newtab-unfocused.png`
- Likely source: `PCodeBrowserWorkspace.swift:newContextualBrowserTab(beside:url:)` / `PCodeBrowserNavigator.swift:tabsHeader` (no address-bar focus request triggered on new blank tab).

### PDF floating control bar's Find text field placeholder is nearly invisible  [severity: medium] [fixed 08b4ab21]
- Where: Browser tab -> open a PDF URL (`https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf`) -> inspect the floating capsule toolbar at the bottom of the PDF viewer.
- Seen: Over a white PDF page in dark mode, the `.regularMaterial` capsule renders mid-gray (`~#7f7f7f`) and the plain `TextField("Find", ...)` placeholder renders almost the same mid-gray, making the Find input practically invisible (~1:1 contrast) while the adjacent `1 / 1` text and zoom icons are crisp white.
- Expected: The Find field and its placeholder should have clear visual contrast and an obvious input affordance (e.g., magnifying glass icon or subtle inner field background and high-contrast foreground/placeholder).
- Evidence: `tmp/ui-audit/shots/bt-5-pdf-bar.png`
- Likely source: `PCodeBrowserPDF.swift:PCodeBrowserPDFView.controlBar` (`.background(.regularMaterial, in: Capsule())` with `.textFieldStyle(.plain)` `TextField("Find", ...)`).

### Dark favicons (e.g. GitHub) are nearly invisible in dark mode sidebar and History  [severity: low] [confirmed]
- Where: Browser sidebar Tabs list and Browser Library > History with `https://github.com/pydantic/pydantic-ai` open.
- Seen: GitHub's black monochrome Octocat favicon blends directly into the dark sidebar and History list background with no light backing/contrast treatment, making the icon nearly invisible.
- Expected: Provide a subtle light pill/platter or luminance-aware tint for dark/monochrome favicons in dark mode (as Safari/Arc do) so favicons remain legible.
- Evidence: `tmp/ui-audit/shots/bt-4-sidebar-favicons-titles.png`
- Likely source: `PCodeBrowserNavigator.swift` / `PCodeBrowserHistoryTimeline.swift` favicon rendering.

### PDF tabs show only the hostname (`www.w3.org`) as title instead of the PDF filename  [severity: low] [confirmed]
- Where: Browser sidebar Tabs list and Find Browser Tab palette after opening `https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf`.
- Seen: Both the sidebar tab row and the Browser Palette display the tab title as `www.w3.org` (losing the filename `dummy.pdf`), even though Browser History displays the full path `w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf`.
- Expected: Display the PDF document title (from PDF metadata) or filename (`dummy.pdf`) as the tab title so multiple PDFs from the same host are distinguishable.
- Evidence: `tmp/ui-audit/shots/bt-4-sidebar-favicons-titles.png`
- Likely source: `PCodeBrowserTab.swift` / `PCodeBrowserPDF.swift` tab title fallback when `webView.title` is empty for PDF responses.

### Standalone Browser Window and main Browser toolbar have inconsistent controls and new-tab focus  [severity: low] [confirmed]
- Where: Compare `File > New Browser Window` vs Browser sidebar `+` New Tab in the main workspace window.
- Seen: In the standalone Browser Window, the Reload/Stop button sits outside to the left of the address bar (`< > ↻ [address]`) and opening a new tab automatically focuses `AddressFieldEditor`. In the main workspace Browser view, Reload/Stop sits inside the right edge of the address bar and clicking `+` New Tab leaves `first_responder = NSWindow`. Also, the Reload button remains enabled on blank New Tabs with no URL.
- Expected: Consistent toolbar layout and automatic address-bar focus across both browser surfaces; disable or hide Reload on blank tabs.
- Evidence: `tmp/ui-audit/shots/bt-1-newtab-unfocused.png`
- Likely source: `PCodeBrowserTitleBar.swift:addressField` vs `PCodeInspectorBrowserView.swift:toolbar` / `PCodeBrowserWindows.swift`.

## Board

### Failed task session stays stuck in "Running" with a spinner on the Board while sidebar shows error  [severity: high] [fixed 22e8f32b]
- Where: Task Board (`proj` throwaway repo initialized with `git init` and no commits yet) -> create a task (`"Fix login redirect"`) -> click `▶ Start` -> return to `View > Task Board`.
- Seen: Starting the task fails immediately with `session host failed: git worktree failed: fatal: invalid reference: main`, and the Sessions sidebar accurately moves it to `Needs You 1` with a red error dot. However, the Board places the card in `Running 1` with a spinning progress indicator and shows `● 1 running` in the Board header, staying stuck there indefinitely (re-verified >40s later after creating 15 more tasks).
- Expected: A task whose session host failed to launch should move to `Inbox` (Needs You) or display a clear failure/retry state rather than spinning indefinitely in `Running`.
- Evidence: `tmp/ui-audit/shots/bt-8-board-failed-stuck-running.png`, `tmp/ui-audit/shots/bt-9-board-start-failed-session.png`
- Likely source: `PCodeBoardView.swift` / `PCodeWorkspace.boardColumns(for:)` status-to-column mapping when a started task's session host exits with an error.

### New Task modal truncates "Default model" pill to "Default mo..." despite ample empty horizontal space  [severity: medium] [fixed 22e8f32b]
- Where: `File > New Task…` (or `+ New Task` button on Board).
- Seen: In the 480pt-wide New Task dialog, the model picker pill reads `Default mo... default ⌄` with roughly 120pt of unused space right beside it before `⏎ Add` and `Add Task`. Contrast with the Task Detail sheet, where the same pill renders `"Default model default ⌄"` cleanly without truncation.
- Expected: Do not clamp `PCodeTaskModelPill` to `maxWidth: 150` when the dialog row has plenty of room; let `"Default model"` display in full.
- Evidence: `tmp/ui-audit/shots/bt-6-board-newtask-model-trunc.png`
- Likely source: `PCodeTaskSheets.swift:126-128` (`PCodeTaskModelPill(...).frame(maxWidth: 150, alignment: .leading)`).

### Inline code pill in Task Detail sheet has clipped/missing right padding  [severity: low] [confirmed]
- Where: Task Board -> create a task with Markdown notes containing inline code (e.g. ``- Check **bold** and `inline code` ``) -> click the card to open the Task Detail sheet.
- Seen: The rounded background pill behind `inline code` has ~6pt of left padding before `i`, but zero right padding — the `e` of `code` sits flush against the right edge of the pill.
- Expected: Balanced horizontal padding on both sides of inline code spans in rendered task Markdown.
- Evidence: `tmp/ui-audit/shots/bt-7-board-inline-code-clip.png`
- Likely source: `PCodeSelectableProseView` / Markdown inline-code background drawing used by `PCodeTaskSheets.swift`.

### Board card preview displays raw Markdown syntax (`## Plan`) and filtered-out empty columns show misleading hints  [severity: low] [confirmed]
- Where: Task Board -> Backlog card with Markdown heading notes (`## Plan`), and `Filter cards...` typed as `item #15`.
- Seen: (1) Backlog card subtitle shows raw `## Plan` rather than stripped plain text. (2) While a search filter hides the active Running card, the `Running 0` column displays `"Drag a Backlog card here to start."` and the header drops the `● 1 running` indicator, making it look like no tasks are running rather than filtered out.
- Expected: Strip Markdown markers in single-line card previews, and show a filter-specific empty state (e.g., `"No matching cards"`) when a filter is active.
- Evidence: `tmp/ui-audit/shots/bt-10-board-filtered-empty-hint.png`
- Likely source: `PCodeBoardView.swift:filteredColumns` / `boardColumn` empty placeholder.

## Terminal

### Bottom-docked Terminal drawer has no header bar, CWD, close button, or undock control  [severity: medium] [fixed dd8d5601]
- Where: Terminal sidebar tab -> click the dock-to-bottom button (`[⬓]`) at top-right of the terminal header.
- Seen: The terminal docks into a bottom drawer (`104x9`) directly beneath the composer, but its entire header bar (`/tmp/pcode-audit/bt/proj`, pin, and dock toggle) disappears. The drawer has no visible close (`×`), undock/expand, or CWD indicator on the drawer itself, leaving users to discover the dimmed `[>_]` button in the main titlebar.
- Expected: Keep a compact header strip (or hover bar) with CWD, undock/split toggle, and close button on the bottom-docked terminal drawer.
- Evidence: `tmp/ui-audit/shots/bt-12-term-bottom-dock-no-header.png`
- Likely source: `PCodeWorkspaceView` / terminal drawer container when docked to bottom.

### Side-split Terminal has no close button, `View > Split with Terminal` disables itself, and `View > Show Terminal` does not toggle it off  [severity: medium] [fixed dd8d5601]
- Where: Sessions tab -> `View > Split with Terminal` -> attempt to close the split via `View > Split with Terminal` or `View > Show Terminal` or the terminal header.
- Seen: Once split beside the transcript, the terminal header only offers Pin and Dock-to-bottom (no `×` close button), `View > Split with Terminal` becomes disabled instead of acting as a toggle, and `View > Show Terminal` succeeds as a no-op leaving the split open.
- Expected: Provide a close button on the split terminal header and let `View > Split with Terminal` (or `View > Show Terminal`) toggle the split closed.
- Evidence: `tmp/ui-audit/shots/bt-13-term-split-padding-close.png`
- Likely source: `PCodeMenu.swift` / `PCodeWorkspaceView` terminal split toggle & header.

### Terminal grid has 0pt horizontal/bottom padding and `SurfaceDragSourceView` (`...`) overlaps row 0  [severity: low] [confirmed]
- Where: Terminal tab and side-split / bottom-docked Terminal (`term_basic.png`, `term_vim_real.png`, `term_split_menu.png`).
- Seen: (1) Terminal text runs flush (0pt inset) against the left and bottom rounded borders of the terminal card, misaligned with the ~10pt left inset of the CWD path header above it. (2) A centered `...` pill (`SurfaceDragSourceView [681, 61, 80, 12]`) floats directly over row 0 of the terminal grid, overlapping top-row terminal output even when only a single terminal surface is open.
- Expected: Give the terminal surface modest inner padding matching its header alignment, and place any drag handle in the header bar rather than overlapping row 0 of terminal text.
- Evidence: `tmp/ui-audit/shots/bt-14-term-drag-pill-overlap.png`, `tmp/ui-audit/shots/bt-13-term-split-padding-close.png`
- Likely source: Ghostty `SurfaceDragSourceViewRepresentable` / Pcode terminal container padding.

### `top` fails with `Error opening terminal: xterm-ghostty.` inside the built-in Terminal  [severity: low] [confirmed]
- Where: Terminal tab -> run `top`.
- Seen: `top` exits immediately with `Error opening terminal: xterm-ghostty.` (exit code 1). `TERM=xterm-ghostty` and `TERMINFO=.../PcodeAuditbt.app/Contents/Resources/terminfo` are set in the shell, so non-setuid apps like `vim` and `less` work, but macOS strips `TERMINFO` when launching setuid binaries like `/usr/bin/top`, which then cannot find `xterm-ghostty` in `/usr/share/terminfo`.
- Expected: Either install/fallback or document/handle `xterm-ghostty` terminfo for setuid macOS utilities like `top` (known macOS setuid + custom `TERMINFO` trap).
- Evidence: `tmp/ui-audit/shots/bt-11-term-top-terminfo-error.png`
- Likely source: Ghostty terminal environment (`TERM=xterm-ghostty` with bundle-local `TERMINFO`).

## Settings

### Settings reset sections use inconsistent wording and layout across tabs  [severity: low] [confirmed]
- Where: Settings (`780x580`) -> compare `Appearance` (scrolled bottom), `Keyboard Shortcuts` (scrolled bottom), and `Agents` (scrolled bottom).
- Seen: `Appearance` and `Keyboard Shortcuts` place a lone right-aligned `"Restore Defaults"` button inside an otherwise empty grouped card with no left label, whereas `Agents` places a titled row (`"Reset agent settings"` + `"Return every agent setting to its default."`) with a `"Reset Defaults"` button.
- Expected: Use consistent wording (`Restore Defaults` or `Reset Defaults`) and consistent row labeling across Settings tabs.
- Evidence: `tmp/ui-audit/shots/bt-16-settings-agents-bottom.png`, `tmp/ui-audit/shots/bt-17-settings-appearance-bottom.png`
- Likely source: `PCodeAppearanceSettingsPane.swift:147-153` vs `PCodeAgentsSettingsPane.swift:609-620`.

### Redundant section headers and mismatched picker/combo chrome in Settings  [severity: low] [confirmed]
- Where: Settings -> `General` (`Conductor`), `Agents` (`Usage`, `Limits`), and `Profiles` (`Profile`).
- Seen: (1) `Agents` repeats `"Usage"` as both section header and first row label; `Profiles` repeats `"Profile"` as both section header and first row label. (2) `Conductor > Model` and `Agents > Token budget` render a bordered right-aligned box with the `⌄` chevron outside the right border, visually inconsistent with adjacent borderless pickers (`Effort`, `Default`, `Keep Mac awake`). (3) Disabled toggles (`General > Power > Only while plugged in` when `Keep Mac awake` is `Off`) remain bright white and nearly indistinguishable from enabled toggles.
- Expected: Avoid duplicating the section title on the first row, align combo/picker chevron styling with neighboring controls, and give disabled toggles clear dimmed visual affordance.
- Evidence: `tmp/ui-audit/shots/bt-15-settings-general.png`, `tmp/ui-audit/shots/bt-16-settings-agents-bottom.png`
- Likely source: `PCodeGeneralSettingsPane.swift:107-115`, `PCodeAgentsSettingsPane.swift`.

---

## Covered

- **Browser**
  - Entry points: Sidebar top tab `Browser`, `View > Browser`, `File > New Browser Window`, `View > Find Browser Tab…` (Browser Palette), `View > Browser History` (Browser Library), per-session inspector browser (`Sessions` tab + `browser` raw command).
  - Public pages tested: `https://example.com`, `https://en.wikipedia.org/wiki/Roman_Empire` (long article, tables, images), `https://news.ycombinator.com`, `https://github.com/pydantic/pydantic-ai`, `https://developer.mozilla.org/en-US/docs/Web/HTML/Element/video`, `https://developer.mozilla.org/en-US/docs/Web/API/Window/open`, `https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf` (PDFKit viewer), `https://example.com/this-page-does-not-exist-404`, `https://nonexistent.invalid/`, `http://neverssl.com/`, `http://httpforever.com/`, `http://example.com/`, very long query-parameter URL, download URL (`https://httpbin.org/response-headers?Content-Disposition=attachment%3Bfilename%3Daudit-test.txt` -> triggered native `Save Download` sheet and toolbar Downloads icon).
  - Features exercised: Address bar URL entry vs Google search phrase & autocomplete dropdown, Back/Forward navigation (verified URL transitions between `example.com` and Wikipedia), 10+ simultaneous tabs in sidebar, tab switching (`cmd+N` and clicks), Browser Palette filtering (`github`, `Bookmark`), Browser History timeline & Clear History footer, Agent actions (`navigate`, `snapshot`, `click` with `@e1`, `scroll`, `screenshot`, `type` error handling on non-input element), trust prompt alert (`Always Allow` / `Allow Once`), agent blue active border & `"Clicking 'Learn more'"` pill + element highlight, `request_human` orange banner + `cancel_handoff`, narrow Browser toolbar at 500pt sidebar width, and coexistence beside transcript pane in Sessions tab.
- **Board**
  - Entry points: `View > Task Board`, `File > New Task…`.
  - Exercised: Empty state across all 4 columns (`Backlog`, `Running`, `Inbox`, `Done`), creating short-title, long-title (130 chars), and multi-line Markdown-notes tasks in throwaway project `proj`, opening Task Detail sheet (Markdown heading/bold/inline-code rendering), creating 17 Backlog cards and verifying vertical scrolling, `Filter cards...` live filtering, narrow layout (500pt sidebar collapsing empty lanes cleanly into vertical rails) and wide layout (auto-hide sidebar), and clicking `▶ Start` on a task in `proj`.
- **Terminal**
  - Entry points: Sidebar top tab `Terminal`, `View > Split with Terminal`, `View > Show Terminal`, bottom-docked terminal toggle.
  - Exercised: Verified shell opens in throwaway project `/tmp/pcode-audit/bt/proj` with working fish prompt; ran `ls -la`, ANSI foreground/background/bold `printf`, `seq 1 2000` (verified tail via `g text`), 230-char wrapped line, `top` (reproduced `xterm-ghostty` terminfo error), `vim` + `:q!`, `seq 1 100 | less` + `q`; drag selection via `g drag --from-cell 0 6 --to-cell 30 6` (`"total 0"`); resize reflow (`104x36` -> `76x36` -> `104x36`); bottom-docked drawer (`104x9`) and side split (`51x36`) beside transcript; focus transfer between terminal and `PCodeComposerTextView`.
- **Settings**
  - Visited and inspected top and scrolled bottom of all 10 tabs: `General`, `Appearance`, `Transcript`, `Editor`, `Keyboard Shortcuts`, `Profiles`, `Agents`, `Browser`, `Notifications`, `Language Servers` (including verifying LSP binary check transitions from `Checking...` to resolved paths / install hints).
  - Noted without enabling: `General > Model access to Pcode`, `Agents > GUI Sandbox`, and `Profiles > AI Logins`.

## Not driven

- **AppKit/macOS 26 tracking-loop controls**: Segmented pickers (Browser Library `Bookmarks | Pins & Favourites | Archive | History | Agent History`, Settings segmented controls), SwiftUI `.formStyle(.grouped)` pop-up `Picker`s (macOS 26 renders `_NSCoreHostingView` rather than `NSPopUpButton`, so `choose` did not match them), `PlatformSwitch` toggles in Settings, and SwiftUI `.sheet` buttons (`Edit`, `Delete`, `Mark Done` inside `SheetPresentationWindow`) — synthetic events cannot drive their tracking loops without activating the window. As a result, live Settings changes (theme/font/sidebar toggles) and Settings persistence across hide/reopen, as well as Board task editing/deleting/drag-between-columns and Browser Library Bookmarks `"This Project"` / `"All Projects"` save menu items, could not be interactively committed.
- **Key-window-gated menu items & local event monitors**: Because the audit app runs unactivated (`window_key: false`), `View > Increase/Decrease/Reset Font Size`, `View > Terminal Read-only`, `File > Close Window` (on auxiliary windows), and `NSEvent.addLocalMonitorForEvents` shortcuts (`⌘F` Find bar, `⌘L`, `⌘+`/`⌘-`) were disabled or bypassed by `DebugInput.deliverKey`.
- **Interactive web page popups (`window.open` / `target="_blank"`)**: Could not reliably trigger a real user-gesture `window.open` popup without executing arbitrary site JS or clicking into an out-of-process WebKit target.
- **Settings Search field**: Clicking it hits an `NSTextView` field editor, which hangs the app under synthetic clicks (known harness constraint).
