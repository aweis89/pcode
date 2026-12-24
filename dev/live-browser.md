# Live browser (`/browser live`)

Experimental. A hidden real Chrome that the agent drives and Pcode.app shows and
lets the user drive. It is the candidate to replace the `WKWebView` pane as the
agent's browser; until that is decided, the pane is unchanged.

## Shape

```text
Pcode.app ──────── frames, input ────────► Chrome (headless, own profile)
    │                                         ▲
    └── take / release ──► relay (host) ──────┘
                             ▲  refuses the agent while the user drives
                 Playwright ─┘
```

- `src/pcode/live_browser.py`: starts Chrome and runs the relay, on its own thread.
- `app/macos/Sources/LiveBrowser*.swift`: the socket, the model, the page view and
  the Inspector's Live tab.
- The host points the app at a browser with `browser_action("live_open", ...)`.

The app talks to Chrome directly, so a busy session host never delays a frame or a
key. Only the question of who may drive goes through the host.

## Who drives

`Control` in the relay is the only authority.

- Clicking, typing or scrolling takes control for 2.5 s after the last input.
  **Take Over**, or the agent calling `browser_request_human`, holds it until
  **Hand Back**.
- The app queues input until the relay answers `taken`. Before answering, the relay
  starts refusing the agent, releases any button or key the agent held down (off the
  page, so it isn't a click), and waits for Chrome to have processed all of it.
- Refusing is needed because Playwright can't recall a click it is waiting to make.
  A refused script is answered as if it threw: Playwright gives up at once on that,
  and retries a plain protocol error until the tool times out.
- An action the user cut into stays refused until it has unwound, even if they hand
  back first.
- Scrolling and hovering while the agent is acting do nothing, so watching is safe.

## Traps

- **Chrome streams at the scale it was started with** (`--force-device-scale-factor`).
  Setting a page's `deviceScaleFactor` to 2 reports 2 inside the page and still
  sends 1x frames. Check the frame's own pixel size.
- **A page behind another tab stops drawing.** Managed Chrome can force-install
  extensions, into any profile, that open a tab a few seconds after start. Focus
  emulation keeps the page drawing.
- That also means **a managed Chrome may sign this profile in to work accounts by
  itself**. Set `PCODE_BROWSER_CHROME` to an unmanaged browser to avoid it.
- For tests, `PCODE_LIVE_BROWSER_ARGS` adds Chrome flags;
  `'--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1'` keeps it offline.
- **Hidden Chrome draws no native popups.** Dropdowns become an `NSMenu` here. Date
  and color pickers, file choosers, context menus, and dropdowns inside
  cross-origin frames don't show yet; JavaScript dialogs are dismissed by Playwright.
- Hidden Chrome has its own clipboard, so copy and paste go through the page's
  selection and carry plain text only.
- A killed host can't close its Chrome, and nobody can see it. The next live browser
  sweeps profiles whose host is gone.

## Measured

M-series MacBook, Chrome 159, Retina frames at JPEG quality 90, Dec 2026.
`scripts/live_browser_bench.py` measures Chrome to a script; the Live tab's
"Show Frame Rate and Input Delay" measures the app itself.

| Page | Input to next frame (median) | Scrolling |
| --- | --- | --- |
| 400x700 | 19 ms | 60 fps |
| 800x900 | 32 ms | 60 fps |
| 1440x900 | 41 ms | 60 fps |

In the app at 395x694, keys took about 25 ms and a constantly repainting page ran at
61 fps. Three browsers at once, each at 800x900, ran at about 50 fps each.

## Not done

Logins don't outlive the browser (the profile is deleted on close), there is no
password manager, and hidden Chrome's user agent says `HeadlessChrome`, which some
sign-in pages refuse.
