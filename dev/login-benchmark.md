# Login target benchmark

For the extension-first strategy and release criteria, see the [browser password management roadmap](browser-password-roadmap.md).

Compare `findLoginFields()` changes on a fixed corpus. Run from the checkout to test,
on a Mac set up for `make app-test`. The only fixture download is the pinned GitHub
archive; reuse it for offline runs. The runner verifies its SHA-256, reads members
without extracting them, and cleans up the temporary inputs and results.

```sh
(
  set -eu
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  rev=323ae2a1668c6bb74f1a23b9bf9f4893adc94e1b
  curl -fsSL "https://codeload.github.com/duckduckgo/duckduckgo-autofill/tar.gz/$rev" -o "$tmp/forms.tar.gz"
  uv run python scripts/login_benchmark.py "$tmp/forms.tar.gz"
)
```

The script invokes `make app-test ONLY=PCodeLoginBenchmark`. Check the aggregate
scores after the build and verify one passed test (457 fixtures) with
`xcrun xcresulttool get test-results summary --path <path printed by xcodebuild>`.
This measures changes, not a pass threshold. A missing or skipped test won't write
scores and the runner will fail.

[DuckDuckGo Autofill](https://github.com/duckduckgo/duckduckgo-autofill/tree/323ae2a1668c6bb74f1a23b9bf9f4893adc94e1b/test-forms)
has a root `LICENSE.md` (Apache 2.0). The forms include copied website fragments;
don't assume the repository license grants rights to redistribute those. Don't
check in the archive or generated inputs. No upstream code runs.

## Method

- Use every immediate `test-forms` filename ending `_login.html`, `_signup.html`
  or `_checkout.html`, not the upstream test index or its expected failures.
- Rebuild markup from a short allowlist of form structure, input attributes and
  `data-manual-scoring`. No values, event handlers, URLs for loading resources,
  scripts, text nodes or CSS. Pass markup as data to a nonpersistent blank
  WKWebView with page scripts disabled, navigation denied and a deny-all CSP.
  Replace the body per fixture; call the production bridge's classifier in an
  isolated world and compare its DOM element indices. Never fill or submit.
- Score once per login fixture per role with a corresponding annotated input.
  Accept `username` or `emailAddress` for username, `password` or `password.current`
  for password. Split ` OR ` alternatives. Any matching input counts; both hits
  need not belong to the same subform. `missed` means no pick, `wrong` a different
  input. Count picks without gold separately. Multiple-password counts include
  all password inputs, not only visible candidates.
- For signup and checkout, count any login pick as a potential false positive and
  break down the selected annotations (`-` means unlabeled). This is a risk proxy:
  a fragment may also contain a real login. One checkout has no retained labels.
  These are not actual fills or leaks. Static structure can expose normally hidden
  controls and omit dynamic ones. No site behavior, frame routing, OTP or credential
  retrieval is tested. The results are not population estimates.

## Baseline

`cf0f70d3` classifier, macOS 27.2.1, Xcode 27.3. Of 282 login fixtures:

| Role | Correct / annotated | No pick | Wrong input | Pick without gold |
| --- | ---: | ---: | ---: | ---: |
| Username | 237/280 (84.6%) | 38 | 5 | 0 |
| Password | 237/266 (89.1%) | 29 | 0 | 2 |

Both matched on 224/264 (84.8%) with both labels. Of the misses, 23/38 username
and 21/29 password misses had multiple password inputs. Investigate form-scoped
selection rather than relaxing the global password-confirmation guard outright.

| Context | Any target | Username | Password | Both |
| --- | ---: | ---: | ---: | ---: |
| Signup | 56/150 (37.3%) | 56 | 45 | 45 |
| Checkout | 15/25 (60%) | 14 | 3 | 2 |

Two checkout password picks were labeled `cardSecurityCode`. Prioritize excluding
card fields even when masked. Six signup password picks were `password.new`;
13 checkout username picks were `emailAddress`. Test stronger registration cues
and require login evidence before treating a contact email as username-first.

## After grouping by form and excluding payment and registration inputs

Same corpus, WebKit and machine as above. The classifier picked both login fields
on 229/264 (86.7%). Username: 238/280 correct, 41 missed, 1 wrong. Password:
239/266 correct, 27 missed, 0 wrong, 2 picks without annotations. The test has
no focused input, so ties between two equally likely forms count as misses.

| Context | Any target | Username | Password | Both |
| --- | ---: | ---: | ---: | ---: |
| Signup | 29/150 | 28 | 25 | 24 |
| Checkout | 1/25 | 1 | 1 | 1 |

Neither card security field was picked. The remaining checkout password target
is annotated `password`. One signup pick marked `password.new` has an explicit
`current-password` attribute. These are reasons to require user interaction, not
proof that every page is safe to fill. Do not use the scores to enable page-load
fill. For a follow-up, compare a classifier-only upstream implementation against
these same inert fixtures before adopting its vault messaging or UI.

## Extension compatibility checks

Try official builds in this order: Safari if it needs no Safari-only native host,
Firefox, other cross-browser builds, then Chrome-specific builds. Prefer Firefox
as a starting point because its MV3 [background scripts](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/background)
run in event pages, which WebKit also supports, rather than Chrome’s service workers.
[Mozilla still supports MV2 alongside MV3](https://blog.mozilla.org/en/firefox/firefox-manifest-v3-adblockers/),
but choose by required APIs and test results, not manifest version alone.

- Compare publisher builds before patching a bundle. On macOS 27.2.1, Bitwarden
  2026.11.1’s Chrome MV3 worker reached sign-in 0/3 times. Its Firefox MV2 build
  already supplied a background page, avoiding a fragile Webpack chunk rewrite.
  Compare actual manifest features, not just browser names or MV versions.
- A responsive popup can be blank. Reselect the test tab after onboarding, verify
  a usable control, then test unlock, fill, wrong-origin refusal, idle reopen and
  relaunch separately. Check that agent actions are blocked in extension UI and
  that silent fills stay masked after it closes. Keep page-load autofill off.
- Use a disposable account in a fresh profile, with native Fill disabled. Record
  versions and failing API names, not vault contents, screenshots or raw logs.
  WebKit may lack JavaScript features (`Symbol.dispose`) as well as extension
  APIs (`scripting.ExecutionWorld`). Never fake a permission grant to fix startup.

### Browser extension functional audit

On macOS 27.2.1, the Firefox builds below were exercised on synthetic pages. No signed-in GitHub session or real article is needed. The test host approves the pinned packages in throwaway profiles. Like any extension, the packages may make their own network requests. Do not use a personal profile. An XPI is imported as ZIP data, not run by Firefox.

| Build | Probe | Result |
| --- | --- | --- |
| Vimium 2.4.2 | A native J key event scrolls only the enabled fixture on a private display | Pass |
| Dark Reader 4.9.137 | Light page switches to dark scheme and computed background changes | Pass |
| Refined GitHub 26.12.12 | Issue title gains a working issue link in a GitHub-shaped document | Pass |
| Tranquility Reader 3.0.26 | Invoke toolbar action, retain article and remove navigation | Pass |
| uBlock Origin Lite 2026.1214.1444 | EasyList path fails while local control succeeds | Intermittent miss on initial load |
| uBlock Origin 1.77.4 | Same test as Lite | Missed the request (known issue) |

Two extended runs of Lite blocked all six later probes (fresh loads about six seconds apart) but missed one of the two initial requests. Record a cold miss as an intermittent known issue, not a pass for immediate protection. Later misses still fail the audit. In a subsequent run, both `hasContentModificationRules` and completion of `loadBackgroundContent()` preceded another cold miss and three successful reloads. Neither is a reliable readiness signal.

These checks do not establish full compatibility, persistence, live site support or complete filter coverage. The blocking test disables Pcode's own filtering. Firefox's Open in Reader View relies on `tabs.toggleReaderMode`, so test Tranquility's own extraction instead.

Reproduce with Mozilla-hosted packages. The test checks the exact SHA-256 values before installation. Review new versions and their permissions before changing the pins.

```sh
audit=$(mktemp -d)
for pair in vimium-ff:4717567/vimium_ff-2.4.2 darkreader:5370005/darkreader-4.9.137 refined-github-:5392743/refined_github-26.12.12 tranquility-1:4300302/tranquility_1-3.0.26 ublock-origin-lite:5402647/ublock_origin_lite-2026.1214.1444 ublock-origin:5316374/ublock_origin-1.77.4; do
  curl -fsSL "https://addons.mozilla.org/firefox/downloads/file/${pair#*:}.xpi" -o "$audit/${pair%%:*}.xpi" || exit 1
done
TEST_RUNNER_PCODE_EXTENSION_AUDIT="$audit" make app-test ONLY=PCodeBrowserExtensionAuditTests
```

### Bitwarden smoke probe

This is **not** the classifier benchmark. In a fresh test profile the optional
`PCodeBrowserExtensionTests/probeRealExtension()` sign-in check only looks for
an editable email input with agent access blocked. It never needs account data.
Use an unpacked publisher build in a temporary directory, never a real profile:

```sh
TEST_RUNNER_PCODE_EXTENSION_PROBE="$unpacked" \
TEST_RUNNER_PCODE_EXTENSION_PROBE_PERSISTENT=1 \
TEST_RUNNER_PCODE_EXTENSION_PROBE_SIGNIN=1 \
make app-test ONLY='PCodeBrowserExtensionTests/probeRealExtension\(\)'
```

In an experimental build, providing the missing symbols and enum before the
SDK loaded restored the unlock form. A tester confirmed username and password
fill with a disposable account. This is not a support claim for the shipped app,
biometric pairing, or agent isolation. Native Fill is a separate integration.
