# GUI Sandbox: design notes and RPC protocol

User docs: `docs/app/gui-sandbox.md`. This file is the contract between the
Python tools (`src/pcode/gui_sandbox.py`) and Pcode.app
(`app/macos/Sources/VirtualDisplay*.swift`, `GUISandbox*.swift`).

## Shape

- One `CGVirtualDisplay` per **login**, not per process (1920x1080 points,
  HiDPI). Every create or destroy is a monitor hot-plug for the whole machine:
  WindowServer sends a synchronous reconfigure to every GUI process (each one
  slower than 250 ms is logged `Timed out ... kCGSDisplayDidReconfigure2`),
  ColorSync rebuilds profiles, menu bars and Spaces re-lay out. When each test
  run made and destroyed its own display (~50 an afternoon, serial = PID),
  ColorSync's request rate ratcheted up with every cycle (237/min to 750/min,
  24/min after a reboot) until the machine's UI locked up. So:
  - `acquire` adopts a Pcode display (vendor `0x5043`, product `0x4755`) any
    process already has online; creation is serialised across processes by a
    `flock` in `$TMPDIR`.
  - The serial is fixed, so macOS sees the same monitor every time.
  - An owned display lingers 30 minutes after its last holder leaves; quit
    destroys it at once.
  - Loading the test bundle installs window-ordering hooks only. The first test
    that orders a window or asks for a screen acquires the display. Headless
    tests and test discovery don't need a monitor. If AppKit orders another
    window while the first is waiting for the display, its order waits too.
  - Test processes (`TestDisplay`) post the distributed notification
    `com.pcode.virtualDisplay.request`; the installed production app
    (`com.pcode.terminal`) makes or keeps the display, and the test adopts it.
    A test only creates its own when no Pcode.app answers within 5 s (so an
    installed app older than the provider costs each test process that wait,
    and a test-owned display still dies with its test). A process using an
    adopted display renews the owner's linger every 5 minutes, since the owner
    counts only its own holders. If the display vanishes, holders are kept and
    the next `acquire` brings one back for all of them.
    `TEST_RUNNER_PCODE_TESTS_VISIBLE=1` skips the display entirely.
- Its origin sits diagonally off the bottom-right corner of the union of the
  physical displays, so the pointer can only reach it through a single corner
  point. People do flick it into that corner, and it was gone, so the process that made the
  display puts the pointer back (`VirtualDisplayFence`).
- To check for churn: `log show --last 1h --predicate 'process == "WindowServer"
  AND eventMessage CONTAINS "DisplayProductName: Pcode"'` should list few
  creates; each is followed by ~70 reconfigure timeouts machine-wide.
