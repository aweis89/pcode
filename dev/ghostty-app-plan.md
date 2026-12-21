# Terminal app (Ghostty) plan

Status: the app ships (`app/`). This plan started as a way to glide streamed
output in by pixels through a patched Ghostty; that terminal smooth-scroll
protocol has since been retired, and pcode no longer speaks it. What remains
here is the app itself. The alternative is
[desktop-host-plan.md](desktop-host-plan.md), a second frontend.

## Goal

A standalone `PCode.app` that runs the real `pcode` TUI in Ghostty, with native
splits, tabs, and themes. No second UI to maintain, and the transcript stays in
real terminal scrollback as `PLAN.md` requires.

What this gives up compared with the Electron plan: rich blocks. Collapsible
tool calls and diff widgets are not possible on a cell grid.

## Decisions

- **macOS first.** Linux is a later phase, not a launch target. Windows is
  out; the core is POSIX-only.
- **Build from source.** Do not ship another fork's binaries.
- **pcode stays usable everywhere.** Anything the app adds is opt-in by
  capability query. `PCode.app` is one terminal pcode runs well in, not a
  requirement.
- **Thin app.** `PCode.app` runs the `pcode` on `PATH` and bundles no Python.
- **Two prefixes.** The terminal's prefix (splits, tabs) and pcode's
  `key_prefix` (actions) must differ, since the terminal sees keys first. Ship
  defaults that do not collide, and document how to change both.
- **Own name and icon.** The bundle uses no Ghostty branding. Keep the upstream
  licence notice.

## Building Ghostty from source

Pcode.app is its own Xcode project, `app/macos/Pcode.xcodeproj`, built by
`app/scripts/build.sh` (`make app`, `make app-build`, `make app-test`). Its
folders are file-system synchronized groups, so a new Swift file needs no
project edit:

- `app/macos/App`: the app delegate, `main.swift`, `MainMenu.xib`, assets,
  and `GhosttyAppShims.swift` (upstream window classes the vendored files
  still name).
- `app/macos/Ghostty`: upstream's terminal surface layer, vendored (see its
  README). Bump it with `app/scripts/ghostty-vendor.sh <new commit>`.
- `app/macos/PCode`: pcode's app code. `app/macos/Tests`: the unit tests
  (target `PcodeTests`, hosted by the app).
- `app/macos/Deps`: the local Swift package that pulls in every library.

The one thing still built from upstream is libghostty itself.
`app/scripts/ghosttykit.sh` builds it with zig from upstream at
`app/ghostty.lock` with `app/ghostty/patches` applied, and caches the result
(`GhosttyKit.xcframework` plus the `ghostty` and `terminfo` resources) in
`tmp/ghosttykit/<key>`, linked as `app/macos/GhosttyKit`. Only a lock, patch
or zig change rebuilds it. The fork it used to build, `aweis89/ghostty-smooth`
(`~/p/ghostty-smooth`), is retired: don't build from or push to it.

- **What's a patch.** Only Zig and shell-integration changes: the `pcode;`
  APC handed to the app as `GHOSTTY_ACTION_PCODE_EVENT`, `PCODE_HUSH_LOGIN`,
  the open-URL shim on `PATH`, and the `top` terminfo fix. Swift changes go
  in `app/macos` directly; in `app/macos/Ghostty` keep them to call sites
  into `PCodeHooks` (`app/macos/PCode/Ghostty/`) so bumps merge cleanly.
- **Editing a patch.** `make app-patches-checkout` clones upstream at the lock
  into `tmp/ghostty-patches-<checkout>` with the series as commits on branch
  `pcode`. Commit (or `git rebase -i`) there, try it with
  `GHOSTTY_SRC=<that dir> make app-build`, then `make app-patches-export` and
  commit `app/ghostty/patches`. Patches carry their author's email in
  `From:`: the checkout takes pcode's `user.email`, but a `GIT_AUTHOR_EMAIL`
  from a parent `.envrc` still wins there, so check the addresses export
  prints.
