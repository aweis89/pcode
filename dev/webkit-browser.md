# The old built-in browser (removed)

Pcode.app had a browser of its own until December 2026: `WKWebView` tabs in a **Browser**
surface beside Sessions, Board and Terminal. It is gone from the code. The
[live browser](live-browser.md), a real Chrome shown in the session's side panel, replaced it.

**The last version that has it is the git tag `archive/webkit-browser`.**

## Why it went

- Sites treat `WKWebView` as second class: Google and others refuse sign-in, and there are no
  passkeys or Chrome extensions without rebuilding them here.
- The agent drove it through scripts injected into the page, which pages can see and break.
  Chrome's own protocol needs none of that.
- It was about 45,000 lines, about a fifth of the app, for something Chrome does better.

## What it had

Look here in the tag for each part, all in `app/macos/Sources` unless noted:

| Part | Where |
| --- | --- |
| Tabs, favourites, folders, archive, unloading | `BrowserRegistry`, `BrowserTab*`, `BrowserNavigator`, `GlobalBrowser` |
| Split pages, separate windows, picture in picture | `BrowserSplit*`, `BrowserWindows`, `WindowBrowser` |
| Address bar, palette, history, bookmarks, downloads | `BrowserAddressField`, `BrowserPalette`, `BrowserHistory*`, `BrowserBookmarks*`, `BrowserDownloads` |
| Ad blocking, dark mode, site permissions | `BrowserContentBlocking`, `BrowserFilterLists`, `BrowserAdaptiveDark`, `BrowserMediaPermissions` |
| WebKit extensions and the Bitwarden trial | `BrowserExtension*`, `Bitwarden*` |
| Password fill from `bw` and `op` | `CredentialProvider`, `InspectorBrowserStore+PasswordFill` |
| Agent control, hand-offs, trusted sites | `BrowserAgent*`, `BrowserAuthHandoff`, `InspectorBrowserStore+*`; `src/pcode/browser_pane.py`, `browser_workflows.py` |
| **Ask agent** panel | `BrowserAssistant*`; `src/pcode/browser_assistant.py` |
| **Fix in Project** (point at an element) | `BrowserPoint`, `BrowserFix` |
| Links from sessions, terminals and other apps | `SessionLinkRouting`, `OpenURLServer`; `src/pcode/open_url.py` |

Its user documentation is `docs/app/browser.md` in the tag. The design notes are there too:
`dev/agentic-browser-plan.md`, `dev/browser-passkeys.md`, `dev/browser-password-roadmap.md`
and `dev/login-benchmark.md`.

## Bringing it back

Read or reuse one part:

```sh
git show archive/webkit-browser:app/macos/Sources/BrowserPoint.swift
```

Run it as it was, in a worktree of its own (never `make install` from there):

```sh
git worktree add ../pcode-webkit archive/webkit-browser
```

To restore it on `master`, revert the commits that removed it, newest first. Their
subjects say "old built-in browser":

```sh
git log --oneline --grep="old built-in browser" archive/webkit-browser..master
```

The longer that waits, the more it conflicts, mostly in `Workspace.swift`,
`SpacePresentation.swift`, `WindowTitleBar.swift` and `CommandPalette.swift`.

## What is left behind

- **Saved data.** Tabs, history, cookies, downloads and extensions stay where they were, in
  `~/Library/Application Support/com.pcode.terminal/browser-*`, `~/Library/WebKit`,
  `~/.local/state/pcode/browser-*` and the `PCodeBrowser*` settings keys
  (`OldBrowserData.swift` has the full list). Deleting a profile still deletes its share
  (`OldBrowserData.Places.delete(profile:)`), **Settings > Profiles > Delete Old Browser Data…**
  deletes all of it (`OldBrowserData`), and the sandbox hides it from agents.
- **The chosen search engine** in `PCodeBrowserSettings` is still used by the live browser.
- **Spaces** share a file with the old favourites, bookmarks and archive
  (`browser-tabs-spaces.json`). `SpaceStore` writes those parts back untouched.
- **`allow_agent`**, a profile's opt-out from agent control, is no longer saved. If the
  browser returns, ask for that choice again instead of assuming yes.
- **`pcode open-url`** only tells old `open` shims, still on the `PATH` of terminals opened
  before the update, to use macOS instead.
- **Ghostty patch 0003** puts `PCODE_OPEN_SHIM_DIR` on the shell's `PATH`. Nothing sets it any
  more, so it does nothing. Drop it with the next change to the patches.
