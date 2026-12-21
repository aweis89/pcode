# Vendored Ghostty Swift

The terminal surface layer of upstream Ghostty's macOS app
(`macos/Sources/Ghostty`, `macos/Sources/Helpers`, and the few files from
`macos/Sources/Features` it needs), at the commit in `app/ghostty.lock`. Each
file keeps its upstream path under `macos/Sources/`.

Pcode.app compiles these into its own module and links `GhosttyKit`
(libghostty, built by `app/scripts/ghosttykit.sh`). Upstream's app shell
(`AppDelegate`, terminal windows, tabs, quick terminal, updater, AppleScript)
is not vendored: Pcode's replacement is in `app/macos/App`, and
`App/GhosttyAppShims.swift` declares the upstream window classes these files
still name.

Pcode's edits here are small call sites into `PCodeHooks`
(`app/macos/PCode/Ghostty/PCodeHooks.swift`). Keep new behavior behind a hook
rather than editing these files further, so upstream bumps merge cleanly: to
bump, run `app/scripts/ghostty-vendor.sh <new upstream commit>`, which
three-way merges upstream's changes into these files.