- Each coding session has its own PID allowlist: processes it started with
  `gui_launch`, their descendants, apps the user had open that it was given instead (see
  [Open copies](#open-copies)), and (only with the Settings toggle) iOS
  Simulator or one Device Hub window (see [Device Hub](#device-hub)). Pcode itself, password managers and apps
  denied in Settings are always refused.
- Agents see the display in a fixed **agent coordinate space** of 1440x810
  pixels, the size of every screenshot. Tree bounds and click/scroll
  coordinates use it; the app converts to global display points and refuses
  anything outside the display.

## Transport

Host to app: `peer.request("gui_action", action, params)`, the same path as
`browser_action`. The app answers on the composer that received it, so the
session is implied; Python never sends a session id.

An old Pcode.app can stay attached beside a new one. With several clients the host asks
each for `status` first and goes to the one with the session's `apps` or an `uncollected`
recording (`gui_app_first`). A run's calls go one at a time, in the order the model
made them (each tool is `sequential`), so a look beside a launch waits for the app. It also
means one waits for whatever else came before it in the same batch, a sub-agent included.

Every reply is a dict with `ok: bool`. Failures carry `error` (a sentence for
the model) and `code`:

| code | meaning |
| --- | --- |
| `disabled` | Settings > Agents > GUI Sandbox is off |
| `denied` | the app is set to Deny in Settings |
| `declined` | the user declined the app when asked (sticks for the session, unless Settings allows it) |
| `in_use` | the app allows only one copy, and another session has it |
| `unanswered` | the prompt about the app was dismissed, replaced, or another prompt was showing; asked again next time |
| `permission` | a TCC permission is missing, and the user didn't grant it when the composer offered System Settings ("Not Now" sticks for the session; Accessibility is waited for up to 3 minutes, Screen Recording needs a relaunch); `permission` is `accessibility` or `screen_recording`, `pane` and `steps` say where and how on this macOS |
| `not_allowed` | the target PID isn't one of this session's apps (or is refused outright) |
| `stale_ref` | a `@gN` ref isn't from the latest `tree`, or its element is gone |
| `secure_field` | typing into an `AXSecureTextField` |
| `paused` | the user is using the app, took it over, or used it since the agent last looked |
| `locked` | the Mac is at its lock screen, where macOS drops posted input and captures nothing |
| `no_display` | the virtual display could not be created |
| `no_app` | nothing launched yet in this session |
| `bad_args` | invalid or out-of-bounds arguments |
| `launch_failed` | the app or binary did not start, or quit right after |
| `unavailable` | Python-only: no attached Pcode.app answered (the app never sends it) |

## The Apps tab

`GUISandboxSurface.swift`. Shows a session's windows at up to 60 fps, cropped to them, and
passes the user's mouse and keys on. It shares `LiveStage.swift` with the
[live browser](live-browser.md).

- The first launch shows the tab (`introduceApps`). Two seconds after the last app goes, the
  panel returns to the tab the apps replaced, or closes if it was closed (`leaveApps`). The
  next launch shows it again, unless the user put it away while an app ran.
- The panel is as wide as the apps need at 1:1, from 320 pt to half the space
  (`GUIStageFit`, in points). Each change reflows the conversation, so it waits for a size to
  hold and ignores small changes and menus. A width the user drags wins until the apps are
  gone, or **Fit Panel to App**.
- `GUIStageLayout` maps between the view and global points. Clicks use the crop of the
  frame on screen, so they land where they look even while windows move.
- A click goes through `GUIGuards.owner` like the agent's: only apps this session launched.
  The secure-field rule is the agent's alone, so the user can type a password.
- While the agent records, the user's clicks, keys and scrolling don't reach the app
  (`blocksUser`), and trying offers **Take Over**. Not blocked while the agent merely works:
  an action takes a moment and the thinking between them seconds, so it would flicker.
- Once the user has used the app, input is refused until a `tree` or `screenshot`
  (`needsLook`), however long ago they stopped: it was decided on the old view.
- The user's input holds the agent's next action for 2.5 s (`userActed`). **Take Over**
  sets `paused`; **Move to My Screen** is the older `takeOver`. When the last app goes, so
  does Hand Back, so `forget` clears both.
- A tool refused with `paused` polls `status` until the user is done or sends a message
  (`gui_sandbox._call`). A look then goes ahead; a click or key does not, since it was meant
  for what the agent saw before.
- `antigravity:` and `grok:` sessions get the tools over the MCP bridge (`antigravity_tools.py`),
  not always loaded: their schemas are ~1,350 tokens of `agy`'s 20,000. `agy` drops a call after
  three minutes, so there `_call` answers within `MAX_WAIT_SECONDS` of the call's arrival, time
  queued behind another included, and a hand-back then starts a turn as it does after a message.
- App to host: `gui_control("used" | "taken" | "released" | "closed")`, kept in `app_control.py`. The model
  hears of it at its next request. Hand Back starts a turn (`source: "handback"`) only if a
  message had ended the agent's wait, and it hasn't looked at the app since. Stop cancels it.
- Keys are copies of the real events. An input method composes in Pcode's window, not the
  app's, so composed text doesn't get through.

## Permission

One question, per app (`GUISandboxApps.swift`): may agents use it? `GUISandbox.decide` takes the
app's rule from Settings, then the setting for every app, then the session's answer. Whether
Pcode starts a copy or uses the open one is deliberately not part of it: both act on the same
account and data, and users shouldn't have to know the difference. Bundle IDs identify apps; a
plain executable goes by its path and can't be allowed for good. Allowing a script covers the apps
it runs, unless they are denied.

## Open copies

`GUISandbox.open` starts a new copy even when one is open. Electron's
`requestSingleInstanceLock` and the like make the new one quit, having brought the open one
forward, and only then does `useOpenCopy` take the user's (`GUIAllowlist.borrowed`). macOS
doesn't say why a process ended, so "it quit without a window while another copy was open" is
the test.

- **Only a copy at the same path.** Otherwise a dev build that crashes at launch would be
  swapped for the installed app, and the agent would test the wrong one. The error names the
  other path. A crash with the same build already open can't be told apart, so the reply says
  that this is not a fresh start.
- The attempt pulls the open copy forward, so it is made once per build (`oneCopyOnly`, keyed by
  the binary's modification date), and never if the app sets `LSMultipleInstancesProhibited`.
  Afterwards the app that was in front is activated again (`leave`): keys must not go to an app
  whose windows are out of sight.
- **Never quit.** `end` is the one way out for any app: quit, or for a borrowed one stop,
  forget it and put its windows back (`homes`, recorded before the first gather). An app that was
  busy, or opens a closed window later, is seen to again when the user goes to it (`givenBack`).
  `press` refuses ⌘Q there.
- **No descendants.** What the user's terminal or editor started isn't the session's.
- One session at a time; there is only one set of windows.

## Sweep

`GUISandboxSweep.swift`. Every second while a session has apps, `GUISandbox.sweepOnce` puts new
windows on the display. Accessibility calls wait for the app's answer (up to 250 ms each), so the
sweep makes them off the main thread: an app that is stuck or stopped in a debugger used to freeze
typing in Pcode for half a second every second. One that times out is asked again after 2, 4, then
every 8 seconds. If the user takes the apps back while a sweep is out, whatever it moved is moved
back when it returns (`strays`).

## Recording

`GUISandboxRecording.swift`. `GUIRecorder` owns one `SCStream`, filtered like a
screenshot to the session's processes (the sweep updates the filter as apps come
and go), feeding `GUIRecordingWriter` on one queue. A 15 fps timer (60 with
`smooth`, since a 0.3 s animation is over in four frames at 15) writes the
newest frame only when it changed or a mark is animating, and `GUIRecordingClock`
stops video time after 1.5 s of stillness. A blinking caret counts as a change, so
a focused text field isn't cut.

The stream always captures the whole display at its own pixels (3840x2160) and
the writer crops each frame to the session's windows (`GUIRecordingShot`).
Changing the stream's own `sourceRect` would be cheaper, but frames in flight
keep the old one and don't say so, which puts marks in the wrong place. The crop
is only a crop: what may be seen at all is still the filter's job, including Device
Hub's one bound window.

A file's size can't change, so it comes from the windows there are at the start.
Once a second (`follow`) the crop moves when they leave it, and grows, drawn
smaller, while they don't fit. The agent's space stays 1440x810: marks arrive in it
and are placed and sized on the way out. Captions have a strip of their own under the
picture.

Measured on one 289x650 point phone window for 13 s, against the old 1440x810
recording of the whole display: 642x1460 pixels, 1.2 MB instead of 0.2 MB, 2.1% of a
core instead of 1.6%. Bit rate is capped at 8 Mbit/s.

A recording ends once: `gui_record stop`, pause, take over, the last app closing or
quitting, the session ending, a capture error, or the 5 minute video / 30 minute
wall limit. `GUISandboxSession.forget` covers every way the last app can go.
`GUIRecorder.finish` returns the same result to every caller, and the
session keeps it until the agent collects it.

Test builds have no Screen Recording permission, so the tests feed the writer
drawn frames; check real capture in the installed app.

## Input

`CGEvent.postToPid` skips the window server, so nothing hit-tests a posted mouse or
scroll event. AppKit and Chromium silently drop one that doesn't name its window *and*
its place in it: `GUIInput.address` sets undocumented fields 51, 91 and 92 plus
`CGEventSetWindowLocation` (either alone does nothing; measured on macOS 27.3 with
Chrome and TextEdit in the background).

With "Choose Apps" access (27.3+) macOS drops posted events altogether, so `click`
presses the control under the point and `type` sets the field's text through
Accessibility. What needs events replies `permission` with `needs_input`, after offering
full access once.

A new `CGEvent` starts with the modifiers the user is holding, so every event made for the
agent sets its `flags`; else a held ⌃ (dictation) turns its click into a right click.

Catalyst apps (Messages) in the background have traps of their own, measured on macOS 27.3:

- **The key press after a ⌘ shortcut on the same key is dropped.** AppKit keeps the key's release
  from the app while ⌘ is down, so UIKit takes it as still held. Typed text goes as key 0, which
  is A, so after ⌘A its first event (20 characters) vanished every time. `GUIInput.letGo` posts
  the release again without ⌘.
- **A posted single left click, or a drag, is ignored**: AppKit takes a first click on a background
  window as only bringing it forward. Pauses, pressure, event numbers, another event source and
  telling the app its window is key (`SLPSPostEventRecordTo`) made no difference; the click count
  does. `GUIInput.press` sends 3 for 1, for the agent and the user's clicks in the Apps tab.
  UIKit counts taps itself, so it is one tap, and a real double click after it is still two. With 2
  it adds the tap it missed, a double click.
  - A 3 only counts after a first click in UIKit's content. After one in the toolbar, or when a menu
    took the release, UIKit ignores everything. A release and a first click put that right, so they
    go before every single click rather than tracking what was clicked before.
  - `UIButton` does take a first click, so that extra one would press it. It goes to the edge of
    the content and is let go outside the window. (The outermost pixels are for resizing, and don't work.)
  - A ⌃-click is ignored too, so the Apps tab sends the right click it stands for.
  - An alert's buttons (AppKit's, straight in an `AXSheet`) take no posted click of any count, so
    they are pressed through Accessibility.
  - The toolbar, window buttons and menus are AppKit's and keep 1: a toolbar button ignores 3.
- **`AXPress` on a row can add it to the selection** (Messages' conversations) instead of opening
  it. `press` compares the list's `AXSelectedChildren` and presses the one other row to deselect
  it. With several selected already it leaves them.
- **`AXFocused` can be set and do nothing.** `focus` then presses the field.
- **A posted right click sometimes opens no menu in Messages**, where `AXShowMenu` does. `openMenu`
  tries both and says whether a window appeared. A message partly out of sight opens none either way.
- **What the app offers for an element** (`UIAccessibilityCustomAction`) is an AX action named
  `Name:Reply…\nTarget:0x0\nSelector:(null)`. The tree lists these, and `perform` runs one.

`type` reads the field back and doesn't press Return when text is missing: Return may send it.
`paste` lends the files the general pasteboard for two seconds, since an app reads them only after
⌘V, and marks them transient so clipboard managers leave them out.

## Device Hub

`GUISandboxDeviceHub.swift`. Xcode 27 has no Simulator.app; Device Hub (`com.apple.dt.Devices`)
replaced it. Measured with Xcode 27.3 on macOS 27.3:

- **It also drives paired real devices**, which the simulator toggle must not allow. So a
  session is bound to one window (`DeviceHubWindow`), and everything that goes by PID for
  other apps goes by that window: tree, screenshots, recordings, moving, clicks and keys.
  - The UDID must be one `simctl` lists; it lists no real devices.
  - The window is opened with `devices://device/open?id=<udid>` and recognised by its title,
    `<name> – iOS <version>`, so the launch is refused if any other device in `simctl` or
    `devicectl` has that name, or if `devicectl` fails.
  - Its AX identifier must start with `deviceWindow-`. The window with the device list
    (`…DeviceManagementWindow…`) can switch to a real device, so it is never used.
  - Only the phone's screen (AX subrole `iOSContentGroup`) and the buttons under it are listed
    or pressed. The toolbar leads to the device list. ⌘ and ⌃ keys are refused: they are Device
    Hub's own shortcuts.
  - Not tested with a real device paired.
- **Posted mouse events never reach the phone's screen** unless Device Hub is frontmost, though
  they work on its own buttons. `AXPress` and `AXScroll…ByPage` work in the background. An
  element scrolled out of view still has a frame, so the tree is clipped to the screen.
- **Typing sets `AXValue`.** Posted text without key codes arrives as "a", and iOS autocorrects
  real key presses. An empty field's value is its placeholder. `AXFocused` can't be set (press the
  field instead), and setting `AXSelectedTextRange` reports success but does nothing.
- **A phone whose accessibility is off shows only the buttons around it**, forever: a new simulator,
  or one last used by XCUITest. `com.apple.Accessibility` needs `AccessibilityEnabled` and
  `ApplicationAccessibilityEnabled`, and then a shutdown and boot. The launch and the tree tell the
  agent; Pcode doesn't do it, because a reboot ends whatever runs there, for other sessions too.
- **Some SwiftUI fields don't tell their app about a set `AXValue`** (a multi-line `TextField`): the
  text shows, but Send stays disabled until a real key press. The reply to `type` says so.
- **Keys go to the app's main window**, whichever that is. Setting `AXMain` changes it without
  activating the app. The phone ignores modifier flags; Shift has to be pressed as a key.
- **The phone's elements appear only some time after the first request for them**, so a launch
  waits for them.
- **Web page contents aren't in the tree**, nor found by a hit test.
- **Quitting it shuts down every booted simulator**, whoever booted it. The sandbox only closes
  the window it opened.

`AXWindows` leaves out windows on a Space that isn't showing, so for any app opened while the user
is in a full-screen one, `AXElement.windows` adds `AXMainWindow`, which still answers. Moving that
window onto the virtual display brings it to a Space that shows.

## Actions

| action | params | success reply |
| --- | --- | --- |
| `status` | `{}` | `enabled, paused` (the user is using or has taken the apps), `held` (taken), `uncollected` (a recording the agent hasn't collected), `accessibility, screen_recording, display_active, simulator_allowed, apps: [{pid, name}]` |
| `launch` | `target: str, args: [str]` | `pid, name, windows: int, message`; `already_open: true` if it is the user's own copy |
| `screenshot` | `close_up?: bool` (only the session's own windows are captured; a close-up is cropped to them at up to 2000 px, so its pixels are not agent pixels) | `png_base64, width, height, message` |
| `record` | `on: bool` (false collects the recording, even one that already ended), `smooth?: bool` (60 fps) | `message`; when off also `path, seconds` |
| `tree` | `query?: str, max_nodes: int` | `tree: str, count: int, truncated: bool, message` |
| `click` | `ref?` or `x, y`; `button: left/right/middle, clicks: 1-3` | `message` |
| `perform` | `ref, name`: one of the element's own actions; an action of its own, so that an older app refuses it instead of clicking | `message` |
| `paste` | `paths: [str], ref?` (relative to the session's directory) | `message` |
| `type` | `text, ref?, submit: bool`; a ref to a single-line field replaces its text | `message` |
| `press` | `key: str, modifiers: [cmd/shift/option/control/fn]` | `message` |
| `scroll` | `x, y, dx, dy` (agent pixels; positive dy scrolls down) | `message` |
| `close` | `pid?` (all of the session's apps when absent) | `closed: [int], message`; `path` too if that ended a recording |

`close` is refused with `paused` while the user is using or has taken the apps. Refs are
numbered on from one `tree` to the next in a session and never reused.

`tree` lines look like `@g3 AXButton "Save" [120,40 80x24] focused` (bounds in
agent pixels; `disabled`/`focused` flags only when set, then `actions="Reply…","Copy"` if the app offers any
that the listed element around it doesn't). Secure text fields
show `value=[REDACTED]`.

`launch.target` is an `.app` path, an executable path, a bundle id, or
`simulator` (needs the Simulator toggle; with Device Hub, `args` is the UDID of a booted
simulator).
