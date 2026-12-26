# Live browser: issues found in real use

Found by having the agent do real tasks in it. Add one as soon as it shows up; delete it
once it is fixed and covered by a test. Never put anything personal from a page here.

## Open

- **"The page's text is as you last read it" after ticking a checkbox or typing.** True, since
  only text is compared, but it reads as if nothing happened, and each one needed a check by
  script. Say what the element's value or checked state became.
- **Employer-managed Chrome is used without a word.** It force-installs extensions that can
  read every page. Say so when the browser opens, and offer `live_browser_app`.
- **Vivaldi draws pages at the wrong size**, so clicks would miss. Refuse it, or fix the scale.
- **A profile saved by one browser can't move to another.** Changing `live_browser_app` means
  signing in everywhere again, with nothing to explain why.
- **A message doesn't end a hand-over a sub-agent asked for.** The sub-agent has no steering, so
  the browser stays the user's until they press Hand Back.
- **Still missing:** date pickers, right-click menus, and file pickers inside a frame from
  another site.

## Fixed

- A hand-over could end after 5 seconds with no message, while the user was still typing.
- `navigate` failed on a blank page that redirected by script, and could hang on a frozen one.
- Waiting for the user showed only as a generic "Waiting", with no word of what for.
- `go_back` hung for a minute: Playwright misses pages restored from the back/forward cache.
- `navigate` came back empty from apps that draw themselves after loading.
- A message sent while the agent waited for a hand-back didn't reach it until then.
- The agent could work in a browser that was open but hidden, with nothing to show for it.
- Replies carried the whole page, menus and all, as it was before the click (`browser_reply`).
- Timeouts blamed the selector when the element was hidden, disabled or covered.
- A click that froze the page was reported as failed, inviting a second submit.
- A link that opened a new tab gave no sign of it.
- Passkey prompts froze the page behind a window nobody could see (`live_passkeys`).
- Google refused sign-in: `--remote-debugging-port=0` marks the browser as automated.
