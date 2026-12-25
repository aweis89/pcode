# Live browser: issues found in real use

Found by having the agent do real tasks in it. Add one as soon as it shows up; delete it
once it is fixed and covered by a test. Never put anything personal from a page here.

## Open

- **`navigate` returns an empty page on apps that draw themselves later.** Every page of one
  Angular site came back with a title and no text, so each needed a second read. The wait in
  `browser_reply` covers clicks and typing but not `navigate`, `go_back` or `go_forward`.
- **"The page's text is as you last read it" after ticking a checkbox or typing.** True, since
  only text is compared, but it reads as if nothing happened, and each one needed a check by
  script. Say what the element's value or checked state became.
- **Handing over mid-form can't take a message.** While `browser_request_human` waits, what the
  user writes in the composer reaches the agent only after they hand back. "Fill this part from
  that file instead" is an answer to the request, and should end the wait.
- **Employer-managed Chrome is used without a word.** It force-installs extensions that can
  read every page. Say so when the browser opens, and offer `live_browser_app`.
- **Vivaldi draws pages at the wrong size**, so clicks would miss. Refuse it, or fix the scale.
- **A profile saved by one browser can't move to another.** Changing `live_browser_app` means
  signing in everywhere again, with nothing to explain why.
- **Still missing:** date pickers, right-click menus, and file pickers inside a frame from
  another site.

## Fixed

- Replies carried the whole page, menus and all, as it was before the click (`browser_reply`).
- Timeouts blamed the selector when the element was hidden, disabled or covered.
- A click that froze the page was reported as failed, inviting a second submit.
- A link that opened a new tab gave no sign of it.
- Passkey prompts froze the page behind a window nobody could see (`live_passkeys`).
- Google refused sign-in: `--remote-debugging-port=0` marks the browser as automated.
