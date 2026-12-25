# Passkeys / WebAuthn in the Pcode browser

**Status: no managed passkey entitlement in local ad-hoc builds.** The observer
in `BrowserPasskey.swift` leaves the WebAuthn request and its result alone.
On a non-conditional `NotAllowedError` or `NotSupportedError`, the user can open
the site in Safari. These errors can also mean cancellation. Safari gets the path
without query or fragment, never userinfo. Its cookies do not transfer back, so
this isn't a way to authenticate a Pcode tab. Prefer a site's password option
when the user needs to continue in Pcode.

## Why

WebKit in a third-party app doesn't run WebAuthn itself. It hands the ceremony to
AuthenticationServices, and the system only completes it for a relying party (RP) the
calling app is allowed to act for. On macOS there are two ways to get that permission:

1. **`com.apple.developer.web-browser.public-key-credential`**. This entitlement says
   "this app is a web browser and may request passkeys and security-key credentials for
   any RP". Chrome and Firefox both ship it:

   ```sh
   codesign -d --entitlements - --xml "/Applications/Google Chrome.app" | plutil -p - | grep public-key
   # "com.apple.developer.web-browser.public-key-credential" => true
   ```

   They don't use WKWebView. They call the browser-only AuthenticationServices API
   (`ASAuthorizationWebBrowserPublicKeyCredentialManager`,
   `ASAuthorizationWebBrowserPlatformPublicKeyCredentialProvider`,
   `ASAuthorizationWebBrowserSecurityKeyPublicKeyCredentialProvider`, macOS 13.3+), which
   takes a page's client data instead of an app-bound RP. For a WKWebView app, the same
   entitlement is what lets WebKit's AuthenticationServices path accept arbitrary RPs.
   (Safari has its own private `com.apple.webkit.webauthn` entitlements.)
2. **Associated domains (`webcredentials:<domain>`)**. A non-browser app can only use
   passkeys for domains it lists, and each domain has to list the app's Team ID + bundle
   ID in its `apple-app-site-association` file. That's for an app's own backend, not for
   browsing Google, GitHub or Okta.

Both are **provisioning-profile entitlements**. They need a Developer ID Team ID and an
App ID with the capability enabled, plus a provisioning profile embedded in the app.
Local builds are signed ad-hoc or with a self-signed certificate that has no Team ID
(`app/scripts/brand.sh`, `app/scripts/local-identity.sh`), and Pcode's
release signing uses a bare entitlements file. If you add either key to
`app/macos/Release.entitlements` without a matching profile, AMFI refuses to launch
the app ("code signature invalid" / "No matching profile found"). That's why it isn't in
this repo.

Hardware security keys are assumed to go through the same gate (WebKit routes both through
AuthenticationServices on recent macOS); not verified.

## What it would take

1. Check [Apple's browser requirements](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential).
   The organization Account Holder must request the managed capability. `brand.sh`
   registers HTTP and HTTPS; registration alone is not approval. Demonstrate URL
   entry, web search or web bookmarks **on launch**, and direct rendering of
   arbitrary HTTP(S) destinations in the default configuration. A browser hidden
   behind another workspace view may not qualify. Ask Apple before changing signing.
2. Make a Developer ID provisioning profile for `com.pcode.terminal` that includes it.
3. In the release build: embed the profile as `Contents/embedded.provisionprofile`, add
   `<key>com.apple.developer.web-browser.public-key-credential</key><true/>` to
   `Release.entitlements` (plus `com.apple.application-identifier` and
   `com.apple.developer.team-identifier`, which profile-backed entitlements need), and sign
   with the Developer ID identity. Local ad-hoc builds have to keep it out, so `brand.sh`
   needs a separate entitlements file (or to drop the key) when `CODESIGN_IDENTITY=-`.
4. Check that WKWebView picks it up (webauthn.io, passkeys.dev). If it doesn't, the fallback
   is the Chrome/Firefox route: intercept `navigator.credentials` in a page-world script,
   run the ceremony through the `ASAuthorizationWebBrowser*` providers with the page's
   client data (origin from the frame's `securityOrigin`, never from page JS), and hand
   back the result. That's a big, security-sensitive feature, so only do it once the
   entitlement is in hand.

## Verified vs. assumed

- Verified on this Mac: Chrome and Firefox carry the entitlement. Safari uses private
  `com.apple.webkit.webauthn*` entitlements. The `ASAuthorizationWebBrowser*` APIs exist in
  the macOS SDK. The SDK headers don't name the entitlement; Apple's documentation does.
- Not tested here: an actual WebAuthn call inside Pcode's WKWebView, or how Apple's approval
  process works today. The `NotAllowedError` behavior and the WKWebView entitlement pickup
  come from Apple's docs and WebKit's design, not from a run in Pcode.
