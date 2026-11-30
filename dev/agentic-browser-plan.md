# Agentic Side-Pane Browser (`WKWebView`)

Design plan for an embedded, agent-drivable browser inside Pcode.app's right-hand Session Inspector.

## Motivation

Pcode already supports `/browser launch` and `/browser attach` via Playwright + Chrome CDP (`src/pcode/browser.py`, `src/pcode/extensions/browser.py`). That works well for full Chrome sessions, but has three everyday friction points in Pcode.app:

1. **Window juggling:** Chrome lives in a separate macOS window, so watching the agent or taking over for a login breaks flow.
2. **Auth walls:** Logging in requires switching windows, typing or autofilling credentials, and telling the agent to continue. Typical agentic browsers either expose filled fields back to the model or can't integrate with password managers at all.
3. **Heavyweight dev loop:** For `localhost:<port>` iteration, spinning up Playwright + Chrome just to inspect a UI, read console errors, and grab a screenshot is slower than an embedded view.

An embedded `WKWebView` tab in the Session Inspector solves all three while reusing Pcode's existing Unix-socket RPC channel (`PCodeHostRPCClient` <-> `SessionHost`).

## Trade-offs (`WKWebView` vs. Chrome CDP)

| Aspect | `WKWebView` side-pane (`/browser pane`) | Chrome CDP (`/browser launch` / `attach`) |
| --- | --- | --- |
| Startup & footprint | Instant, native macOS, zero extra binary | Launches Chrome + Playwright driver |
| Human-in-the-loop | Side-by-side next to transcript; one-click handoff | Separate window |
| JS isolation | Private `WKContentWorld` (page JS cannot see bridge) | Main world / CDP isolated worlds |
| Network inspection | JS `fetch`/`XHR` hooks (status/URL/errors, no raw bodies) | Full CDP network domain |
| Extensions | None (motivates native 1Password / Bitwarden bridge) | User's Chrome extensions |
| Availability | Pcode.app only | Terminal + Pcode.app |

Both modes coexist under `/browser`: `/browser pane` drives the embedded `WKWebView` when attached to Pcode.app, while `/browser launch` and `/browser attach` remain available for terminal sessions or Chrome-specific sites.

---

## Architecture

```
Agent tool call (e.g. browser_snapshot)
  │
  ▼
src/pcode/extensions/browser.py  (/browser pane mode)
  │  pcode.ui.browser_action(action, params)
  ▼
SessionHost / HostView._ask("browser_action", action, params)
  │  Unix socket RPC (protocol 2)
  ▼
PCodeHostRPCClient  ──►  PCodeHostRequests.handle("browser_action")
  │
  ▼
PCodeSessionPane  ──►  PCodeInspectorBrowserStore (@MainActor)
  │  WKWebView + isolated WKContentWorld ("pcode.agent.browser")
  ▼
Reply JSON (snapshot text, PNG base64, console logs, etc.)
```

### Key Design Choices

1. **Reuse `PCodeHostRPCClient`:** No separate MCP server or local HTTP daemon. `HostView.browser_action(action, params)` uses the same `self._ask(...)` path as `choose_model` and `read_secret`.
2. **Per-pane persistent `WKWebView`:** Owned by `PCodeInspectorBrowserStore` on `PCodeSessionPane`, so switching between `Changes`, `Files`, and `Browser` never reloads the page.
3. **Isolated `WKContentWorld`:** The injected bridge script runs in `WKContentWorld.world(name: "pcode.agent.browser")`, keeping DOM refs and taint tracking invisible to page scripts.
4. **Ref-based interactive snapshots:** Instead of raw HTML, `browser_snapshot` walks visible interactive elements (`a`, `button`, `input`, `textarea`, `select`, `[role=...]`, `[contenteditable]`, headings) and assigns stable refs (`@e1`, `@e2`, ...) stored in an in-memory `Map` inside the isolated world.
5. **Popup / OAuth window support:** `WKUIDelegate.webView(_:createWebViewWith:...)` opens `window.open` / `target="_blank"` popups in a child sheet/window sharing the same `WKWebViewConfiguration` and `WKWebsiteDataStore` so Google/GitHub/Okta OAuth flows work.

---

## Zero-Knowledge Credential & Auth-Wall Design

The core security invariant: **credentials never enter the model context—not via DOM snapshots, not via screenshots, not via console/network logs, and not via JS evaluation.**

### Layers of Protection

