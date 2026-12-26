# Glide: a smooth-scrolling terminal (prototype)

Status: prototype. Not released, not installed by any make target.

Glide is upstream Ghostty with a small patch series: a plain terminal (its own
windows, tabs and splits) that scrolls and reveals text by pixels when a
program asks it to. It is for people who want pcode in a terminal rather than
in Pcode.app, and shares no code with that app. It revives the terminal half
of the archived `aweis89/ghostty-smooth` fork (its `pcode-smooth` branch).

That fork started from Travis Pinney's `tlpinney/ghostty` (branch `smooth`):
pixel scrolling, app-declared regions and the `smooth;` protocol up to version
3 are his. Ours start at 4: `advance`, reveals, reader mode. Credit him in
anything public.

## Pieces

- `terminal/ghostty.lock`, `terminal/patches/`: the upstream commit and our
  patches. `0001` is the protocol, renderer and reader mode; `0002` the name,
  the bundle ID, and no Ghostty update feed (it would replace Glide with
  Ghostty); `0003` steadier motion, a soft top edge and less lag.
- `terminal/build.sh [output dir]`: clones upstream into `tmp/glide-src`,
  applies the patches and builds `tmp/glide/Glide.app`.
- `src/pcode/smooth_scroll.py`: the escape sequences. `src/pcode/glide.py`:
  when `TerminalOutput` sends them. `src/pcode/row_marks.py`: reader-mode marks.

The `smooth_scroll` setting is `off` by default. On `auto`, pcode asks the
terminal at launch (`ESC _ smooth;? ESC \`) and glides only if it answers with
a protocol version it knows, so other terminals are unaffected.

## kitty

kitty after 0.51.1 has its own protocol, [OSC 2254](https://github.com/kovidgoyal/kitty/blob/master/docs/smooth-scrolling-protocol.rst).
It scrolls a region by pixels only when told to, so pcode runs the animation
itself (`src/pcode/conveyor.py`), with Glide's motion but not its edge fades or
reveals. The same `smooth_scroll = auto` turns it on.

- It must stay off the event loop: 30 ms of work per batch there froze about 7%
  of frames, and a second thread alone still wobbled until Python's switch
  interval came down from 5 ms.
- Measured frame by frame it is as even as Glide locally and on a good SSH
  link. Packet loss breaks it (1% froze about 15% of frames), since a lost
  packet holds up every step behind it.
- An editor that grows a row still jumps the text by that row.
- kitty draws nothing while its window is hidden or on a display that is not
  being captured, so an empty frame capture says nothing about pcode.

## Trying it

```sh
terminal/build.sh
open tmp/glide/Glide.app
# in Glide, from this checkout:
.venv/bin/pcode config set smooth_scroll auto
.venv/bin/pcode config set paced_scrollback typed   # reveals; `rows` only glides
.venv/bin/pcode
```

Glide reads `~/.config/ghostty/config` like Ghostty, but its Application Support
config is in `dev.pcode.glide`, so one kept under Ghostty's bundle ID is ignored. Cmd+R enters reader mode.

## Checking the motion without looking

- Start Glide with `GHOSTTY_SMOOTH_FRAME_LOG=<file>` for frame gaps while
  something animates.
- `script -q <file> pcode` records what pcode sends; look for `_smooth;`.
- `open -g` starts Glide without a window, since Ghostty makes its first one
  on activation. `open -g -a Glide.app <directory>` makes one in the background.
- Every new Ghostty window activates the app (`NSApp.activate`), even on another
  display, so a scripted launch takes the keyboard from whoever is typing. Build
  a scratch copy with those calls removed before automating it.
- A video at 15 or 30 fps can't show the difference. Measure pixels moved per
  frame instead: a frame of 0 followed by a double step is a hitch.

## Editing the patches

Commit on top of the locked commit in a scratch checkout, build it with
`GLIDE_SRC=<checkout> terminal/build.sh`, then
`git format-patch --zero-commit --no-signature -o terminal/patches <lock>`.

## Before a release

- Its own icon: the bundle still has Ghostty's.
- Signing, notarization, and an update channel.
- Linux: the glide is in shared Zig code, but the reveals and edge fade are
  Metal only.
- A written protocol spec, if other programs are to use it.
