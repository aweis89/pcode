# Live browser (`/browser` in Pcode.app)

A hidden real Chrome that the agent drives and Pcode.app shows and lets the user drive. It
replaced the built-in `WKWebView` browser ([webkit-browser.md](webkit-browser.md)).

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
  the Inspector's Browser tab. `LiveStage.swift` holds what it shares with the GUI
  Sandbox's Apps tab ([gui-sandbox.md](gui-sandbox.md)).
- The host points the app at a browser with `browser_action("live_open", ...)`.
- The agent asks for one with `browser_request` (`extensions/browser.py`), which sends
  `browser_action("ask", {id, reason})` and gets `choice`: `live`, `own` or `none`. `ask_end`
  takes the question down when a message or the CLI's time limit ends the wait. Until then the
  tools are a deferred capability whose calls go to whatever browser is open
  (`_OfferedToolset`), so they work in the turn that asked; the reload after it swaps in the
  ordinary ones, with the `browser` sub-agent.
- **Browser** in the title bar (`⌥⌘L`) calls the host's `set_live_browser`. It works before the
  session has a model and in the middle of a turn: the browser opens at once, and the
  agent gets its tools at the next reload.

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
- `browser_request_human` also ends when the user sends a message: it may be the answer. A
  sub-agent has no steering, so its wait counts messages sent to the session
  (`notifications.messages_sent`) and watches its own inbox.
- An action the user cut into stays refused until it has unwound, even if they hand
  back first.
- Scrolling and hovering while the agent is acting do nothing, so watching is safe.

## Dialogs and file pickers

Hidden Chrome draws neither, and Playwright dismisses every dialog it hears of.

- The relay decides whose a dialog is, and Playwright is told of none. It is the user's if its
  tab is on their screen (`shown`) and they are driving, or were the last to act on that tab
  (`users_tab`); the app draws it over the page. The relay answers any other: dismissed,
  unless `handle_next_dialog` said otherwise, which holds only for the agent's own tab. What
  it said is added to the agent's tool result.
- The app says which tab is `shown` only once it can hear that page. If it still misses a
  dialog left to it, the relay cancels that after 3 s without a `busy`.
- The app hears every dialog on the shown page, and draws one only if it is still open after
  150 ms. That also covers a page no agent has connected to, where nobody else would answer.
- Hiding the browser cancels its dialog, or the agent would wait on one nobody sees.
- While a dialog or file picker is up the app reports `busy`, and the agent waits. The page
  is frozen behind a dialog, so an agent that went ahead would hang.
- Only a client that was connected when a dialog opened can answer it. So the app cancels one
  before leaving its tab, and the relay cancels it if the app goes away. If no agent had
  connected by then, that page stays frozen until its tab is closed.
- The app and Playwright can both intercept file pickers, and both hear of each. The app
  shows a picker only for a tab the user drove last.

## Menus, pickers and the clipboard

Hidden Chrome draws no menus or pickers and has a clipboard of its own. Whatever can be left to
Chrome is: guessing at a page from its layout is where bugs came from.

- Before a press goes to the page, `LiveBrowserFrames.element` asks Chrome what is there. It
  reaches into web components (closed ones too) and frames; a frame from another site has a
  debugging session of its own on the page's socket. What it returns is a handle to the element,
  so a choice made later goes to that element even if the page has moved.
- `LiveBrowserControl` then says whether it opens a dropdown, date or color. A right-click goes to
  the page first, and Pcode's short menu opens only if the page didn't show its own.
- `⌘V` puts the Mac's clipboard on Chrome's, has Chrome paste, and wipes it, so the page gets a
  real `paste` event and the agent can't read it after. The agent waits
  until the wipe is done, and if the page is frozen or gone, one of Chrome's own does it. Without HTTPS a page may have no
  clipboard: text is then typed in, and a picture refused.
- Copies are reported by a script in every page (`LiveBrowserClipboard.watchCopies`), and taken
  only within 5 s of the user's input with the agent idle, so its copies leave the Mac's alone.
- Not worth their upkeep: month and week pickers (typing works), rich text, and page zoom, which
  would put a conversion into every click, cursor and highlight.

## Downloads, sign-in boxes and crashes

- While Playwright is attached, every download goes to its own temporary folder, whoever clicked.
  `live_downloads.py` follows Chrome's events, which say where each file ended up, and tells the
  app of the user's; the app copies it to Downloads (`LiveBrowserDownloads`).