- **Bumping upstream.** In the patches checkout,
  `git fetch origin <ref> && git rebase --onto FETCH_HEAD <old lock>` and
  resolve, then `make app-patches-export`. Here, run
  `app/scripts/ghostty-vendor.sh <new sha>` and resolve its conflicts
  *before* `make app-lock REF=<new sha>` (it merges from the old lock), then
  build and commit the lock, patches and vendored files together.
- **Adding a Swift library.** Add it to `app/macos/Deps/Package.swift` (and
  `PCodeDeps.swift`), build with `PCODE_UPDATE_PACKAGES=1`, and commit the `Package.resolved` Xcode updates
  in `Pcode.xcodeproj`. The project links only the local `PCodeDeps`
  package, so it never changes for a new library.

## The app

### App identity and config

- Bundle id, name, and icon, so `PCode.app` sits beside Ghostty with its own
  permissions.
- Skip the user's Ghostty config; load a bundled one, then an optional
  `~/.config/pcode/terminal.conf`.
- Bundled config: light and dark themes that follow the system, and prefix
  key sequences for splits and tabs.
- Check whether the terminal theme and pcode's Pygments-derived chrome
  (`syntax_colors.py`) look right together, since pcode reads the terminal's
  background at startup.

### Launch

See [app-launcher-plan.md](app-launcher-plan.md) for the full design of the
native Swift pre-PTY launcher and per-action surface defaults
(`default-new-window`, `default-new-tab`, `default-split-right`,
`default-split-down`). Summary of what is already built vs. planned:

- **Workspace (built, 2026-11-23).** A Finder launch starts in the home
  directory, and pcode wants a project. `pcode --launch shell`
  (`src/pcode/launch.py`) is the CLI picker: a list of the projects with
  saved sessions that execs a fresh `pcode` in the chosen one, then a login
  shell there when it quits. It works in any terminal, and its workspace
  listing and `direnv`/shell-fallback logic will back the native Swift launcher
  in `Pcode.app`. "Open with Pcode" on folders and a `pcode://` URL can hand a
  path to the same code.
- **Environment.** A login shell gives `PATH` but not direnv, whose hook fires
  at a prompt, not under `-c`. `--launch` runs `direnv exec <workspace> pcode`
  when direnv is installed and an `.envrc` applies, or when `DIRENV_DIR` says
  the launching shell carries another directory's variables. A blocked
  `.envrc` makes that fail with direnv's own message rather than starting
  without the variables; with `shell` the login shell still follows. Still to
  test from the app with fish, zsh, and bash.
- **What a split runs.** Replaced by the per-action defaults in
  [app-launcher-plan.md](app-launcher-plan.md): new windows and tabs default to
  the native `launcher`, right and down splits default to `shell` in the active
  pane's `cwd`, and each can be set to `launcher`, `pcode`, or `shell`
  independently (plus explicit keybind action arguments).
- **Attach.** A pane for an existing session is `pcode --attach ID`; sessions
  already survive the window closing because the host owns them.
- **Missing pcode.** Show install instructions in the pane instead of closing.

### Packaging

- Developer ID signing and notarization.
- `.dmg`, and a Homebrew cask that depends on the pcode formula.
- A release workflow that builds from a pinned upstream commit plus our patches.

## Risks

- **Upstream upkeep.** Four Zig and shell patches to rebase, and about 90
  vendored Swift files to three-way merge on each bump. Keeping pcode's edits
  in the vendored files to `PCodeHooks` call sites is what keeps this cheap;
  bump only when upstream has something worth taking.

## Alternatives

- **No fork, launcher only.** `PCode.app` itself needs no patched source: a launcher
  around stock Ghostty with its own config gives the app, splits, tabs, and
  themes.
- **Build on libghostty.** Done (2026-12): the app is its own project on
  `GhosttyKit` plus upstream's vendored surface layer; see
  [native-app-plan.md](native-app-plan.md) step 4.
- **Electron client.** See [desktop-host-plan.md](desktop-host-plan.md). Pick
  that if rich blocks matter more than keeping one UI.
