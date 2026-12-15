# Bitwarden extension lab (experiment branch only)

Compare a publisher release against [native Fill](login-benchmark.md#native-fill-baseline-and-remaining-priorities). This is not a production feature or a reason to replace the working native integration.

## Build and launch

On a Mac set up to build Pcode, run `app/scripts/bitwarden-lab.sh` in the experiment checkout. Use the **Launch.command** path printed at the end. Each build has its own bundle ID, preferences, WebKit storage and extension directory. Reuse the same launcher when checking persistence; rebuild for a clean lab. Do not use `make app`, copy anything into `builds/current`, or start the normal app from the lab.

The launcher starts the browser-only Debug app with a minimal environment and separate state, configuration, host and session directories. The lab doesn't launch a coding workspace. It sets manual sign-in, removes native Fill providers and disables agent access. This separates integrations for comparison, not OS-level isolation: the macOS account and clipboard are still shared. The lab does not provide a desktop messaging host. Do not pair it to a personal desktop vault, use a personal account, or approve a real Touch ID request.

The build script downloads [Bitwarden's Firefox 2026.11.1 ZIP](https://github.com/bitwarden/clients/releases/tag/browser-v2026.11.1), not a Chrome or Safari package. Both the script and installer check the publisher SHA-256. No archive or third-party source belongs in git. The Firefox package already uses a Manifest V2 background page. It still runs through Pcode's standard WebKit compatibility preparation, but needs no Chrome worker conversion, numbered chunk replay or lab keep-alive.

## Manual comparison, human only

1. Start with a disposable Bitwarden account containing nothing but a dummy login for `https://login.example.test/`. Use a unique throwaway password and no personal recovery material. Don't put account details in chat, scripts, command arguments, screenshots or logs.
2. In the lab, choose **Install Bitwarden…**. Read the permission sheet before deciding. The extension can request broad site access and clipboard access. Decline if the environment isn't suitable. Use a dedicated macOS account if needed.
3. Choose **Open Bitwarden** and sign in inside the popup, never on the fixture. If needed, skip onboarding. Check sign-in, 2FA and cancellation. The local HTML page has a reserved test origin, no submit button and a policy forbidding submission. It is not a live website.
4. Reset the test page. Check whether the extension recognizes the origin and fills the two dummy fields on explicit request. Choose **Unrelated site** to open a different local test origin in a second tab. The first login should not be offered as a match there. Record only yes/no, timing and the error category. Leave automatic fill on page load off. Do not infer that content scripts injected just because the popup opened.
5. Lock the test vault, reopen, wait ten minutes, change tabs and restart the same lab. Verify locking, session persistence, correct page targeting, manual fill and failures after cancellation. Check for unexpected background filling. Stop if the wrong account or site receives a fill.
6. Sign out of the test account, remove its test data and quit the lab. Deleting the launcher directory alone does **not** wipe macOS WebKit or application support data. Never delete the normal Pcode profile when cleaning up a lab.

## Automated checks, no account

Use the verified ZIP **before** signing in anywhere. No package is taken from an installed vault. The optional test grants extension permissions only inside a fresh temporary profile and supplies no account credentials. The sign-in probe requires `PCodeTestDisplay.screen`; it must not fall back to a physical monitor. A background lab launch (`PCODE_BACKGROUND_LAUNCH=1`) also requires a virtual display and stays hidden if creation fails.

```sh
unset TEST_RUNNER_PCODE_EXTENSION_PROBE_LOGIN TEST_RUNNER_PCODE_TESTS_VISIBLE PCODE_TESTS_VISIBLE
TEST_RUNNER_PCODE_EXTENSION_PROBE="$lab/bit-dist-firefox-2026.11.1.zip" \
TEST_RUNNER_PCODE_EXTENSION_PROBE_PERSISTENT=1 \
TEST_RUNNER_PCODE_EXTENSION_PROBE_SIGNIN=1 \
TEST_RUNNER_PCODE_EXTENSION_PROBE_IDLE_SECONDS=600 \
make app-test ONLY='PCodeBrowserExtensionTests/probeRealExtension\(\)'
```

Verify a nonzero pass count in the `.xcresult`. The test installs a copy, starts the background, opens the real popup, waits for an editable email field, checks that snapshot, screenshot and click actions are refused, closes the popup, waits, reopens and repeats the checks. This does not test a logged-in vault. A separate simulated extension exercises redaction of silent writes. Neither test proves that an agent can safely drive an authenticated site: page-load fill and submission remain separate risks.

## Observations on macOS 27.2.1

| Official Firefox ZIP | Result with the standard Pcode compatibility layer |
| --- | --- |
| 2026.11.1 | Installed from the verified archive. Email field reachable at startup and on reopen after 600 seconds. A second run verified a different popup web view after 45 seconds. |
| 2026.11.0 | Verified archive, email field reachable at startup and in a different popup web view after five seconds. |

The ten-minute run retained a Swift reference to the first popup, so it measures **reopen**, not destruction or a browser restart. The shorter runs used a weak reference and checked the reopened popover was actually shown. The probes found the agent block active, rejected snapshot/screenshot/click, and reported no WebKit extension errors. The signed-in content script and vault are untested. This is encouraging compared with the Chrome-specific workaround, but is not an end-to-end sign-in result.

## Locked popup after sign-in

On the Firefox 2026.11.1 test profile, reopening the popup after submitting the login showed a persistent locked spinner. A working email field on a fresh install did not catch this. Diagnostics pointed to two missing WebKit features:

- `Symbol.dispose` was absent when the SDK registered resources. Bitwarden's generated TypeScript `using` helper threw during unlock. Provide missing disposal symbols **before** the SDK loads in the popup and background; do not replace native implementations.
- The MV2 background accessed `chrome.scripting.ExecutionWorld` when constructing MV3 options. Provide the enum only, not an execution method or additional permissions.

After the compatibility change the same profile, without clearing storage, displayed a password field on two virtual-display launches. The second check verified an editable `bit-master-password-lock` input with no visible spinner. Neither error recurred. This verifies rendering only: authenticated unlock, sync and a dummy fill still need separate confirmation. Do not log field values, account names or screenshots of the signed-in popup.

Keep any future extension option off by default and scoped to an explicitly selected profile. Require actual disposable-account results, an upgrade test, and agent isolation during and after filling before proposing a merge. Keep native Fill independently selectable; never enable two simultaneous providers by default.
