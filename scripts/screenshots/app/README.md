# Pcode.app screenshots

Retina screenshots of the macOS app for the public docs
(`docs/assets/screenshots/app/`), captured from an isolated test build showing
only fictional demo content (`acme-api`, `acme-web`, `acme-infra`). Nothing here
touches your own Pcode.app, its sessions, or its logins.

## How to regenerate

1. **Build the isolated test app** (once per Swift UI change; safe alongside a
   running Pcode.app):

   ```sh
   APP_NAME=PcodeDocshots BUNDLE_ID=com.pcode.terminal.docshots \
     app/scripts/build.sh --out /tmp/pcode-docshots/PcodeDocshots.app
   ```

2. **Capture the full dark and light sets** (stay off the keyboard/mouse while
   it runs — the test window must stay frontmost and active for live rendering
   and synthetic SwiftUI clicks):

   ```sh
   .venv/bin/python scripts/screenshots/app/shots.py capture
   .venv/bin/python scripts/screenshots/app/shots.py capture --light
   .venv/bin/python scripts/screenshots/app/shots.py quit
   ```

   Each `capture` pass runs its own clean `setup` under `/tmp/pcode-appshots`,
   drives the isolated app in the foreground, captures the native workspace at
   `@2x` resolution, and losslessly optimizes the PNGs with Pillow. The CSV
   review scene captures the default Sub-agent Overview before opening Activity.

`setup` wipes the demo home and stops the app using it. If another session may be
running this, take your own of everything: build with your own `BUNDLE_ID` and `--out`,
then set `DOCSHOTS_ROOT` (a new folder under `/tmp`), `DOCSHOTS_BUNDLE_ID` and
`DOCSHOTS_APP` for every `shots.py` command.

## What is real vs. faked

- **Real:** Pcode.app's SwiftUI and AppKit rendering, real `pcode` session
  hosts, real tool execution (`read_file`, `grep`, `edit_file`, `write_file`,
  `shell`, `write_plan`, `delegate_task`, background jobs), real git diffs in
  the `acme-api` demo repo, real Task Board store, and real full-text session search
  (`--history-search-serve`).
- **Scripted / faked (`launcher.py` + `script.py`):**
  - Model responses, titles, and Conductor summaries come from
    `script.TURNS` / `script.TITLES` via `pcode.agent.resolve_model` and
    `pcode.antigravity.antigravity_model`.
  - The model picker catalog (`pcode.models.model_catalog`) is narrowed to 7
    curated models across Claude Code, OpenAI Codex, and Antigravity so all
    three providers fit together in one picker frame.
  - The Plan Usage panel and title-bar gauge answer `--usage-json` from
    fictional fixtures in `script.USAGE` (with `dev@acme.example`).
  - Settings > Profiles answers `--profile-auth status` with fictional signed-in
    statuses for Claude, OpenAI Codex, and Antigravity.

## GUI Sandbox demo video

`docs/assets/videos/gui-sandbox-demo.mp4` is a recording, made with the sandbox, of a demo
copy of Pcode in which a scripted session fixes `checkout/Checkout.swift`. In that inner
session the edits and builds are real. Its `gui_*` calls are answered from `checkout/media`
(`launcher.install_gui_sandbox`), which was itself recorded beforehand with the real tools, doing
the same clicks in the app before and after the fix.

1. Only if the checkout app changes: `checkout/build.sh before /tmp/x` and `after`, then in a
   Pcode session launch each, `gui_record` typing SAVE25 and pressing Apply, and replace
   `checkout/media` (stills from the last frame, cropped to the window).
2. Build a copy of Pcode with its own `BUNDLE_ID` and `--out`, set `DOCSHOTS_ROOT`,
   `DOCSHOTS_BUNDLE_ID` and `DOCSHOTS_APP`, and run `sandbox_demo.py setup`. Wait for it: it stops
   any copy already running.
3. `gui_launch` the `run` script it prints, open `$DOCSHOTS_ROOT/acme-shop`, start `gui_record`,
   and send `script.SANDBOX_PROMPT`. Drive the slider and the player with `scripts/gdbg.py
   --socket $DOCSHOTS_ROOT/app-debug.sock`, so no click marks land on the video.
4. Cut it with ffmpeg: crop to the transcript, and speed up the part where the agent works.

## Traps encountered

- **Foreground required:** Hidden windows (`PCODE_BACKGROUND_LAUNCH=1`) pause
  live transcripts, freeze animations mid-frame, and ignore synthetic SwiftUI
  clicks (`DebugInput.swift` checks `NSApp.isActive && window.isKeyWindow`).
- **Light mode under macOS Dark Mode:** Setting `theme = "GitHub Light Default"`
  (single theme, not a `light:/dark:` pair) plus per-bundle
  `NSRequiresAquaSystemAppearance = true` renders the entire app (including
  Settings and popovers) in crisp Light Aqua without changing system appearance.
- **Vibrancy popovers (`_NSPopoverWindow`):** Off-screen `gdbg snap` captures
  the model picker's `NSVisualEffectView` blur as transparent RGBA; `snap()`
  composites it over a matching opaque backdrop (`#1c2128` dark / `#f6f8fa`
  light).
- **`gdbg snap` output path restriction:** `snap` only writes under `/tmp`,
  `$TMPDIR`, or `~/.local/state/pcode/snapshots`, so `shots.py` stages in
  `stage/` in the demo home and optimizes into `docs/assets/screenshots/app/`.
- **A transcript stuck after its first tool call means the app refused the
  host.** It only connects to processes named like a real host, so `launcher.py`
  renames itself (`name_as_host`). If that breaks, the composer still works but
  the transcript and Activity show one stale read of the journal.
- **Native SwiftUI `Menu` tracking loops:** Clicking a native `Menu` button
  (such as Conductor's `…` menu) enters an `NSMenu` modal tracking loop that
  blocks the debug socket until dismissed.
- **No `default.profraw` in the repo root:** Debug builds drop `default.profraw`
  in the process working directory, so `launch()` runs the binary with
  `cwd=/tmp/pcode-appshots`.
