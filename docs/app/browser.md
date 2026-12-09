# The built-in browser

Pcode.app includes a real WebKit browser right beside your session, so you can preview local dev servers, check UI changes, and read documentation without leaving the window. Each session gets its own browser inside the right-side inspector, and you can also let the agent drive it while keeping logins, 2FA, and sensitive fields strictly in your hands. For sites that do not belong to a single session, open the standalone Global Browser instead.

![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](../assets/screenshots/app/inspector-browser-light.png#only-light)
![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](../assets/screenshots/app/inspector-browser-dark.png#only-dark)

*The built-in Browser tab (⌥⌘4) renders local dev servers and web pages right beside your session.*

## The Inspector Browser tab

Press `⌥⌘4` to open the inspector straight to **Browser** (the other inspector tabs are **Files** `⌥⌘1` and **Activity** `⌥⌘2`; toggle the inspector with `⌘I` and expand it to full width with `⇧⌘F`). When no session is selected, `⌥⌘4` toggles the [Global Browser](#global-browser) instead.

Each session has its own browser tabs, kept alive in the background when you switch between **Files**, **Activity**, and **Browser** or switch to another session in the sidebar. A session whose browser is open, agent-enabled, or waiting for you shows a clickable globe icon on its sidebar row (see [projects and sessions](sessions.md)).

### Address bar and navigation

The browser toolbar gives you standard page controls without crowding the split view:

- Use **Back** (`<`), **Forward** (`>`), and **Reload** / **Stop loading** (`↻` / `×`) in the toolbar, or two-finger swipe on a trackpad to move back and forward.
- Click the address bar (`Search or enter URL`) to focus it and select the current URL. Local addresses (`localhost`, `*.localhost`, IPv4, and bracketed IPv6) default to `http://`, hostnames with a dot default to `https://`, and anything else searches with your configured search engine. `javascript:` URLs search rather than execute.
- As you type, a dropdown lists up to 8 fuzzy-matched pages from the tab's profile history, followed by an **Open** or **Search** row. Use `↑` and `↓` to pick one (`↓` reopens the list after `Esc`), `Return` to open it, and `Esc` once to close the dropdown or a second time to revert the field and return focus to the page.
- Click **Open in default browser** (the Safari icon) to hand the current `http://` or `https://` page off to your macOS default browser.

History is recorded per profile only for pages you navigate to yourself (agent navigations are skipped), keeping up to 5,000 entries per profile and stripping URL fragments, credentials, and token-like query parameters such as `code`, `token`, `auth`, `otp`, and `*_token`.

### Tabs, popups and page zoom

When only one tab is open, the horizontal tab strip stays hidden to save vertical space, and the `+` new-tab button sits directly in the toolbar. Opening a second tab reveals the tab strip above the page.

- Hover a tab pill and click `×` to close it, or right-click a tab for **Close Tab** and transfer actions. Closing the last tab replaces it with a blank tab.
- Tabs that belong to a non-Default profile show a colored circular initial badge on their pill. When you have more than one profile, a small down-arrow next to `+` lets you open a **New Tab In** any profile or change **Default for This Project**.
- Ordinary links that open a new window (such as `target="_blank"`) open as a new tab in the same profile. Sized popups (such as OAuth and SSO sign-in windows) open in a separate popup window with Back/Forward/Reload controls, a read-only address pill, an **Open in default browser** button, and an inline error banner with **Retry** and **Open in Browser** if loading fails.
- Trackpad pinch-to-zoom scales pages inside both tabs and popup windows. Note that `⌘+`, `⌘-`, and `⌘0` resize Pcode's own interface and terminal text across the window rather than web page zoom; there are no separate zoom buttons in the browser toolbar.

Standard browser interactions work natively: full-screen video, file-upload pickers, JavaScript `alert`/`confirm`/`prompt` sheets (with a **Don't allow more dialogs from this page** checkbox), macOS Keychain client certificates for mTLS logins, and confirmation sheets before a page hands off to an external app (`slack://`, `mailto:`, authenticator apps, with an **Always allow** option).

### Console drawer and Web Inspector

Click the terminal icon in the browser toolbar to toggle the **Console** drawer beneath the page. It captures `console.log`, `info`, `warn`, and `error` output, uncaught JavaScript errors, unhandled promise rejections, and failed `fetch` or `XMLHttpRequest` calls (HTTP 4xx/5xx or network failures), keeping up to 200 entries per tab while scrubbing bearer tokens and API keys from messages and stripping query strings and fragments from logged URLs.

- When the drawer is closed and the page has errors, the toolbar icon turns red and a compact footer bar (`N console / network errors`) appears under the page. Clicking the footer opens the drawer filtered to **Errors**; clicking the toolbar icon opens **All**.
- Inside the drawer, switch between **All** and **Errors**, click **Copy** to copy the shown lines, or click **Clear** to empty the buffer (this also clears what the agent reads via `browser_console_logs`). Auto-scrolling pauses while your pointer rests over the list so you can read older entries.
- For full DOM, CSS, and network inspection, Web Inspector is enabled on every tab and popup: right-click the page and choose **Inspect Element**, or attach from Safari's **Develop** menu.

## Agent-driven browsing and human handoff

Agent browser control is off by default for every session. Turn it on whenever you want the model to inspect your running app, click through a flow, read console errors, or take screenshots.

1. Click the **Agent Off** pill in the browser toolbar, or run `/browser pane` in [the composer](composer.md).
2. Ask the agent to check a page, for example: "Open `http://localhost:3000`, submit the discount form on `acme-api`, and tell me why the total is wrong."
3. Turn control off again by clicking **Ready** in the toolbar and choosing **Turn Off Agent Control**, or by running `/browser off`.

!!! note "Side-pane browser vs. external Chrome"
    `/browser pane` drives Pcode.app's built-in browser. If you need Chrome extensions, full file downloads and uploads via Playwright, or want the agent to join an existing Chrome or Edge window, `/browser launch` and `/browser attach` remain available; see [Browser (per conversation)](../tools.md#browser-per-conversation).

### Agent status pill and live overlay

The pill on the right of the browser toolbar shows who holds the active tab and lets you switch states with one click:

| Pill state | Dot | What it means | Clicking it |
| --- | --- | --- | --- |
| **Agent Off** | Gray | Agent browser tools are off for this session | Turns on agent control (`/browser pane`) |
| **Ready** | Green | Agent control is on; tab is idle | Opens a menu with **Pause on This Tab** and **Turn Off Agent Control** |
| **Driving** | Accent | Agent is actively running actions on this tab | Pauses the agent and hands control of this tab to you |
| **Paused** | Orange | Agent is paused by you or waiting for a handoff | Resumes the agent on this tab |

While the agent is acting, the page shows an accent border, highlights each clicked or typed element with a ring, and displays a floating caption such as `Opening localhost`, `Clicking 'Apply discount'`, or `Typing into 'Coupon code'` (typed values and sensitive inputs never appear in captions). When a tab is paused or waiting for you, the border turns orange, the tab pill gets an orange dot, the **Browser** inspector tab pulses, and the session's sidebar globe turns orange.

### What the agent can do

With `/browser pane` enabled, the session receives twelve browser tools plus a dedicated `browser` sub-agent (which shares the same side-pane tabs so multi-step browsing stays out of your main context):

| Tool | What it does |
| --- | --- |
| `browser_navigate` | Loads a URL in the browser and waits for it to finish |
| `browser_snapshot` | Returns visible page text and interactive elements labeled with `@e1`, `@e2`, ... refs |
| `browser_click` | Clicks an element by its `@eN` ref |
| `browser_type` | Types into an input or textarea by ref, optionally submitting the form |
| `browser_scroll` | Scrolls `down`, `up`, `top`, or `bottom` |
| `browser_screenshot` | Captures a PNG screenshot of the visible viewport |
| `browser_console_logs` | Reads buffered console logs, JS errors, and failed `fetch`/XHR requests (optional `clear`) |
| `browser_request_human` | Pauses the browser with a reason banner until you click **Resume Agent** or **Cancel** |
| `browser_tabs`, `browser_new_tab`, `browser_switch_tab`, `browser_close_tab` | Lists, opens, switches, and closes tabs in the session's browser |

The agent stays pinned to the tab it started on (or last opened or switched to), so clicking another tab to read documentation does not redirect the agent's clicks onto your tab. Actions such as `browser_navigate`, `browser_screenshot`, `browser_request_human`, `browser_new_tab`, and `browser_switch_tab` open the inspector to **Browser** automatically if it is closed.

### Human handoff, sign-in pause and password fill

You never need to paste a password, 2FA code, or session cookie into chat. Pcode keeps credentials out of the model's view and hands control back to you whenever a page needs a human:

- Whenever an agent navigation, click, or form submission lands on a sign-in page it has not already handed off in that profile, Pcode switches to that tab, pauses automatically, and displays an orange handoff banner.
- When a page requires 2FA, a passkey, a CAPTCHA, or manual confirmation, the agent calls `browser_request_human` with a short explanation shown in the banner.
- You can take control at any moment by clicking **Driving** in the toolbar (or choosing **Ready > Pause on This Tab**). Incoming agent actions wait until you click **Resume Agent**, or click **Cancel** to abort the waiting step.
- Password fields, one-time-code fields, payment inputs, and any field you type into or fill from a password manager appear as `[REDACTED]` in snapshots, are masked in screenshots (along with cross-origin iframes), and are refused by `browser_type`.
- If the 1Password CLI (`op`) or Bitwarden CLI (`bw`) is installed, a key button (**Fill from 1Password**, **Fill from Bitwarden**, or **Fill** when both are present) appears in the toolbar and inside the handoff banner on login pages. Clicking it pauses the agent on that tab, unlocks your vault (Touch ID for 1Password, or Bitwarden Desktop biometrics / a master-password prompt for Bitwarden), and fills username, password, and TOTP directly into the page without ever sending secrets to the agent. If multiple logins match, or the form lives in a cross-site embedded frame or on a shared hosting domain, a popover asks you to pick and confirm the login first.

### Site trust prompts

Before the agent opens or acts on a site that is not already trusted, Pcode shows a confirmation sheet: **The agent wants to open `<host>`**.

| Button | What it does |
| --- | --- |
| **Block** (default for `Return`) | Stops the navigation and reports the block to the agent. Unanswered prompts also block automatically after 5 minutes |
| **Allow Once** | Lets the agent use that host in the current tab until the tab navigates to a different host |
| **Always Allow** | Adds that host (and its subdomains) to your **Trusted** list in Settings |

`localhost`, `127.0.0.1`, and `[::1]` are always allowed so local dev servers work without prompts. Your own manual browsing is never gated by trust rules.

## Global Browser

Press `⌥⌘G`, choose **View > Global Browser**, or click the globe button in the sidebar toolbar to open the **Global Browser**. Unlike the inspector's **Browser** tab, the Global Browser belongs to no project or session, stays put while you switch sessions, and never accepts agent control. Use it for documentation, pull requests, dashboards, or reference pages you want open across several sessions.

![Global Browser open full-width inside Pcode.app showing the Acme Supply Orders page and Attach toolbar menu](../assets/screenshots/app/global-browser-light.png#only-light)
![Global Browser open full-width inside Pcode.app showing the Acme Supply Orders page and Attach toolbar menu](../assets/screenshots/app/global-browser-dark.png#only-dark)

*Global Browser (⌥⌘G) expands across the workspace for shared browsing and lets you attach a tab to any session.*

The Global Browser opens full-width inside the main window over the session area, showing the current page title in the title bar. Click the window icon in the toolbar to **Pop out into separate window**, or close it with `×`, `⌘W`, `⌥⌘G`, `⇧⌘F`, or `Esc` (when focus is outside web page content) to return to your session.

Popped out, it runs as a separate resizable macOS window that remembers its size and position, so you can keep it beside Pcode or on another display. Click **Dock in main window** in the toolbar to bring it back, or press `⌘W` to close it. Pressing `⌥⌘G` focuses the popped-out window when it is in the background, or closes it when it is already focused.

### Moving tabs between Global Browser and sessions

You can move live tabs between the Global Browser and any session's Inspector Browser without reloading pages or losing sign-in state:

- From a session's **Browser** tab, click the **Detach to Global** icon in the toolbar (or right-click a tab pill) to choose **Detach to Global** (or **Detach Current Tab to Global**), **Detach All N Tabs to Global**, or **Pop Out to Window** / **Pop Out All N Tabs to Window**. Detaching is disabled while the agent is actively mid-action on that tab.
- From the Global Browser, click **Attach** in the toolbar (or right-click a tab pill) and pick an open session to attach the current tab or all tabs to it. Moving the last tab closes the Global Browser and opens that session's **Browser** tab.

## Browser settings and profiles

Open **Settings > Browser** (`⌘,`) to configure links, agent site trust, and search. Browser profiles are shared with Pcode's account profiles under **Settings > Profiles**; see [settings, profiles and usage](settings.md) for the full Profiles walkthrough.

![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-light.png#only-light){ .shot-medium }
![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-dark.png#only-dark){ .shot-medium }

*Settings > Browser controls link handling, site trust rules for agent browsing, and your default search engine.*

| Setting | Options and default | What it controls |
| --- | --- | --- |
| **Profiles** | **Manage Profiles…** button | Jumps to **Settings > Profiles**, where each profile keeps its own cookies, site storage, and browsing history |
| **Open Links In** | **Default Browser** (default) or **Pcode Browser** | Where `http://` and `https://` links clicked in a session's transcript or terminal open. **Pcode Browser** opens them in that session's **Browser** tab using its project profile; non-web links such as `mailto:` still go to macOS |
| **Agent Sites** | **Ask for New Sites** (default) or **Allow All but Blocked**, plus **Trusted** and **Blocked** host lists | Which hosts the agent may open without a confirmation sheet. Entries match subdomains; **Blocked** overrides **Trusted**; `localhost`, `127.0.0.1`, and `[::1]` are always allowed. Bare public suffixes (such as `com` or `co.uk`) are rejected, and shared hosts (such as `vercel.app` or `github.io`) require an explicit `*.` wildcard like `*.vercel.app` |
| **Search** | **Google** (default), **DuckDuckGo**, **Bing**, **Kagi**, or **Custom** | Search engine used when address bar text is not a URL. **Custom** takes an `http://` or `https://` template containing `%s` (falls back to Google if invalid) |

### Per-profile browser controls

In **Settings > Profiles**, each profile includes a **Browser** section. Turn off **Allow agent to control this profile's browser tabs** (on by default) for any profile whose accounts should stay off-limits to the agent; tabs in that profile are hidden from `browser_tabs` (title and URL withheld) and every agent browser tool refuses them. Use **Clear Browsing History…** to wipe that profile's address-bar suggestions while keeping its cookies and logins intact.

New tabs in a session automatically use the profile matched to that project's folder (or its per-project override). Deleting a custom profile closes any open tabs using it and removes its browser cookies, site data, and history along with its stored AI logins; the built-in **Default** profile cannot be deleted.

## Keyboard shortcuts

For every app-wide shortcut, see [keyboard shortcuts](shortcuts.md).

| Keys | Action |
| --- | --- |
| `⌥⌘4` | Open the session inspector to **Browser** (toggles Global Browser when no session is selected) |
| `⌘I` | Show or hide the inspector |
| `⇧⌘F` | Expand the inspector to full width, or restore the split (also closes a docked Global Browser) |
| `⌥⌘G` | Show or hide **Global Browser** (**View > Global Browser**; focuses or closes it when popped out) |
| `⌘W` | Close a docked Global Browser or a popped-out Global Browser window |
| `Esc` | Close a docked Global Browser when focus is outside web page content; in the address bar, close suggestions then revert and leave the field |
| `↑` / `↓` | Move through address bar suggestions (`↓` reopens suggestions after `Esc`) |
| `Return` | Navigate to the typed address or selected suggestion |