- HTTP authentication shows as a blank error page. Hearing of it means intercepting page loads, so
  that is on only while the user's blank page is loaded once more (`LiveBrowserSignIn`).
- A crashed page says so, with a button to load it again.

## Closing when unused

`live_browser_rest.py`. After 30 minutes out of sight and untouched, only Chrome is stopped: the
relay, the profile and the addresses of its pages stay, and `ensure` starts it again on them.

- The app says whether the browser is on screen (`visible`). A viewer that never said is taken to
  be showing it, so an older app's browser stays open.
- Chrome writes some cookies late and a session's never, so all of them are read before and set
  again after. They are held in memory only.
- Any filled field keeps it open, bar a search box: frameworks keep `defaultValue` in step with
  what is typed, so an edited field can't be told from an untouched one.
- Tabs get new ids. The agent's own are mapped to the new ones, and `adopt_offered_tab` takes
  them, since Playwright's pages went with the old Chrome. Its next result says they reloaded.
  The app is told which tabs are ours and which to show (`for_app`). `sessionStorage` is lost.
- To the app it is a browser that closed: **Browser** in the title bar asks for it again.

## Saved logins

`src/pcode/live_browser_logins.py`. One profile per project (its main checkout) in
`~/.local/state/pcode/live-browser-logins`, written only by **Save Logins** and for sites the user
chose to always save. Chrome refuses
to open one profile twice, so every live browser starts on a copy.

- Saving copies the open profile without its cookies, which Chrome writes up to 30 s late.
  A second hidden Chrome runs on the copy for a moment, is given the cookies over CDP, and
  closes itself, so what is kept was closed cleanly. It then replaces the old one by rename.
- Saving first waits 6 s: Chrome writes `localStorage` 5 s late, later still for a page that
  writes constantly, whose newest values can be missed.
- Forgetting wins over a save under way in another session, which then fails.
- Quitting mid-way loses nothing: the old profile is only deleted once the new one is in
  place, and is put back at the next start if a host died between the two. Cancelling waits
  for the copying thread to stop before its files are deleted.
