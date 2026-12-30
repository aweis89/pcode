---
name: ui-loop
description: See and drive the Pcode macOS app (app/macos/Pcode.xcodeproj, including the Swift workspace and its Ghostty shell split) while changing its UI. Use when working on the app's Swift code, popups, drawer, native composer or any pcode rendering inside the app, to snapshot windows, send keys and clicks, check selection and focus, and catch one-frame flicker yourself instead of asking the user to look.
---

# UI loop

The Pcode app (`app/macos/Pcode.xcodeproj`, built by `app/scripts/build.sh`) has
a debug socket (`app/macos/Sources/Ghostty/DebugSocket.swift`). Start
the app with `GHOSTTY_DEBUG_SOCKET=<path>` and `scripts/gdbg.py` can then read
and drive it:
- **What it gives you:** every terminal's frame, grid size, focus and text, plus
  view and layer trees, hit-testing, synthetic keys, clicks and drags,
  window snapshots and frame recordings.
- **No macOS permissions needed:** everything runs inside the app, so it works
  without Screen Recording or Accessibility. `screencapture` and `osascript`
  keystrokes fail in agent shells.
- **When it's off:** with the variable unset, the socket costs nothing.
- **The user's own Pcode.app:** Settings > Model Access opens the same socket
  at `~/.local/state/pcode/app-debug.sock` (View Only refuses input commands).
  Reach it with `gdbg.py --live`, or `pcode app-ui` (`--help` for the guide)
  from any agent. That app is the user's
  live session: look freely, but drive it only when asked, and test builds
  still get their own bundle ID and socket (`launch` refuses `--live`).

Before reporting a UI change as done, check the result yourself: snapshot it and
look at it with `read_file`, then drive the interaction that broke.

## Showing the result

Read this before editing: the old look is gone once you build over it.

- **Take the "before" from the unedited build, before your first edit.** A control
  added to an existing screen is a change to it, so it needs one too. If you
  missed it, build the base commit in another worktree; never pass off a state of
  the new build as "before".
- **Keep both alike:** the same window size, theme, content, focus and scroll
  position, and the same `snap --rect X Y W H --retina`. A whole window hides a
  small change.
- **Label what each side is.** `Before:` and `After:` mean the old and new build.
  Two states of one build are `Filter off:` and `Filter on:`. For options, use the
  current look as the same baseline each time.
- **A new screen is one picture, a click flow one video.**
- **Open the final files with `read_file` before you send them.** If one has a
  blank or black area, or an empty web view, check the running app another
  way (`views`, `layers`, a second `snap`) to learn whether the app or the capture
  is wrong. Never send it unexplained.

## Build, launch, look

```sh
# From the pcode repo (any worktree). A separate bundle ID keeps the user's
# Pcode.app untouched. Uses a fast incremental Debug build by default locally
# (pass --release for Release, or --clean for a full reset). Add
# GHOSTTY_SRC=<checkout> to try Zig patch work in progress (make app-patches-checkout).
# A fresh worktree needs its own Python host and debug client interpreter.
test -x .venv/bin/pcode || uv sync --locked
D=$(mktemp -d /tmp/pcode-ui.XXXXXX)
APP_NAME=PcodeMytest BUNDLE_ID=com.pcode.terminal.test${D##*.} app/scripts/build.sh --out "$D/PcodeMytest.app"

# Keep the state overrides local to the test app, not subsequent build/git commands.
g() { .venv/bin/python -I scripts/gdbg.py --socket "$D/app.sock" "$@"; }
(
  export XDG_STATE_HOME="$D/state" XDG_CONFIG_HOME="$D/config" PCODE_CONFIG_DIR="$D/config/pcode"
  export PCODE_HOST_DIR="$D/state/pcode/hosts" PCODE_SESSION_DIR="$D/state/pcode/sessions"
  export PCODE_COMMAND="$PWD/.venv/bin/pcode"
  g launch --app "$D/PcodeMytest.app" --log "$D/app.log"
)
g dump
g views --depth 0            # look for WorkspaceView
g snap "$D/window.png"       # then read_file the PNG
```

