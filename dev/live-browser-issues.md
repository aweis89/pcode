# Live browser: issues found in real use

Found by having the agent do real tasks in it. Add one as soon as it shows up; delete it
once it is fixed and covered by a test. Never put anything personal from a page here.

## Open

- **A profile saved by one browser can't move to another.** Changing the browser in
  Settings means signing in everywhere again. Settings says each keeps its own.
- **Still missing:** month and week pickers, and page zoom.
- **A page button that opens a date picker by script** (`showPicker()`) opens nothing. The date
  itself can be clicked or typed.

## Fixed

- Pasting gave pages no `paste` event, and no pictures. A site's Copy button never reached the Mac.
- Dropdowns did nothing in frames and web components, and file pickers in frames from other sites.
- A file downloaded while the agent was attached went to a temporary folder.
- Sites behind HTTP authentication came up blank, and so did a page that crashed.
- Ticking a box or typing read as if nothing had happened (`browser_controls`).
- An employer-managed Chrome was used without a word (`live_chrome.managed`).
- Vivaldi drew pages at the wrong size, so clicks would miss. It is refused.
- A message didn't end a hand-over a sub-agent asked for.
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