- Copies are claimed with an `owner.json` from the start, so a dead host's are swept.
- A site that is always saved is a host listed in the profile's `pcode-sites.json`. `save_site`
  writes the cookies sent to that host (its own and its parent domains') into a copy of the *saved*
  profile, holding the lock throughout, so sessions saving different sites don't undo each other.
  It never deletes a cookie: one this browser lacks may be a sibling site's, or the login itself
  when the sign-in was misjudged. Cookies only: one site's `localStorage` can't be put in without
  opening its pages.
- Known limit: a site that names its signed-out session like its login has it overwritten when a
  sign-in is misjudged. The user signs in again.
- Only a sign-in the user makes in the app triggers it, on the host the page ends up at, and on
  the one that asked for the password if that is listed too (single sign-on). That one is never
  offered. There is no guess at whether a login still works, and no save on close. Keep it that way until a real site needs more.
- The sandbox hides both directories from the agent's commands and file tools.

The app offers to save after a sign-in it can only guess at (`watchForSignIn`): the user
pressed Return or clicked with a password filled in, and the page then stopped asking for one, or
for a code in a field marked `one-time-code`. Approving on a phone shows no field, so a site can be
saved before that is done; signing in again or adding it from the menu puts it right.
Only whether a password field has text is read, never the text.

## Which browsers

Chrome and Edge are supported, Chrome by default. We don't ship one: Chrome for Testing works,
but its Mac build is signed by nobody, so macOS may ask about the keychain after each update,
and its security updates would be ours to deliver.

`pcode browser-check` (`browser_check.py`) runs the real thing on throwaway profiles:

| Where | On | A failure means |
| --- | --- | --- |
| `ci` | a pinned Chrome for Testing | our change |
| `browsers`, daily | current Chrome and Edge | a browser update, probably |
| `make browser-check` | the browser you use | either |
| Settings > Browser, `--quick` | an app the user picks | it can't be used |

Google sign-in needs a real account, so try it by hand before a release, or after changing
how the browser is started.

## Pointing at an element

`LiveBrowserPoint` gathers what goes in the draft. `Log.enable` and `Runtime.enable` make
Chrome repeat what the page has logged since it loaded, so they are on only for that moment:
sites can tell when `Runtime` stays enabled. React, Vue and Svelte leave an element's source
on objects only the page's own scripts see, so that part is read there, and is believed only
where it looks like a path or a component's name.

## Managed browsers

`live_chrome.managed` looks for policies that can add extensions, whatever the profile. An
enrollment token counts by itself: the policies then come from the organization's servers, so
nothing on this Mac says what they are.

## Tabs

- The agent's first use of a browser shows it, even if it was open and hidden. After that only
  `browser_request_human` does (`LiveBrowser.introduced`).
- Hiding the tab leaves Chrome running. Closing the last tab, or **Quit Browser**, ends it.
- When a turn starts, the app offers the tab on screen (`offer`), and the agent's next
  browser action moves there. That is what makes "fix this page" work. It is offered only
  then, so a tab the user glances at mid-turn never pulls the agent away.
- Tabs neither of them opened (a managed Chrome's extensions open some) stay out of the tab
  strip and are listed in the `…` menu.
- The relay sends the app the agent's mouse position and its current action (`action` in
  `state`: the tool, and a site or named key, never text it types). `LiveAgentOverlay` draws
  them over Chrome's frames. Nothing is put into the page, so sites can't see it and it is
  never in the agent's screenshots. The app measures the highlighted element itself.
- `browser_request_human` raises an attention flag of kind `handover`, so every place that
  lists sessions shows it. An open question keeps its own flag instead. The hand-back, a
  message or quitting removes it, in the app (`handedBack`) and on disk (`settle`).
- Core Animation effects are missing from `gdbg.py snap`, which draws the end state.

## Traps

- **Page shortcuts need a local event monitor.** `⌘L` is also the model picker and `⌘W`
  closes the window, and both would win. `gdbg.py key` skips local monitors while the test
  app is in the background; `DebugInput.deliverKey` calls this one itself.

- **Chrome streams at the scale it was started with** (`--force-device-scale-factor`).
  Setting a page's `deviceScaleFactor` to 2 reports 2 inside the page and still
  sends 1x frames. Check the frame's own pixel size.
- **A page behind another tab stops drawing.** Managed Chrome can force-install
  extensions, into any profile, that open a tab a few seconds after start. Focus
  emulation keeps the page drawing.
- That also means **a managed Chrome may sign this profile in to work accounts by
  itself**. Choose an unmanaged browser in Settings to avoid it.
- For tests, `PCODE_LIVE_BROWSER_ARGS` adds Chrome flags;
  `'--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1'` keeps it offline.
- **`Runtime.addBinding` is forgotten when a page moves to another process**, as most do on
  their first load, unless `Runtime` is enabled, which sites can detect. It works on a page
  you merely reload, so test with a real navigation. `LiveBrowserFrames.listen` asks again
  after each load.
- **`DOM.getNodeForLocation` counts from the top of the document**, not of the view: add the
  scroll position. `DOM.getBoxModel` counts from the view.
- **A crashed page never answers its old connection again**, `Page.reload` included. A new
  connection to the same tab can reload it.
- A killed host can't close its Chrome, and nobody can see it. The next live browser
  sweeps profiles whose host is gone.

## Measured

M-series MacBook, Chrome 159, Retina frames at JPEG quality 90, Dec 2026.
`scripts/live_browser_bench.py` measures Chrome to a script; the Browser tab's
"Show Frame Rate and Input Delay" measures the app itself.

| Page | Input to next frame (median) | Scrolling |
| --- | --- | --- |
| 400x700 | 19 ms | 60 fps |
| 800x900 | 32 ms | 60 fps |
| 1440x900 | 41 ms | 60 fps |

In the app at 395x694, keys took about 25 ms and a constantly repainting page ran at
61 fps. Three browsers at once, each at 800x900, ran at about 50 fps each.

## Not done

There is no password manager, and passkeys can't work: Chrome's prompt for one would open
where nobody sees it and swallow every click until answered. `src/pcode/live_passkeys.py` has
a script in every page refuse them, so sites offer another way.

Sign-in pages can still refuse. Chrome is started with the user agent it has when it isn't
hidden, and on a specific port: with `--remote-debugging-port=0` it sets
`navigator.webdriver`, headless or not. A visible window gains nothing more there, and takes
the keyboard whenever it opens a tab.
