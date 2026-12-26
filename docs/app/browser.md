# The browser

A real Chrome that you and the session's agent share, beside the conversation. Press
`⌥⌘L`, click the window button in the title bar, or type `/browser` to show it, and again to put it away. It
keeps running while hidden. Close its last tab or choose **… > Quit Browser** to end it.

- **Start from what's running:** a new tab lists the dev servers on your Mac, this
  project's first.
- **Say "this page":** when you send a message, the agent starts on the tab you're
  looking at.
- **See the agent at work:** the browser opens beside the conversation the first time the
  agent uses it. Put it away and it stays away.
  Its cursor moves to what it uses and says what it is doing, with a highlight around the
  button or field. What it types is never in a caption. Pcode draws all this over the page,
  so sites can't see it. While the browser is hidden, a dot on its title bar button shows
  the agent is using it.
- **Cut in:** click or type to hold it off for a moment, or press **Take Over** to keep it
  off until **Hand Back**.
- **Know when it's your turn:** when the agent needs you, to sign in for example, the
  session is marked **Your turn** in the sidebar, Inbox and board, and you get a
  notification, even if the browser is hidden or you're in another session. Open it to go
  straight to the page, then press **Done, Hand Back**. Sending a message also ends the wait.

While the page or its address has the keyboard, `⌘L`, `⌘T`, `⌘W`, `⌘R`, `⌘[`, `⌘]` and
`⇧⌘[`, `⇧⌘]` work as in any browser.

Upload buttons open the usual Mac file picker. When something you do makes a page ask a
question ("Delete this?"), it appears over the page and the agent waits for your answer.
One the agent sets off is dismissed, and the agent is told, so it can accept it on a
second try.

## Use a browser other than Chrome

If your employer manages Chrome on your Mac, its extensions run in the browser too, and
some can read every page. To use another browser there, install one built on the same engine
and set it in any session:

```text
/config set live_browser_app /Applications/Microsoft Edge.app
```

New browsers use it. Saved logins stay with the browser you saved them in. Edge works
like Chrome here. Vivaldi doesn't: it draws pages at the wrong size.

## Keep a project's logins

The browser starts signed out, and its logins are deleted when it closes. To stay signed in
to the sites a project needs, sign in, then choose **… > Save Logins**. New browsers in that
project, its worktrees included, start with those logins.

- Nothing else is ever saved. After signing in somewhere new, choose **Update Saved Logins**.
- Each browser works on its own copy, so sessions don't disturb each other.
- **The agent can act as you** on every saved site, in every later session of that project.
  Save only what it should have.
- **Forget Saved Logins** deletes them. Browsers already open stay signed in until they close.

Passkeys don't work here. When a site asks for one, choose another way to sign in.

Some logins can't be kept: those a site ends when the browser closes, and those it replaces
on every visit, which can sign other copies out.

Date pickers, right-click menus, and upload buttons inside a frame from another site don't
work in it yet. See
[Tools](../tools.md) for what the agent can do with it.

## Searches

Words typed in the address field go to Google, or to the search engine you had chosen in
Pcode's old built-in browser.

## Links

Web links you click in a session, a terminal or the inspector open in your Mac's default
browser. Links inside the browser stay in it.

## If you used the old built-in browser

Pcode had a browser of its own until December 2026. Its tabs, history, bookmarks and logins
are still on your Mac, though nothing in Pcode opens them. To remove them for every profile,
choose **Settings > Profiles > Delete Old Browser Data…**. The button only appears while there
is something to delete. Your spaces are kept.
