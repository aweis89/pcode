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

- Native toolbar button **"Fill from 1Password / Bitwarden"** using `op` / `bw` / `rbw` matched strictly by `URL.host`.
- Automatic auth-wall detection (pause before agent actions if a newly loaded page presents a login/OTP form).
- TOTP autofill and passkey/OAuth helper polish.

### v3 — Localhost Dev-Loop & Power Features

- **Point & Ask (Element Picker):** Click any element in the Browser pane to insert its selector, text, computed styles, or a cropped screenshot into the Pcode composer.
- **Named `WKWebsiteDataStore` Profiles (macOS 14+):** Switch between `Default` (persistent), `Ephemeral` (clean-room testing), and per-project profiles.
- **Viewport Presets:** Quick Desktop / Tablet / Mobile width toggles inside the pane.
- **Origin Guardrails:** Auto-allow `localhost`/`127.0.0.1`, confirm before navigating to new external origins or submitting non-local forms.
- **Untrusted-Content Framing:** Wrap page snapshots/text in explicit untrusted-data boundaries for stronger prompt-injection defense.
