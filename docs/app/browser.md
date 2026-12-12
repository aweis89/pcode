# The built-in browser

Pcode.app embeds a real WebKit browser in each session's inspector (`⌥⌘4`). Run `/browser pane` (or click **Agent Off**) to let the agent inspect your running app, click through flows, read console errors, and take screenshots, while Pcode automatically pauses on sign-in pages, keeps password fields `[REDACTED]`, and fills from 1Password or Bitwarden without secrets ever reaching the model.

![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](../assets/screenshots/app/inspector-browser-light.png#only-light)
![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](../assets/screenshots/app/inspector-browser-dark.png#only-dark)

*The built-in Browser tab (⌥⌘4) renders local dev servers and web pages right beside your session.*

## Agent control with `/browser pane` and sign-in handoff

Agent browser control is off by default for every session. Enable it with `/browser pane` in [the composer](composer.md) (or click **Agent Off** in the toolbar), and turn it back off with `/browser off` (or **Ready > Turn Off Agent Control**).

!!! note "Side-pane browser vs. external Chrome"
    `/browser pane` drives Pcode.app's built-in browser. If you need Chrome extensions, full file downloads and uploads via Playwright, or want the agent to join an existing Chrome or Edge window, `/browser launch` and `/browser attach` remain available; see [Browser (per conversation)](../tools.md#browser-per-conversation).

### Automatic sign-in pause and redacted password fill

You never need to paste a password, 2FA code, or session cookie into chat:

- Whenever an agent navigation, click, or form submission lands on a sign-in page it has not already handed off in that profile, Pcode switches to that tab, pauses the agent automatically, and shows an orange handoff banner.
- When a page requires 2FA, a passkey, a CAPTCHA, or manual confirmation, the agent calls `browser_request_human` with a short explanation in the banner.
- You can take over at any moment by clicking **Driving** in the toolbar (or **Ready > Pause on This Tab**). Incoming agent actions wait until you click **Resume Agent**, or abort if you click **Cancel**.
- Password fields, one-time-code fields, payment inputs, and any field you type into or fill from a password manager appear as `[REDACTED]` in snapshots, are masked in screenshots (along with cross-origin iframes), and are refused by `browser_type`.
- If the 1Password CLI (`op`) or Bitwarden CLI (`bw`) is installed, a key button appears in the toolbar and inside the handoff banner on login pages. Clicking it pauses the agent on that tab, unlocks your vault (Touch ID for 1Password, or Bitwarden biometrics / master password), and fills username, password, and TOTP straight into the page without sending secrets to the agent. Multiple matching logins, cross-site embedded frames, and shared hosting domains ask you to pick and confirm the login first.

For manual help the banner can highlight a control and show what will happen next. You can opt in to resuming after following a same-site link to a different path. Login and approval handoffs require explicit resumption.

### Agent pinned to its tab

The agent stays pinned to the tab it started on (or explicitly opened or switched to), so switching to another tab to read docs never redirects the agent's clicks onto your tab.

While the agent is acting, the page shows an accent border, rings each clicked or typed element, and displays a floating caption (typed values and sensitive inputs never appear in captions). When a tab is paused or waiting for you, the border, tab pill, **Browser** tab header, and session sidebar globe flag orange. Actions like `browser_navigate`, `browser_screenshot`, and `browser_request_human` open the inspector to **Browser** automatically if it is closed.

### Tools and site trust prompts

With `/browser pane` on, the session and its dedicated `browser` sub-agent share the side-pane tabs. For example, ask it to open your app in a background tab, submit a test form, wait for a confirmation dialog and report any failed requests.

| Tool | What it does |
| --- | --- |
| `browser_navigate` | Loads a URL and waits for it to finish |
| `browser_snapshot`, `browser_find` | Read the page, dialog, viewport or subtree, including open shadow roots and accessible same-origin frames. Search, page through controls, or show only changes. Refs follow the same element within its document. |
| `browser_wait_for` | Wait for text to appear or disappear, an element state, URL substring, dialog or new download completion. A click can include the wait and return updated controls. |
| `browser_press`, `browser_select`, `browser_check`, `browser_fill_form` | Dispatch keys, choose an option, set a toggle or preflight and fill a batch of nonsensitive fields. |
| `browser_hover`, `browser_drag`, `browser_scroll_to`, `browser_history` | Interact with controls or move back, forward or reload. Synthetic events may not work on sites that require physical input. |
| `browser_click`, `browser_type`, `browser_scroll` | Clicks or types by `@eN` ref (refusing sensitive fields) and scrolls the page |
| `browser_screenshot`, `browser_click_at` | Capture a masked screenshot with optional ref labels. Coordinate clicks use viewport CSS pixels and require a fresh screenshot. |
| `browser_downloads`, `browser_upload` | Check tab download progress and outcomes. You choose the destination for saves and select upload files yourself in the native picker. Suggested paths never grant access. |
| `browser_network`, `browser_timeline` | Inspect recent main-page fetch/XHR status and timing, validation hints and nearby actions. Correlation is approximate. No headers or response bodies are recorded. |
| `browser_workflow` | Record and replay short, in-memory sequences of pane actions. Replay asks for approval and needs fresh values for typing and selection. |
| `browser_console_logs` | Reads buffered console logs, JS errors, and failed `fetch`/XHR requests |
| `browser_request_human` | Pauses the browser with a reason banner until you resume or cancel |
| `browser_tabs`, `browser_new_tab`, `browser_switch_tab`, `browser_close_tab` | Manages tabs in the session's browser |

A click reports what changed, not just that it fired. A timeout does **not** mean the action failed: check the page before submitting again. A snapshot shows up to 120 controls and 4,000 characters of text; narrow the query or use the next offset when truncated.

For downloaded OAuth client JSON, use **Settings > Profiles > Environment & Secrets**. Choose Add Variable or replace a value, select **Import client secret from OAuth JSON…**, and review the variable name and visibility before saving. This imports only `client_secret` from an `installed` or `web` client into the masked field. It doesn't send the file to the model or remove the original download.

To reuse a routine, ask the agent to start a named workflow, perform the steps and stop recording. Replay starts at the same URL and stops on missing or ambiguous targets. Record only reversible tasks: stopping does not undo earlier steps. Recordings last only for that tool instance, not across restarts or separate agents.

Before the agent opens or acts on an untrusted host, Pcode shows a confirmation sheet: **Block** (default, also auto-blocks after 5 minutes), **Allow Once** (current tab until the host changes), or **Always Allow** (adds the host and its subdomains to **Trusted**). `localhost`, `127.0.0.1`, and `[::1]` are always allowed so local dev servers work without prompts, and your own manual browsing is never gated.

## Global Browser and moving live tabs

Press `⌥⌘G` (or click the globe button in the title bar) to open the **Global Browser**. Unlike the per-session **Browser** tab, it belongs to no project or session, stays put while you switch sessions, and never accepts agent control. Keep it docked full-width over the workspace or click **Pop out into separate window** to move it onto another display. (When no session is selected, `⌥⌘4` toggles Global Browser too.)

![Global Browser open full-width inside Pcode.app showing the Acme Supply Orders page and Attach toolbar menu](../assets/screenshots/app/global-browser-light.png#only-light)
![Global Browser open full-width inside Pcode.app showing the Acme Supply Orders page and Attach toolbar menu](../assets/screenshots/app/global-browser-dark.png#only-dark)

*Global Browser (⌥⌘G) expands across the workspace for shared browsing and lets you attach a tab to any session.*

You can move live tabs between the Global Browser and any session's Browser tab without reloading pages or losing sign-in state:

- From a session's **Browser** tab, use **Detach to Global** (or right-click a tab) to move the current tab or all tabs to Global Browser, or straight into a popped-out window. Detaching is disabled while the agent is mid-action on that tab.
- From Global Browser, click **Attach** (or right-click a tab) and pick an open session to hand the current tab or all tabs over to it. Moving the last tab closes Global Browser and opens that session's **Browser** tab.

## Clean history, console debugging, and native auth

Each session's tabs stay alive in the background when you switch inspector tabs or sessions (a globe icon on the sidebar row marks sessions with an active or waiting browser; see [projects and sessions](sessions.md)).

- Per-profile history records only pages you navigate to yourself (agent navigations are skipped, up to 5,000 entries), stripping URL fragments, credentials, and token-like query parameters (`code`, `token`, `auth`, `otp`, `*_token`). Local addresses (`localhost`, `*.localhost`, IPv4, bracketed IPv6) default to `http://`, and `javascript:` URLs search instead of executing.
- The Console drawer captures `console.*` logs, uncaught JS errors, unhandled rejections, and failed `fetch`/XHR requests (up to 200 per tab), scrubbing bearer tokens and API keys from messages and stripping query strings and fragments from logged URLs. When closed, a compact footer bar flags error counts; clearing the drawer also clears what `browser_console_logs` reads. For full DOM and network inspection, right-click any page for **Inspect Element** or attach from Safari's **Develop** menu.
- Sized OAuth and SSO popups open in their own window, macOS Keychain client certificates work for mTLS logins, and external app links (`slack://`, `mailto:`, authenticators) prompt before handoff.

## Profiles, agent lockout, and settings

Browser profiles share Pcode's account profiles under **Settings > Profiles** (see [settings, profiles and usage](settings.md)). Each profile isolates its own cookies, site storage, and browsing history, and new tabs in a session automatically use the profile matched to that project's folder.

In **Settings > Profiles**, each profile has an **Allow agent to control this profile's browser tabs** toggle (on by default). Turn it off for any profile whose accounts should stay off-limits to the agent: tabs in that profile are hidden from `browser_tabs` (title and URL withheld) and refused by every agent browser tool. Use **Clear Browsing History…** in the same section to wipe address-bar suggestions while keeping cookies and logins intact.

![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-light.png#only-light){ .shot-medium }
![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-dark.png#only-dark){ .shot-medium }

*Settings > Browser controls link handling, site trust rules for agent browsing, and your default search engine.*

Configure link handling, trust rules, and search in **Settings > Browser** (`⌘,`):

| Setting | Options and default | What it controls |
| --- | --- | --- |
| **Open Links In** | **Default Browser** (default) or **Pcode Browser** | Where `http://` and `https://` links clicked in a session's transcript or terminal open (using that project's profile when set to **Pcode Browser**) |
| **Agent Sites** | **Ask for New Sites** (default) or **Allow All but Blocked**, plus **Trusted** and **Blocked** lists | Which hosts the agent may open without prompting. Entries match subdomains, **Blocked** overrides **Trusted**, bare public suffixes (`com`, `co.uk`) are rejected, and shared hosts (`vercel.app`, `github.io`) require an explicit `*.` wildcard |
| **Search** | **Google** (default), **DuckDuckGo**, **Bing**, **Kagi**, or **Custom** | Search engine for non-URL address bar input (**Custom** takes an `http://` or `https://` template with `%s`) |

See [keyboard shortcuts](shortcuts.md) for browser and Global Browser shortcuts.