1. **Field Tainting (`WeakSet` in isolated `WKContentWorld`):**
   - Automatically taints every `input[type="password"]`, `autocomplete` matching `password` / `one-time-code` / `cc-*`, and any field filled by a password manager or typed into by the user during human handoff.
   - `browser_snapshot` always emits `[REDACTED]` for tainted field values.
   - `browser_screenshot` temporarily masks tainted elements (opaque overlay/blur) before calling `WKWebView.takeSnapshot`, then restores them immediately after capture—preventing visible OTPs or "show password" fields from leaking into vision models.
   - `browser_type` refuses to type into password/tainted fields (directing the agent to call `browser_request_human` instead).
   - Arbitrary `eval_js` is omitted in v1 (and if added later, must be blocked on pages containing tainted fields).
   - Console/network capture strips cookies, `localStorage`, and `Authorization` headers.

2. **Auto-Pause & Human Handoff Gate:**
   - When the agent hits a login page, MFA prompt, passkey, or CAPTCHA, it calls `browser_request_human(reason)` (or the pane auto-pauses when the user clicks "Take Control").
   - The RPC call blocks while the Browser tab opens and displays a banner with the reason and **Resume Agent** / **Cancel** buttons.
   - Once the user logs in and clicks **Resume Agent**, the RPC resolves with the updated URL and title so the agent continues seamlessly on the authenticated page.

3. **1Password / Bitwarden Native Autofill (v2):**
   - Triggered only by the user from the Browser pane toolbar (never invokable directly by the agent with an arbitrary domain/item).
   - Swift queries `op` (1Password CLI with Touch ID) or `bw`/`rbw` (Bitwarden) filtered strictly by `webView.url.host`.
   - Swift injects username, password, and TOTP directly into the DOM via the isolated `WKContentWorld` using native `HTMLInputElement.prototype.value` setters + `input`/`change` events so React/Vue controlled forms pick them up.
   - All injected elements are added to the tainted `WeakSet` before values are written.

---

## High-Leverage Features (Roadmap)

### v1 — Embedded Browser, Agent Bridge, and Human Handoff (current slice)

- **Inspector Tab:** Add `PCodeInspectorTab.browser` (`"Browser"`, `globe` icon) to the right-hand Session Inspector with a compact toolbar (Back, Forward, Reload, URL bar, agent-driving indicator, Take Control / Resume Agent).
- **Persistent `WKWebView` + OAuth popups:** Per-pane `PCodeInspectorBrowserStore` using persistent `WKWebsiteDataStore`, `WKNavigationDelegate`, and `WKUIDelegate` popup sheet support.
- **Isolated JS Bridge (`WKContentWorld`):**
  - `snapshot`: Compact ref-based interactive DOM tree (`@e1`, `@e2`, ...) + page text excerpt, with tainted/sensitive fields redacted.
  - `click`, `type`, `scroll`: Actions by `@eN` ref with React/Vue-compatible input events.
  - `screenshot`: `WKWebView.takeSnapshot` PNG with sensitive fields masked during capture.
  - `console_logs`: Ring buffer of `console.log`/`warn`/`error`, `window.onerror`, `unhandledrejection`, and failed `fetch`/`XHR` status codes (4xx/5xx/network errors).
  - `request_human`: Blocking human-handoff gate with banner + Resume/Cancel controls.
- **Python Wiring:**
  - `HostView.browser_action` -> `PCodeHostRPCClient` `"browser_action"` request -> `PCodeHostRequests` -> `PCodeInspectorBrowserStore`.
  - `ExtensionUI.browser_action` (inherited by worker sub-agents too).
  - `/browser pane` subcommand in `src/pcode/extensions/browser.py` alongside `launch`, `attach`, `off`, `status`.

### v2 — 1Password / Bitwarden Autofill & Auth Wall Auto-Detection

Shipped pieces (`PCodeCredentialProvider.swift`, `PCodeInspectorBrowserStore.swift`):