Don't launch `builds/current`: that is the user's app, which `make app`
replaces.

`launch` waits for a visible window, not a ready session. On a fresh launch,
first-run provider setup covers the project picker until a default model is
saved: write one to the test config's `preferences.json` before launch (or click
**Skip for Now**), then choose a throwaway project in the picker. Before judging session UI, verify
`g dump` shows `responder=ComposerTextView` with the composer focused,
or find `ComposerTextView` in `g views`. Zero terminal surfaces is normal
until you open the shell split (⌘J), which is a Ghostty surface `text -s ID`
can read.

Launching stays off the user's screen (`PCODE_BACKGROUND_LAUNCH=1`): the window
opens on the GUI Sandbox's hidden display and never takes focus (Restart Pcode keeps
it there too); `snap` and `record` still show it. Builds from before Dec 30, 2026 open
behind the user's windows instead: merge `master` first.
`launch --foreground` and `activate` take the user's screen or keyboard, so use them
only when a test can't work without, and tell the user first.

## Commands

| Goal | Command |
| --- | --- |
| Terminal text (what the user sees) | `text -s ID` (`--scope screen` for scrollback, `selection`) |
| Wait for a state instead of sleeping | `wait 'regex' -s ID --timeout 10` (`--absent` to wait for it to go) |
| Keys | `key ctrl+a backslash enter`, `key cmd+shift+]`, `type 'some text'` |
| Click / select | `click --cell COL ROW -s ID`, `drag --from-cell 2 3 --to-cell 30 3 -s ID` (replies with the selection) |
| Which view takes a click | `hit X Y` (window points from the top-left) |
| Clips, corner radii, shadows, colors | `layers` (SwiftUI clips via layers, so `views` won't show them) |
| Picture | `snap [path]`, `--crop -s ID`, `--rect X Y W H`, `--retina`, `--raw -s ID` (the terminal's whole grid, unclipped) |
| Flicker | `record --seconds 2` then read the flagged `flash` frames from its directory |

Surface IDs are the 8-character prefixes `dump` prints, and they change on every
launch. `--json` prints the raw reply.

## Traps

- **A covered window stops drawing.** Ghostty skips rendering a fully covered
  window, so only `snap` and `record` show it as it is now: they wake its
  terminals first. `dump` marks such a window `covered(not drawing)`. `text`
  reads terminal state, so it is always current.
- **Background windows lose the first click.** AppKit spends the first click on
  a background window activating it, so a real click there never reaches the
  terminal. The harness delivers clicks straight to the view under the pointer
  instead, which keeps focus with the user. Use `activate` when a test needs
  the real first-click path.
- **Snapshots are composited inside the app.** Window-server effects are
  missing: blur, vibrancy, backdrop layers and the window's own shadow. A selected
  sidebar row comes out solid black for (probably) the same reason. For
  those, the user has to look, or grant Screen Recording to the app you run in
  and use `screencapture -l <window number from dump>`.
- **Animated colors, shape paths and some masks show their end state.** `snap` and
  `record` follow a running Core Animation of opacity, position or transform, and
  roughly of size. Check anything else with `gui_launch` + `gui_record`.
- **`record` samples; it can miss frames.** It captures when a terminal
  presents a frame and on a timer (for SwiftUI animation and terminals that
  appear mid-recording), but each capture renders the whole window on the main
  thread, so presents that land during a capture are merged or lost, and the
  capturing slows the app it measures. A flagged flash is real; no flag is not
  proof of no flash. It stops at 900 frames (`hit_frame_cap` in the reply).
- **Synthetic clicks press buttons in a background window too**, but a split divider, a
  stock `NSSlider` or a right-click menu may ignore them or stay open: check with `snap`,
  and press `escape` or click elsewhere to clear it.
- **A synthetic click on an `NSTextView` hangs the app.** Its `mouseDown:` runs a
  selection-tracking loop that waits for a mouse-up the harness never sends, so
  the main thread blocks and every socket call times out (clicking the native
  composer does this). Don't click text views: a new pane's composer already
  has focus (check `responder=` in `dump`); `type` then `key enter`.
- **`type` is one key at a time and times out on long text.** Send a long
  prompt in chunks of a sentence or so.
- **Never `pkill -f 'pcode --host'` (or any broad pattern) to clean up.** It
  matches the user's own session hosts and kills their running turns. Kill the
  test app by its bundle path and its hosts by pattern-matching the throwaway
  workspace (`pgrep -f 'pcode.host .*--workspace /private/tmp/<yours>'`).
- **Keys assume a US layout.** Key codes are US ANSI; characters without a key
  are inserted as text.
- **The app build has its own traps**; see
  [dev/dependencies.md](../../../dev/dependencies.md) (Pcode.app build).
- **The workspace window ignores `--command`.** With workspace mode on (the
  default), the window starts each pane's host by running `$PCODE_COMMAND`,
  and `launch` passes your environment on. Run from inside a pcode session,
  that is the parent's own pcode, not your worktree's: check with
  `pgrep -fl bin/pcode`. Export `PCODE_COMMAND=<worktree>/.venv/bin/pcode`
  before `launch`.
- **A test app restores and attaches to the user's real sessions.** It reopens
  the sessions its bundle ID last had open and the hosts in the real hosts
  dir, and a native pane attaching marks them seen. Isolate every launch:
  export `XDG_STATE_HOME`, `XDG_CONFIG_HOME`, `PCODE_CONFIG_DIR`,
  `PCODE_HOST_DIR` and `PCODE_SESSION_DIR` pointing at a throwaway dir, run
  `defaults delete <your bundle id>`, and check `dump` shows only your window
  before typing.
- **Deleting a test app costs two minutes of a full core.** macOS rebuilds its
  Shortcuts index (`siriactionsd`) whenever a launched app's bundle goes away.
  Rebuild with `--out` to the same path instead of a new one per attempt, and
  delete your test apps once, together, at the end.
- **Native sheets are their own windows.** `/help`, `/status`, pickers and the
  model chooser are AppKit sheets: find its number in `dump` (0 or
  1) and pass it to `snap -w`; a plain `snap` shows only the main window.
- **Synthetic ⌘V doesn't paste** (not even text): test image paste with
  `/paste-image`, which takes the same save-and-insert path.
- **`make app-test` builds what it needs.** It builds the app and the
  `PcodeTests` bundle incrementally in one of the shared build slots, as do `app/scripts/build.sh --no-install` and local `--out` builds
  (pass `ONLY=FooTests` to run a single test class). You don't need to
  run `build.sh --no-install` before `make app-test`.
- **The preview model never plans, runs jobs or answers `/btw`.** Drive the
  task strip with `PCODE_DEBUG_PLAN_FILE=<json file>`, and the inspector's
  Activity tab with `PCODE_DEBUG_ACTIVITY_FILE=<json file>`: a list of
  `transcript.jsonl` records (`ToolStarted`, `ToolSummary`, `WorkerStatus`,
  with `parent_call_id` for nesting) that replaces the pane's sub-agents and
  commands whenever the file changes. Jobs and `/btw` need a real model.
- **The browser without a model:** `raw '{"cmd":"browser","action":"live_state"}'` reads
  the selected pane's browser; `live_open` with a relay's `chrome` and `control` URLs shows
  one. It only works on a `GHOSTTY_DEBUG_SOCKET` launch.
- **`snap` can show a blank web view.** WebKit draws in another process, and a
  window snapshot sometimes misses it.
- **Shared worktrees collide.** Another session may be building and
  relaunching in the same Ghostty worktree. Commit only your own paths
  (`git commit <paths>`, never `-a`), and use your own `APP_NAME`, bundle ID
  and socket path (`--socket`) so your relaunches don't kill its test runs.
