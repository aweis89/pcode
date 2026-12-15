# GUI Sandbox: design notes and RPC protocol

User docs: `docs/app/gui-sandbox.md`. This file is the contract between the
Python tools (`src/pcode/gui_sandbox.py`) and Pcode.app
(`app/macos/PCode/PCodeVirtualDisplay*.swift`, `PCodeGUISandbox*.swift`).

## Shape

- One `CGVirtualDisplay` per app process (1920x1080 points, HiDPI), created on
  first use and destroyed when no session or test holds it, or on quit. Its
  origin sits diagonally off the bottom-right corner of the union of the
  physical displays, so the pointer can only reach it through a single corner
  point.
- Each coding session has its own PID allowlist: processes it started with
  `gui_launch`, their descendants, and (only with the Settings toggle) iOS
  Simulator. Pcode itself and password managers are always refused.
- Agents see the display in a fixed **agent coordinate space** of 1440x810
  pixels, the size of every screenshot. Tree bounds and click/scroll
  coordinates use it; the app converts to global display points and refuses
  anything outside the display.

## Transport

Host to app: `peer.request("gui_action", action, params)`, the same path as
`browser_action`. The app answers on the composer that received it, so the
session is implied; Python never sends a session id.

Every reply is a dict with `ok: bool`. Failures carry `error` (a sentence for
the model) and `code`:

| code | meaning |
| --- | --- |
| `disabled` | Settings > Agents > GUI Sandbox is off |
| `declined` | the user declined this session's activation (sticks for the session) |
| `unanswered` | the activation prompt was dismissed, replaced, or another prompt was showing; asked again next time |
| `permission` | a TCC permission is missing; `permission` is `accessibility` or `screen_recording` |
| `not_allowed` | the target PID isn't one this session launched (or is refused outright) |
| `stale_ref` | a `@gN` ref isn't from the latest `tree`, or its element is gone |
| `secure_field` | typing into an `AXSecureTextField` |
| `paused` | the user paused the agent or took the app over |
| `no_display` | the virtual display could not be created |
| `no_app` | nothing launched yet in this session |
| `bad_args` | invalid or out-of-bounds arguments |
| `launch_failed` | the app or binary did not start |
| `unavailable` | Python-only: no attached Pcode.app answered (the app never sends it) |

## Actions

| action | params | success reply |
| --- | --- | --- |
| `status` | `{}` | `enabled, accessibility, screen_recording, display_active, simulator_allowed, apps: [{pid, name}]` |
| `launch` | `target: str, args: [str]` | `pid, name, windows: int, message` |
| `screenshot` | `{}` (only the session's own windows are captured) | `png_base64, width, height, message` |
| `tree` | `query?: str, max_nodes: int` | `tree: str, count: int, truncated: bool, message` |
| `click` | `ref?` or `x, y`; `button: left/right/middle, clicks: 1-3` | `message` |
| `type` | `text, ref?, submit: bool` | `message` |
| `press` | `key: str, modifiers: [cmd/shift/option/control/fn]` | `message` |
| `scroll` | `x, y, dx, dy` (agent pixels; positive dy scrolls down) | `message` |
| `close` | `pid?` (all of the session's apps when absent) | `closed: [int], message` |

`tree` lines look like `@g3 AXButton "Save" [120,40 80x24] focused` (bounds in
agent pixels; `disabled`/`focused` flags only when set). Secure text fields
show `value=[REDACTED]`.

`launch.target` is an `.app` path, an executable path, a bundle id, or
`simulator` (needs the Simulator toggle). Bundle ids always start a new
instance; an already-running copy is never adopted.