- **Providers:** `op` (1Password CLI, unlocked through the desktop app / Touch ID) and `bw` (Bitwarden CLI). The app resolves binaries itself (`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `$PATH`) because GUI apps don't get the login shell's `PATH`. `rbw` is not wired yet.
  - `op item list --categories Login --format json` gives titles and `urls` without secrets; `op item get <id> --format json` is fetched only once the user picks an item (it includes the live `totp` code).
  - `bw list items --url <page>` and `bw get totp <id>`. If `BW_SESSION` isn't in the app's environment and the vault is locked, the app asks for the master password in a native secure prompt, passes it to `bw unlock --passwordenv` (never argv), and keeps the session key in memory.
  - **Touch ID for Bitwarden** (`PCodeBitwardenTouchID.swift`): `bw` has no biometric unlock, so after a password unlock (checkbox "Unlock with Touch ID next time", on by default) the app saves the *session key* (never the master password) in the login Keychain, with the fingerprint enrollment's domain state. A later locked vault asks for Touch ID, then reads the key; a changed enrollment or a key that `bw` no longer accepts (after `bw lock`) is deleted and the password prompt returns. Right-click the Fill button to forget it.
  - Why not a biometry-bound Keychain item: that needs the data-protection Keychain and a keychain entitlement, and Pcode.app is ad-hoc signed (`SecItemAdd` returns -34018). The login-Keychain item's default ACL trusts only the app that created it, so another process (an agent's shell running `security`) gets a macOS dialog rather than the key. The ad-hoc signature changes with every build, so Pcode's first read after `make app` shows that dialog too, asking for the login keychain password.
  - Limits, so nobody over-trusts it: Touch ID is enforced by app code, not the Keychain. Code running *as* Pcode.app (no hardened runtime, so DYLD injection works) or a tampered `bw` (Homebrew's `bw.js` is user-writable, and the key goes into its environment) gets the key without a fingerprint, valid until `bw lock`. The same `bw` trust gap already applied to the master password. Fixes, not done: sign with the hardened runtime (`brand.sh` needs the TCC entitlements file for that), and move to the data-protection Keychain with `.biometryCurrentSet`, which needs a team-signed build and, on macOS, usually a provisioning profile for `keychain-access-groups`.
- **Host matching (`PCodeCredentialMatcher`):** an item URL matches when the page host equals the item host or is a subdomain of it (a leading `www.` on the item is ignored). An `https` item never fills an `http` page, and a port in the item URL must match. The item is matched again against the live URL right before injection, and the JS bridge refuses unless `location.origin` still equals the origin the user filled for (guards against a redirect between picking and filling).
- **Fill flow (user only):** a key button in the Browser toolbar (and a prominent **Fill** button in the banner when the page shows a login form). Clicking it pauses the agent first (same gate as Take Control), lists matching logins (auto-fills when there is exactly one, otherwise a picker shows title + username), fetches the secret, and injects it in the agent `WKContentWorld`. Secrets never cross the host RPC; the agent has no fill tool.
- **What gets filled:** the bridge's `describeLoginForm()` reports which of username / password / OTP fields are visible so only what's needed is used. Username-first flows (fill username only), password step, and OTP step (single field or a row of `maxlength=1` boxes) all work. A `new-password`-only form (signup / change password) is never filled. The last item filled per host is remembered in memory so the OTP step is one click.
- **Tainting:** every filled element (username included) is added to the tainted `WeakSet` before its value is written, so snapshots show `[REDACTED]` and screenshots mask it.
- **Embedded login frames:** the bridge user script also runs in subframes. A subframe's bridge makes a random per-document token, drops the agent actions (snapshot/click/type/scroll), and posts the token to the `pcodeFrame` script-message handler, which is registered only in the agent content world (pages can't post to it). `PCodeBrowserTab` keeps `token -> (WKFrameInfo, securityOrigin)` from the `WKScriptMessage`, ignoring the main frame and popups. When the main document has no sign-in fields, Fill describes each registered frame (`callAsyncJavaScript(in: frameInfo)`), keeps only answers whose `location.origin` equals WebKit's security origin for that token, and `PCodeLoginFrameSelector` picks the largest frame whose form intersects the top-level viewport and is at least 200x100. Vault items are listed and matched against that frame's security origin, never the top page's. Before writing, the frame is described again, and the bridge refuses unless both `location.origin` and the document token still match. Status and picker name the frame's host ("auth.example.com (embedded)"); the remembered item for the OTP step is keyed by that host. Screenshot masking still blurs cross-origin iframes whole, and now also masks sensitive fields inside same-origin iframes.
- **Auth-wall auto-pause:** after an agent `navigate`, `click`, or `type` with `submit`, the store checks for a visible password/OTP field. If one is found and that page (origin + path) hasn't already been handed off, the action blocks in the human-handoff state ("Sign-in required on host...") until the user resumes or cancels. The tool result carries `auth_wall: {status}` and the Python tools tell the model what happened. A page is handed off once; an agent that keeps going there is not paused again.

Not yet:

- `rbw` provider, and passkeys (`WKWebView` passkey support needs the app's associated-domains entitlement).
- Embedded-frame limits: a frame hidden by `opacity: 0` or `visibility: hidden` on its `<iframe>` element still counts as visible (the cross-origin frame can't see its embedder's styles; IntersectionObserver v2 isn't in WebKit). Auth-wall auto-pause only looks at the main frame. Main-frame snapshots don't redact a filled value that the frame posts up to its embedder.
- A per-session toggle to turn auth-wall auto-pause off (for testing a local login form, say).

### v2.5 — Tabs, Profiles, Trusted Sites, Search & History, Embedded-Frame Fill

Decisions shared by every piece (workers build against these):

- **Tabs.** `PCodeBrowserTab` (new, `@MainActor ObservableObject`) owns one `WKWebView` and everything per-page: navigation state, console buffer, JS bridge calls, screenshot masking, login-form detection, fill, auth-wall checks. `PCodeInspectorBrowserStore` stays the per-pane object: it owns `tabs`, `activeTabID`, the pause / human-handoff gate (pane-wide, unchanged behaviour), and the credential picker UI state. Agent actions take an optional `tab_id` and default to the active tab. New agent actions: `tabs` (list: id, title, url, profile, active), `new_tab` (optional url), `switch_tab`, `close_tab`. Script popups (`window.open`, OAuth) stay as separate windows for now.
- **Vertical tab sidebar** on the left of the Browser pane: title + host per row, close button on hover, "+" for a new tab, a dot on the tab the agent is driving, a collapse toggle (collapsed = hidden). Remembered collapse state. ⌘T / ⌘W are not bound (they belong to the terminal); tabs are mouse-driven.
- **Profiles.** `PCodeBrowserProfile { id: UUID, name, allowAgent: Bool = true }`. A built-in "Default" profile (fixed id) uses `WKWebsiteDataStore.default()`; others use `WKWebsiteDataStore(forIdentifier: id)` (macOS 14+; on older macOS, creating extra profiles is disabled). Deleting a profile removes its data store. Each tab belongs to one profile, fixed at creation. A new tab uses the project's default profile (`projectPath -> profile id`, falling back to Default); the "+" button has a menu to pick another profile. A tab's profile shows as a small colored badge when it isn't Default.
- **Agent attach per profile.** When a profile has `allowAgent == false`, every agent action on its tabs fails with "This tab's profile (Name) doesn't allow agent control", and the agent can't open or switch to tabs in it. `tabs` still lists them (marked not controllable) so the agent can tell the user.
- **Trusted sites.** Global setting `{ mode: defaultUntrusted (default) | defaultTrusted, trusted: [String], blocked: [String] }`. An entry `example.com` matches that host and its subdomains. `localhost`, `127.0.0.1`, `[::1]` are always trusted. Enforced only for navigations the agent causes: an agent `navigate`, plus any main-frame navigation (link click, form submit, redirect) that starts while an agent action is running. In defaultUntrusted mode a host not in `trusted` prompts; in defaultTrusted mode only `blocked` hosts prompt. The prompt (sheet on the window): "Agent wants to open host" with Allow Once / Always Allow (adds to `trusted`) / Block. Block cancels the navigation and the tool returns an error saying the user blocked it. User navigations are never prompted.
- **Search.** Setting: search engine preset (Google default, DuckDuckGo, Bing, Kagi) or a custom URL template containing `%s`. Address bar input that looks like a URL (has a scheme, is localhost/an IP, or has a dot and no spaces) loads it; anything else searches.
- **History.** Committed main-frame navigations (url, title, last visit, visit count), per profile, persisted as JSON in Application Support, capped at 5,000 entries, never recorded for non-http(s) URLs. While typing in the address bar, a dropdown shows the top fuzzy matches on url + title (ranked by match quality, then visit count/recency), plus a "Search for …" row; ↑/↓ and Return pick, Esc closes.
- **Settings persistence.** One `Codable` settings object in `UserDefaults` (`PCodeBrowserSettings`), observable app-wide, edited in a "Browser" section of the app's Settings window (profiles with allow-agent toggles and per-project default, trusted/blocked lists and mode, search engine).
- **Embedded-frame fill.** The bridge also runs in subframes. Fill targets the frame whose own origin hosts the login form, matching the vault item against *that frame's* origin, not the top page's (so a Stripe/Auth0 frame only gets credentials saved for that site). Cross-origin frames stay masked in screenshots and are never read into snapshots.

### v3 — Localhost Dev-Loop & Power Features

- **Point & Ask (Element Picker):** Click any element in the Browser pane to insert its selector, text, computed styles, or a cropped screenshot into the Pcode composer.
- **Named `WKWebsiteDataStore` Profiles (macOS 14+):** Switch between `Default` (persistent), `Ephemeral` (clean-room testing), and per-project profiles.
- **Viewport Presets:** Quick Desktop / Tablet / Mobile width toggles inside the pane.
- **Origin Guardrails:** Auto-allow `localhost`/`127.0.0.1`, confirm before navigating to new external origins or submitting non-local forms.
- **Untrusted-Content Framing:** Wrap page snapshots/text in explicit untrusted-data boundaries for stronger prompt-injection defense.
