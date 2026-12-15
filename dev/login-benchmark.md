# Login target benchmark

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

## Native Fill: baseline and remaining priorities

Decision open. Keep user-initiated native Fill available while comparing it with
an isolated extension build. On macOS the user confirmed that Touch ID appeared,
unlocked Bitwarden and filled the Gmail password on `cf105d17` with `bw` 2026.11.2
and Desktop 2026.11.0. This was one successful password fill, not a passkey test
or general proof of site coverage. The previous failure disappeared after the
CLI update; that timing does not establish the cause.

1. **Setup and versions.** Recommend the known-working CLI 2026.11.2+ in setup,
   detect the actual running version and give upgrade guidance when older. Do
   not silently equate binary presence with a working desktop connection or
   raise the hard minimum without checking older configurations.
2. **1Password parity.** With a disposable account, test desktop approval, denial,
   locked vault, multiple accounts and OTP through `op`. Record prompt count and
   time to picker. Never fall through to another provider on failure.
3. **Live coverage.** Compare username-first Google and Microsoft, GitHub with
   TOTP, an embedded Okta login, a dynamically replaced form and two accounts
   on one origin. Record filled roles, target origin, interruptions, and outcome,
   never values. Wrong origin or unexpected submission is a release blocker.
4. **Native UI.** Verify discoverability of the key, banner and page menu, keyboard
   access and scrolling for long account lists, understandable unlock/expiry
   states, and recovery after cancel. Keep the unlock action outside page control.
5. **Security gate before recommending either path.** Verify agent isolation
   during and after Fill, including screenshots, snapshots, diagnostics, tab
   changes and whether a page can auto-fill during agent navigation. Separately
   evaluate same-user command authorization with a synthetic provider and an
   isolated OS account. Environment filtering alone is not process isolation.
   Assess a signed, origin-scoped broker if the provider cannot distinguish
   callers. Do not test prompt sharing with a personal vault.

Use the same matrix for the extension. Compare actual sign-ins, not just field
selection. Do not enable both providers on one test page: attribute each result
to exactly one integration. See also [passkey constraints](browser-passkeys.md).

## Separate Bitwarden extension experiment

For the Firefox package and the disposable-account checklist, see the
[isolated extension lab](bitwarden-extension-lab.md). The results below refer
to the Chrome package only.

This is **not** the classifier benchmark. In a fresh test profile the optional
`PCodeBrowserExtensionTests/probeRealExtension()` sign-in check only looks for
an editable email input with agent access blocked. It never needs account data.
Use the unpacked publisher Chrome build in a temporary directory, not a real profile:

```sh
TEST_RUNNER_PCODE_EXTENSION_PROBE="$unpacked" \
TEST_RUNNER_PCODE_EXTENSION_PROBE_PERSISTENT=1 \
TEST_RUNNER_PCODE_EXTENSION_PROBE_SIGNIN=1 \
make app-test ONLY='PCodeBrowserExtensionTests/probeRealExtension\(\)'
```

On macOS 27.2.1 the normal host reached that field 0/3 times with Bitwarden
2026.11.1. A disposable copy using an MV3 background page instead of a worker
failed SDK startup without `importScripts`. A second copy preloaded the two
numbered Webpack chunks, replayed the requested chunk through the bundle's
registration array, and kept the background active with a periodic platform
info request. That reached the gated email field 3/3 times. The workaround
couples to the publisher's bundle internals, so it is not shipped. Neither
successful authentication nor 2FA, idle recovery, desktop pairing, biometric
unlock, extension updates or autofill has been established. Keep the extension
unsupported until those work with a maintainable integration and test accounts.
