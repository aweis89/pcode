# Browser password management roadmap

**Direction: extension first, Bitwarden first.** Recommend the official Bitwarden
extension for new setups once the release criteria below pass. Keep native Fill
as a fallback. Recommended does not mean installed, enabled, paired with Desktop,
or shared with an agent without the user's consent.

**Implemented for evaluation:** [the pinned Bitwarden shield](../docs/app/browser.md#use-bitwarden-in-the-main-browser)
opens a protected view inside Browser. With explicit approval, website tabs
can use an existing profile’s cookies while agent control is off for that
profile. The extension controller, vault storage and tab registry stay separate.
Re-enabling agent control closes the view before the grant takes effect; it
does not sign out of websites. CLI Fill remains a fallback for regular tabs.

**Next validation:** test a real account across app restart, lock, sleep and
Desktop reconnect. A synthetic extension storage marker survived reopening and
was absent after local removal. That is not a test of signed-in vault behavior.

## What we know

- [In-tab sign-in](../docs/app/browser.md#use-bitwarden-in-the-main-browser)
  runs a verified Firefox package adapted for WebKit. The vault uses separate
  persistent storage. Protected website pages use the originating profile’s
  website store with consent. The protected view excludes agents and native Fill.
- A user confirmed username and password autofill in the isolated lab, then
  confirmed biometric unlock in the integrated trial. That is stronger evidence
  than opening a popup or seeing “Desktop connected,” but does not establish
  restart behavior, upgrade safety, or agent isolation in everyday use.
- Native Bitwarden Fill also worked with Touch ID on Gmail. The
  [WebKit benchmark](login-benchmark.md) measures native field selection, not
  successful sign-ins. Rebuilding the extension's broader features would leave
  Pcode maintaining a second password manager UI and autofill engine.

The provider owns vault storage, sync, unlock, generation, saving, and field
matching. Pcode owns the browser integration, permission prompts, profile
boundaries, and handoff between the user and the agent. Do not build a Pcode
vault, collect master passwords, or pass CLI session keys to extensions.

## 1. Put Bitwarden on the main browser toolbar

- [x] Show a pinned Bitwarden setup shortcut beside the address bar. After
  explicit approval, switch into a human-only profile. One click opens Bitwarden's own popup
  for the active tab, without a trip to Settings or a separate trial window.
  Let users pin and unpin from the overflow menu. The shortcut preference
  applies across Browser; the extension only runs in the dedicated profile.
- [ ] Make the button keyboard accessible and label it “Open Bitwarden” for
  VoiceOver. Escape closes the popup and returns focus to the button. Dismiss
  the popup on tab or profile change so it never targets the previous page.
- [ ] Offer setup under **Settings → Browser → Passwords & Login**. Show the
  verified package version, installation state, and desktop connection separately.
  Don't infer vault state from a port.
- [x] Give the profile its own WebKit website data, extension storage and grants.
  Persist the installation, not an unlocked session.
- [ ] Verify Bitwarden's lock policy across idle, sleep, browser restart, and
  Desktop restart.
- [ ] Keep desktop pairing optional and specific to the verified extension.
  Test approval, refusal, Touch ID cancellation, Desktop unavailable, revocation,
  and reconnect. Initial login and 2FA remain Bitwarden's responsibility.
- [ ] Provide disable, sign-out, and removal flows with clear local versus synced
  effects. Prove cleanup by reopening and recreating the profile. Do not promise
  deletion merely because an extension folder or controller was removed.

**Exit:** after restarting, a user can open Bitwarden from the pinned icon,
unlock and fill the active tab without reinstalling or opening Settings.
Another profile cannot see the vault, site sessions, or permissions.
If storage cleanup or relocking is unreliable, disable persistent use.

## 2. Make provider choice and updates safe

- [ ] Allow one fill provider per profile: Bitwarden extension, native Bitwarden
  or 1Password, or none. Preserve existing choices. Never silently switch vaults
  or enable both fill paths. Start automation profiles with no vault.
- [ ] Verify updates before loading, explain permission changes, require approval
  for expanded access, and test rollback with compatible storage. A failed update
  must not widen access or discard the user's vault configuration.
- [ ] Use disposable accounts to test username-first and multi-account logins,
  embedded identity providers, dynamic forms, TOTP, save/update, generation,
  and unrelated domains. Test a release upgrade, not just clean installs.

**Exit:** no wrong-origin fills, unexpected submissions, cross-profile data or
unapproved permission changes. Keep native Fill available if an update breaks.

## 3. Prove agent-safe authentication before sharing tabs

Shared profiles persist a page-approval requirement independently of vault
settings. The vault view is human-only. After it closes, a fresh extension-free
view can share a reviewed preview and scroll without changing that preview.
Each click or limited text edit requires confirmation and consumes the grant.
Keep Separate remains an immutable text-only
handoff. Neither path authorizes the normal automation bridge on a vault page.
Keep unrestricted automation out of shared profiles; synthetic fixtures are not
proof of safety on arbitrary sites or against programs with local OS access.

- [ ] Pause before authentication. Block agent input, snapshots, screenshots,
  diagnostics and tab switching while the user controls login or vault UI.
  Require explicit resume. Check inline menus, popups, nested frames and tabs
  opened by the extension, including after navigation or reload.
- [ ] Keep page-load autofill off. Prove agent navigation, focus, clicks and form
  submission cannot trigger or use a fill without the user's intent. A masked
  password alone does not prevent an agent from submitting it.
- [ ] Verify no secrets reach logs, history, downloads metadata, transcripts,
  clipboard tools or Model Access. Test shell authorization separately with a
  synthetic provider and isolated OS account. Environment filtering is not an
  OS security boundary.
- [x] Refuse agent click, type, key, hover, drag, select and fill actions while a page
  (or any registered frame) holds a password, one-time code or Fill value the agent
  didn't type (`hasPendingCredential`, gated in `performAgentAction`). The Playwright
  tools (`/browser launch|attach`) do the same, also refusing `execute_js` and
  `save_file(selector=)`, and scrub those values from text results (not screenshots).
  Their frame sweep fails open for a frame that doesn't answer within 1 s. This covers *use*; whether agent navigation or
  focus can *trigger* an extension fill still needs testing with real extensions.
- [x] Deny sandboxed shells the Bitwarden/1Password app and CLI data, Pcode Browser
  extension storage and history, and Chromium logins, cookies and extension
  storage. `"deny_clipboard": true` blocks the pasteboard service (always on in
  remote profiles); it stays opt-in locally because agents use `pbcopy`.
- [ ] Treat access to an authenticated site as a separate grant from permission
  to sign in. Require confirmation for consequential actions after login.

**Exit:** if any of these boundaries cannot be enforced, keep vault-enabled
profiles human-only. Do not require agent sharing to ship the human-only feature.

## 4. Evaluate 1Password and maintain the fallback

- [ ] Evaluate official 1Password extension builds, supported desktop pairing,
  biometric unlock and the same isolation tests. Don't assume Bitwarden's desktop
  connector works for another provider. Retain `op` for existing users.
- [ ] Maintain `bw` and `op` for security, compatibility and regressions. Defer
  native vault UI, password generation, saving and major classifier expansion
  unless measured gaps justify them.
- [ ] Track [website passkeys](browser-passkeys.md) separately. Touch ID unlocking
  a vault is not WebAuthn authentication to a site.

For each milestone record the macOS, extension and Desktop versions, scenario,
result and failure category. Never record account identifiers, credentials,
vault contents, authentication screenshots or raw connector messages.
