# The browser

A real Chrome that you and the session's agent share, beside the conversation. Press
`⌥⌘L`, click **Browser** in the title bar, or type `/browser` to show it, and again to put it away. It
keeps running while hidden. Close its last tab or choose **… > Quit Browser** to end it.

Hidden and unused for 30 minutes, it closes to free memory. Click **Browser**, or let the
agent use it, and it opens again on the same pages. They load afresh, and you stay signed in to
nearly every site. It stays open while a page has something typed in a form, or while you have it.

- **Start from what's running:** a new tab lists the dev servers on your Mac, this
  project's first.
- **Say "this page":** when you send a message, the agent starts on the tab you're
  looking at.
- **See the agent at work:** the browser opens beside the conversation the first time the
  agent uses it. Put it away and it stays away.
  Its cursor moves to what it uses and says what it is doing, with a highlight around the
  button or field. What it types is never in a caption. Pcode draws all this over the page,
  so sites can't see it. A dot on **Browser** in the title bar shows the agent is using
  it, even while it's hidden. The dot is orange when it needs you.
- **Cut in:** click or type to hold it off for a moment, or press **Take Over** to keep it
  off until **Hand Back**.
- **Know when it's your turn:** when the agent needs you, to sign in for example, the
  session is marked **Your turn** in the sidebar, Inbox and board, and you get a
  notification, even if the browser is hidden or you're in another session. Open it to go
  straight to the page, then press **Done, Hand Back**. Sending a message also ends the wait.

While the page or its address has the keyboard, `⌘L`, `⌘T`, `⌘W`, `⌘R`, `⌘F`, `⌘[`, `⌘]` and
`⇧⌘[`, `⇧⌘]` work as in any browser. `⌘F` finds text in the page itself, not in embedded pages.

Copy and paste work between the page and your Mac, including a site's own **Copy** buttons and
pictures: paste a screenshot straight into a GitHub comment. A page sees your clipboard only when
you paste, and the agent never does. Pasting a picture needs a site on HTTPS or on this Mac.

Files you download go to your Downloads folder. Right-click for links, copy, paste and pointing at
something, unless the site has a menu of its own. If a site asks for a name and password before it
shows anything, as staging sites often do, Pcode asks you for them.

Upload buttons open the usual Mac file picker. When something you do makes a page ask a
question ("Delete this?"), it appears over the page and the agent waits for your answer.
One the agent sets off is dismissed, and the agent is told, so it can accept it on a
second try.

## When the agent asks for a browser

An agent that needs a web page can ask you for a browser, saying what for. Your answer above
the composer decides what it can reach, and it carries on in the same turn:

- **Use Pcode's Browser:** this browser, signed in only to sites you
  [saved for the project](#keep-a-projects-logins).
- **Use My Browser:** the Chrome or Edge you have open, as with
  [`/browser attach`](../tools.md#browser-per-conversation). The agent can act as every account
  you're signed in to there, so pick it only when the task needs one of them.
- **Don't Allow:** no browser.

Sending a message instead takes the question down. Yes lasts until the browser closes; after that
the agent has to ask again.

## Point at what's wrong

Click the crosshair in the toolbar, then the broken part of the page. A draft lands in the
composer for you to finish ("this is getting clipped") and send. With it go:

- the element and a screenshot of it, with password and card fields shown as dots and other
  sites' frames left out
- the page's last few errors and failed requests, without address queries or tokens
- on a dev server on your Mac, the component and source file, when React, Vue, Svelte or
  Astro says which

Look the draft and its screenshot over before sending: anything else on that part of the page
is in them.

## Choose the browser

**Settings > Browser** picks the browser you share with the agent, and the one its own window uses:

- **Automatic:** Chrome, or Edge if Chrome isn't installed.
- **Google Chrome** or **Microsoft Edge:** always that one.
- **Another browser:** choose an app built on Chromium. Pcode opens a page in it, clicks and
  types first, and tells you if it can't be used. Vivaldi, for one, draws pages at the wrong
  size.

Browsers already open don't change. Each browser keeps its own saved logins, so after
switching you sign in again.

If your employer manages Chrome on your Mac, its extensions run in the browser too, and some
can read every page. The browser tells you when that is so and offers another one you have
installed, but Automatic doesn't switch by itself: check that your employer allows it before
using another browser for work.

To check a browser more fully, handing over and saved logins included, run
`pcode browser-check` in a terminal, with an app's path to check another one.

## Keep a project's logins

The browser starts signed out, and its logins are deleted when it closes. To stay signed in
to the sites a project needs, sign in, then choose **Always Save This Site** in the bar that
appears above the page, or **Always Save** with the site's name in the **…** menu at any time.
New browsers in that project, its worktrees included, start signed in to it, and it is saved
again each time you sign in to it there, so an expired login is replaced without you asking.

- **Save Logins** in the **…** menu saves every site you're signed in to, once. Use it for
  sites that share a sign-in page with others, and for those where **Always Save** isn't
  enough: it keeps only a site's cookies. Later, choose **Update Saved Logins**. It replaces
  everything saved before, so sites you aren't signed in to in that browser are lost.
- **Single sign-on:** to keep a sign-in page such as Okta's too, open it while signed in and
  choose **Always Save** in the **…** menu. It is then saved again whenever you type your password
  there, whichever site that leads to. The agent may then get in to every site that uses it.
- Nothing else is ever saved. **Sites Always Saved** in the same menu lists the sites, and
  takes them off.
- Your passwords are never saved. You type them, or paste them, yourself.
- Each browser works on its own copy, so sessions don't disturb each other.
- **The agent can act as you** on every saved site, in every later session of that project,
  and on others that share its login: saving one Google site can cover the rest.
  Save only what it should have.
- **Forget Saved Logins** deletes them and the list of sites. Browsers already open stay signed in until they close.

Passkeys don't work here. When a site asks for one, choose another way to sign in.

Some logins can't be kept: those a site ends when the browser closes, and those it replaces
on every visit, which can sign other copies out.

## When something doesn't work here

Passkeys, month and week pickers, and page zoom don't work in it. Choose **… > Open in a Window** between turns to go on from the same page in an
ordinary browser window, which the agent uses from then on. You may have to sign in again
there, and your other tabs here close. Type `/browser off`, then `/browser`, to come back.

See
[Tools](../tools.md) for what the agent can do with it.

## Links

Web links you click in a session, a terminal or the inspector open in your Mac's default
browser. Links inside the browser stay in it.
