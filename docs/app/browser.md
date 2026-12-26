# The built-in browser

Press `⌥⌘G`, or [add Browser to the sidebar](sessions.md#work-side-by-side) and click its tab, to see this Space's tabs, including pages connected to sessions in its projects. Press `⌃⌘G` to find a tab without leaving your conversation. Search by title, URL, project, folder, profile, or session. Return opens the result in Browser, Option-Return shows it beside the current session, and Command-Return opens a new blank tab.

## One field for tabs, history, the web, and the agent

Press `⌘T` in Browser to open the command palette. Type to find an open or pinned tab, a favourite, a page from this profile's history, a URL, or a web search. Return switches to an open tab or favourite, or opens a URL, search, or history page in a new tab (reusing the current tab if it is still blank). Command-Return flips that: it loads a page in the current tab, or opens a fresh copy of an open tab or favourite in a new tab. Shift-Return asks the browser agent about the current tab, with what you typed as the draft prompt. Esc closes the palette.

In **All**, type a title, address, folder or Space name to find closed pins, recently closed tabs and archived tabs from the current profile. Return reopens the selected tab in its original folder and Space when available. Picking an older closed tab leaves newer ones available to `⇧⌘T`. When the palette has a project context, tabs connected to that project win ties among equally ranked open tabs.

The first row, **New Blank Tab**, keeps the old `⌘T`: press `⌘T` then Return for an empty tab. Closing your last Browser tab opens the palette instead of a blank page. `⌃⌘G` opens the same palette showing only tabs; switch between **All** and **Tabs** at the top.

The address bar uses the available title bar space to show the full URL. If the title bar gets too narrow, the site and port move to the top of the visible Browser sidebar. Click the address or press `⌘L` to edit it. You can override **Automatic** in **Settings → Browser → Address bar**. With the sidebar hidden, the address stays in the toolbar. Each split page has its own toolbar, with less-used controls under **⋯** when space is tight.

## Ask about a page without opening a project

Choose **Ask agent** in Browser. Ask about the current page, or type a question in the address bar and press **Shift-Return** to draft it in the panel. Plain Return still navigates. Check the page context before sending: the assistant targets the tabs you shared when you pressed Send. Switching tabs while it works won't redirect it.

To keep reading while the assistant browses elsewhere, choose **+ → New Background Tab for Agent** beside the prompt. This shares a fresh tab in the current profile instead of the page you're reading. Your draft stays, but any selection from the original page is removed.

You can close the panel while a request runs. Active and recent requests appear under **Agent activity** at the bottom of the Browser sidebar, with their live tabs nested underneath. Click a request to reopen the panel, click a tab to inspect it, or pause, stop, dismiss, or close a finished request's loose tabs as a group right from the sidebar. Chats are saved on this Mac and survive a restart. Use the clock to search earlier chats, pick one to continue it, or delete one or all of them. A saved chat keeps your questions, answers, the steps taken, and the titles and addresses of the pages involved (without credentials or token-like query parameters). It never keeps page grants or approvals. When you continue a chat, its pages are listed with **Reopen**, and nothing is shared until you choose a tab again. Starting a new conversation drops the previous page grants. Switching model providers starts a fresh conversation so earlier messages aren't sent to a different provider, including when you continue a chat that used another provider. Chats live under `~/.local/state/pcode/browser-assistant/conversations` (or `$XDG_STATE_HOME`), readable only by you; the newest 100 are kept.

To change the model for Browser, click its name in the panel header. This doesn't change your default model. Models that run their own tools outside Pcode's browser controls aren't available here.

The browser assistant can use browser tools, not your terminal, project files or coding tools. Review requests to interact with a page separately from site trust. A profile that disallows agent access still takes precedence. To bring a finding into a coding conversation, choose **Add to Session Prompt…** under the answer. Review the text and destination, then edit the draft in the session before sending it. Web content can contain misleading instructions.

## Compare pages side by side

Use the split button in Browser to choose a second tab or open a new one, or drag a tab from the sidebar onto the left or right edge of the page to open it on that side. Dropping a tab on a page that's already split replaces that side. Click either side to focus it. Choosing another tab in the sidebar replaces the focused side. Drag the divider to resize or double-click it to reset. Swap the two pages, choose **Compare both** to ask about the pair, or exit the split to keep the focused page in view. To close one side, click its `×` or focus it and press `⌘W`; its tab stays open.

## Open links from a session

With **Open Links In** set to **Pcode Browser**, a web link clicked in a live session's Peek card, transcript, inspector, terminal or `/links` opens as one of that session's tabs, with its profile and sign-ins. Where it shows up depends on what's already on screen:

- If Browser is already showing, beside Sessions or in its own window, the link opens there as a new tab. If Browser is split into two pages, it replaces the side you last used.
- Otherwise it depends on the window's width. In a wide window (1800 points or more, such as a maximized window on a desktop display), Browser opens beside Sessions. In a smaller one, including a full-screen window on a MacBook at its default resolution, or when Sessions isn't showing, Browser takes the whole window.

To get the split on a laptop too, `⌥`-click the link or set **Session Links** to **Beside Sessions**. Windows under 1000 points are too narrow for both, so Browser still takes the whole window there.

In Peek, the link belongs to the session you're previewing, not the one selected behind it. If the session is closed, the link opens in the current Space's Browser with the project's profile, without reopening the session. Use `⌘`-click to open it in the background.

When the page opens beside your conversation, the conversation keeps the keyboard, so you can read the page and keep typing. A Browser in its own window comes forward without taking the keyboard. If a link changed the layout, by opening Browser beside Sessions or full width, closing the tabs links opened there puts the previous layout back. Once you resize, swap or rearrange the panes, the layout stays yours. Press `⌃⌘\` to switch between the focused surface and the pair at any time.

| Click in a live session | Opens |
| --- | --- |
| Click | Where the **Session Links** setting says (**Automatic** by default, as described above) |
| `⌘`-click | In a background tab, without changing the layout |
| `⇧`-click | In Browser, full width |
| `⌥`-click | In Browser beside Sessions |

In the terminal you already hold `⌘` to click a link, so there `⌘`-click opens as a plain click does. Right-click a link in the transcript for the same choices, plus **Open in Default Browser** and **Copy Link**. While the agent is driving the session's browser, links open as inactive background tabs so they don't land under the agent.

## Tabs, folders, and sessions

Opening Browser takes you back to the page you were on, whichever session you came from. Switching sessions doesn't change the page either.

The sidebar puts pins first, followed by loose tabs, your folders, and tabs connected to a session. New tabs start at the top of their group. Drag a tab above another to reorder it and adopt its folder and pin status. Using a tab doesn't change the order.

Command-click to add or remove tabs from a selection. Shift-click selects a range of visible tabs. Choose **Ask Agent** to compare those pages, drag the selection together, or use the selection menu to pin, move, or **Group by Site**. Esc clears the selection.

To group tabs yourself, choose **Move to Folder > New Folder…** from a tab's context menu, or drag a tab onto a folder. Drop a tab on **Tabs** to take it out of its folder. Right-click a folder to rename it or ungroup its tabs. Tabs connected to a session collect under that session's heading, unless you've put them in a folder. New tabs from `⌘T` or the sidebar's **+** use the current tab's profile and folder.

A detached Browser stays on the page you're reading when you switch sessions. Turn on **Follow active session** in its toolbar to switch to the active session's most recent tab instead. If that session has no tabs, Browser stays on the current page.

## Keyboard shortcuts

These work while you're using Browser: on the page, in the address field, or in the find bar. In the composer, a terminal or the Browser agent's prompt, the same keys keep their usual meaning.

| Keys | Action |
| --- | --- |
| `⇧⌘T` | Reopen the last closed tab with its profile and folder. Press it again for earlier tabs. Elsewhere `⇧⌘T` stays **Quick Add Task**. |
| `⇧⌘C` | Copy the page's URL |
| `⌘1` – `⌘8` | Go to that tab in the sidebar, counting from the top |
| `⌘9` | Go to the last tab in the sidebar |
| `⌘F` | Find on the page. Return and Shift-Return step through matches, Esc closes the bar. On a PDF, `⌘F` moves to the PDF's own find field |
| `⌘+` / `⌘-` / `⌘0` | Zoom the page in, out, or back to 100%. Browser remembers the zoom for each site (host and port) in each profile. Elsewhere these keys still change the app's font size |

Reopened tabs are remembered until you quit. Pcode stores the address without its `#` fragment, credentials, or token parameters.

While a download runs, a download icon appears in Browser's toolbar. Click it to follow progress, cancel a download, or show a finished file in Finder. The list lasts until you quit, and **Clear** removes finished entries.

## Spaces, favourites, and the Archive

Browser uses the [same Spaces](sessions.md#spaces-and-windows) as Sessions, Board, and Terminal. Each Space keeps its own tabs. Drag a tab onto a Space icon in the sidebar footer or choose **Move to Space** from the tab's menu. Tabs connected to a session appear in Spaces that include its project.

A Space controls what you see, not who you're signed in as. **Edit Space and Projects… > Profile for new browser tabs** sets a preference for ordinary new tabs. Links opened from a coding session in Pcode Browser use the project's profile instead. Moving a tab between Spaces keeps its profile and logins.

Favourites are the icon grid at the top of the sidebar. Each Space has its own: a favourite shows only in the Space you added it in, unless you right-click it and turn on **Show in All Spaces**. Favourites saved before per-space favourites existed stay shared. Choose **Add to Favourites** from a tab's menu. Once the grid is showing, you can also drop tabs or links onto it. Clicking a favourite opens its saved address in its own profile, or jumps to its tab if it's already open. If the tab wanders off, right-click and choose **Go Back to Saved Address**. Favourites are kept across restarts.

Pinned tabs stay put. Closing a pinned tab only unloads its page. The row stays in **Pinned**, dimmed, and clicking it reopens the saved address. Pinned tabs, open or closed, come back after a restart.

Double-click a tab's title to rename it, or choose **Rename Tab…**. Clear the name to use the page's title again. Custom names are kept across restarts.

Tabs you haven't used for a while close into the Archive on their own. Click the archive box at the bottom of the sidebar to search the Space's archived tabs and reopen one where it was. You can also archive tabs by hand from their menu. Pinned tabs, favourites, and the tab on screen are never archived. Neither are tabs a session owns, tabs an agent is using, or tabs waiting for you to finish a sign-in or approval. Idle time counts across restarts, so after a long break tabs may be archived when Browser opens. Set the delay, or turn it off, under **Settings > Browser > Idle Tabs**.

Background tabs also give back their memory. A tab you haven't used for an hour unloads its page but keeps its place, title, address and back/forward history. Its row dims, and the page reloads when you go back to it. When macOS runs low on memory, tabs idle for a few minutes unload too, or every background tab if memory gets critically low. Choose **Unload Tab** from a tab's menu to unload one yourself. Tabs on screen are never unloaded, and neither are tabs that are loading, playing audio, downloading, waiting on you, or in use by an agent, or linked to a popup it opened (such as a sign-in window). Idle unloading also skips tabs a session owns, though you can unload one by hand. An unloaded page loses unsaved form input, as it would after a restart. Change the delay, or turn it off, with **Unload Idle Tabs** in the same section.

When a site gets stuck in a broken sign-in loop, or you want to test a logged-out flow, choose **Clear Cookies & Site Data…** from the page's ⋯ menu. This removes the site's cookies, storage and cache in that tab's profile and reloads the page. WebKit stores data per site, not per subdomain, so clearing `mail.example.com` clears all of `example.com`. The prompt names exactly what will be cleared. Other profiles aren't affected. Other open tabs on the site keep what they've already loaded until they reload.

Drag a link out of a page onto a sidebar folder to open it there as a background tab. Dropping it on **Tabs** or **Pinned** works the same way.

## Profiles and sessions

- **Profile** determines which logins, site storage, and history a tab uses. Tabs opened from a session default to that project's profile. When you enter an empty Space, Browser uses its **Profile for new browser tabs**, then **Default for Empty Spaces** from the profile menu, then Default. Reopening a page in another profile also updates that fallback.
- **Session** is an optional connection. Use the connection menu to connect or disconnect a tab. A tab connected to a session inherits that session's project automatically for search, tab-picker ranking, and **Fix in Project…** (there is no manual project assignment). Viewing a page beside a session doesn't transfer control to it. Human tabs require permission for that tab as well as session browser control. A profile that blocks agent control still takes precedence.

Press `⌃⌥⌘2` to open Browser beside a conversation, or `⌥⌘G` / `⌃⌘2` to switch to Browser. You can also pop Browser out onto a second display. Switching views keeps the live page, including form and scroll state. Closing a session leaves its tabs available in Browser. After a restart, Browser reopens saved addresses with their profiles, pins, folders, Spaces, and custom names, but without session connections or agent grants. Page titles aren't saved, so archived tabs show their address after a restart. A restart doesn't preserve unsaved page state.

## Try a browser extension

On macOS 15.4 or later, go to **Settings → Browser → Extensions → Tested**. Each entry says which feature was checked and on which version. Enable extensions and choose **Install in** next to your profile. Pcode checks the download against the exact tested build’s SHA-256 and asks you to approve its permissions. **Update** also requires approval. For manual imports, use **Install…** and only select files you trust. Manual imports don’t verify the publisher’s signature. Bitwarden has [separate setup](#use-bitwarden-in-the-main-browser).

Use the puzzle-piece **Extensions** menu (also under **⋯**) to open actions, manage extensions or **Pin to Toolbar** for this profile. Pins that don’t fit remain in the menu. Try **Vimium** for keyboard scrolling, **Dark Reader** for dark colors, **Tranquility Reader** for article view, or **Refined GitHub** for issue links. Don’t rely on either uBlock build for blocking yet. **uBlock Origin Lite** missed a test request intermittently, and full **uBlock Origin** failed the same check.

## Share tabs with a coding session

Run `/browser` in [the composer](composer.md). Pick an open tab to show it beside the conversation and let the session's agent use it, or choose **New tab** to start fresh. The picker lists this session's tabs first and marks every shared tab. If sharing fails, it tells you why.

Run `/browser` again to share another tab or choose **Stop sharing**. Stopping revokes access to all shared tabs in that session and leaves the pages open. To revoke just one tab, disconnect it from the session using its connection menu.

## Fix what you see in a project

Click the point button (the crosshair) and pick an element. Choose **Ask Browser Assistant** to ask about it, or **Fix in Project…** to hand it to a coding session. Describe what's wrong, then review what goes with it:

- The element, the page address without its query string or credentials, and the tab's latest console errors and failed requests (up to five each, with tokens scrubbed).
- A screenshot of the element, with password and payment fields masked like the agent's own screenshots. It's saved privately where pasted images go, so the session can read it.
- On a local dev server (`localhost`, `*.localhost`, loopback), hints about where the element comes from, such as framework source attributes and entry modules, when the page exposes them.

Pick the session to receive it. Sessions that already show this tab or share its connected session's project come first, or choose **New Session in…** a project. **Add to Prompt** puts the brief in that session's composer as a draft, with the page details labeled as untrusted. Nothing is sent until you send it. Leave **Share this tab** on (the default for local pages) to share the tab as `/browser` does, and the draft asks the agent to check its fix there. Tabs whose profile blocks the agent can't be pointed at, so they never reach this step.

### Automatic sign-in pause and redacted password fill

You never need to paste a password, 2FA code, or session cookie into chat:

- Whenever an agent navigation, click, or form submission lands on a sign-in page it has not already handed off in that profile, Pcode switches to that tab, pauses the agent automatically, and shows an orange handoff banner.
- When a page requires 2FA, a passkey, a CAPTCHA, or manual confirmation, the agent calls `browser_request_human` with a short explanation in the banner.
- Touch ID can unlock a password manager. That's different from using a website passkey. If a passkey request fails, **Open in Safari** opens the site without its query string or fragment. You may need to restart sign-in. Safari uses a separate session and won't sign the Pcode tab in. To continue in Pcode, choose the site's password option if it offers one.
- You can take over at any moment by selecting **Pause on This Tab** in the connection menu. Incoming agent actions wait until you click **Resume Agent**, or abort if you click **Cancel**.
- Password fields, one-time-code fields, payment inputs, and any field you type into or fill from a password manager appear as `[REDACTED]` in snapshots, are masked in screenshots (along with cross-origin iframes), and are refused by `browser_type`.

### Use Bitwarden in the main browser

Set up Bitwarden once, not separately for each profile or Space. Website logins belong to the tab’s profile. A link opened beside a conversation uses that session’s profile, which can differ from the Space’s **Profile for new browser tabs**. Open **Extensions** to check which profile you’ll use. Switching profiles can prompt you to confirm again.

On macOS 15.4 or later, choose **Extensions → Set up Bitwarden** (under **⋯** in narrow windows). To keep the shield beside the address bar, choose **Extensions → Pin to Toolbar → Bitwarden** for that profile. The first click offers setup, not an automatic install. Turn off **Settings → General → Model access to Pcode** and close any debug socket first. General extension support can stay off.

1. For Touch ID, enable browser integration and Touch ID in Bitwarden Desktop first. Select **Allow Bitwarden Desktop pairing for Touch ID** during setup.
2. Choose **Use This Profile** to use your existing website logins. If agent control is on, it stays on with **page approval**. All tabs in that profile now require approval before the agent can use a page. This restriction survives restarting Pcode, changing the website session choice and removing Bitwarden. It does not enable agent control if you turned it off. Cancel if you don’t want to share this profile. Review the extension permissions before approving.
3. Sign in through Bitwarden’s popup, not a website or an agent prompt. Use the same account as Desktop and enable biometrics in the extension. Keep page-load autofill off. Test with a disposable account first: this WebKit integration is experimental.
4. Sign in in the same tab. **Extensions → Open Bitwarden** or the pinned shield opens Bitwarden for the current page by loading the same address again. Pages that aren't HTTPS, or whose address contains a username or password, aren't loaded. Browser automation pauses while you sign in.
5. Choose **Done**. Pcode closes that tab’s protected view and opens the page you finished on in the original tab, using the same profile’s cookies, including in **Default**. It drops the address’s query and fragment, where sign-in callbacks carry tokens, and opens the site’s home page instead if you ended on a different site. This does not copy form fields, tab-only state or vault access, and it does not resume an agent.

#### When an agent reaches sign-in

On a shared profile Pcode pauses before opening or reading a site for the agent, even on a fresh tab that might inherit a login. On other profiles with Bitwarden set up, it checks for login pages, password and verification fields, and popups. Browser tools pause across sessions during the handoff.

The banner shows the address the agent asked for. If you’re already signed in, choose **Allow**. Pcode opens that page in a fresh browser view without extensions, using your website session, and sends its visible text to the requesting agent. You don’t see the text first, so check that you’re happy to share the page. **What the agent got** shows it afterwards. **Cancel** stops it while the page is still loading.

- To check the text before it’s sent, choose **Options → See the text first**, then **Allow**. If the page was still loading, choose the refresh button. **Options** can also include rendered text below the viewport.
- **Allow** covers only the page named in the banner, once. If the site takes you somewhere else, asks you to sign in or can’t be shared, nothing is sent. The banner says why, and shows the text next to **Allow** when there’s a page to share.
- Pcode doesn’t directly open addresses that look like sign-in, private links or actions such as delete and approve. It can’t recognize every one, so read the address before you allow it. For these it offers to open the site’s home page instead. Go to the page you want, check the text and choose **Allow**.

**Don’t Allow** ends the request at any point.

If you need to sign in, choose **Sign in with Bitwarden**, under **Options** if the banner doesn’t show it. If Pcode saw a sign-in page but you’re signed in, choose **I’m already signed in** instead, check the text and choose **Allow**. Pcode starts at the HTTPS site root. Complete login, Touch ID and any second factor yourself, return to the original site, close popups and extra tabs, and choose **I’m signed in**. Pcode closes the vault view and reloads the page without extensions, so unsaved page state does not transfer. Then choose **Allow**.

After you allow a page, scrolling doesn’t reveal new text to the agent. Use **Share updated page…** to check and allow a new preview. Check each proposed click or text entry before choosing **Allow once**. Only empty, labeled standalone searches and draft fields marked `[text]` accept text. A site can save it immediately. Clicks and edits require another Allow, as do navigation and switching away from the tab. The agent cannot fill forms, submit via keyboard, inspect network activity or take screenshots. **Stop sharing** ends access but cannot retract text already shared.

Sharing a tab from `/browser` lets the agent ask about pages in it. On a shared profile it doesn’t allow the pages themselves.

**Keep Separate** still offers a text-only preview, with no interactive access or shared website session.

If your session expires, use **Options → Sign in again…**. Pages with login fields, embedded frames, query strings other than `?page=2`-style pagination, or a different origin still require manual navigation. Detection can miss custom sign-in flows. Never enter credentials on an agent-controlled tab.

You can sign in independently in several tabs, including tabs beside a conversation or in different Spaces and profiles. Opening Bitwarden starts a protected view in that tab. Opening the popup elsewhere can dismiss the previous popup, but leaves its page intact. Tabs in one profile share website cookies; different profiles keep separate cookies. The same verified extension can see all the protected tabs. **Done** or closing one tab doesn’t close the others.

Browser automation stays paused until all manual sign-ins finish. Starting a manual sign-in invalidates any active agent preview. Review again before resuming. Only one agent handoff is active at a time.

Bitwarden’s **System** appearance follows macOS, not the terminal theme. Its **Set as default password manager** checkbox relies on a browser privacy API that WebKit doesn’t provide. It cannot change macOS AutoFill settings.

Bitwarden controls vault locking. **Done** is not sign-out. Pcode verifies the Firefox package when starting the shared vault and keeps vault storage separate from website sessions. The protected view excludes browser agent tools, CLI Fill and regular history. Enabling Model Access closes it. While a page holds a password or one-time code that you filled, the agent can still read the rest of the page, but its clicks, typing and key presses there are refused until you finish signing in or the page navigates. Sandboxed shell commands can't read Bitwarden's or Pcode Browser's local data or the clipboard ([`sandbox.json`](../tools.md) `"deny_clipboard": false` reopens the clipboard). Programs you run outside the sandbox still share your Mac account.

If a previous version switched agent control off, it stays off. To use page approval, sign out of sensitive sites first, turn on agent control in **Settings → Profiles**, then choose **Use This Profile** before sharing a tab. For unrestricted automation use a different profile without shared website logins.

In **Settings → Browser → Passwords & Login**, choose **Ask next time** to ask for profile consent again. Close protected browsing before changing Desktop pairing. To start over, sign out in the extension, then choose **Remove local profile**. This clears Bitwarden’s local extension data, separate website storage and approvals. It does not clear regular website sessions, synced vault items or downloads.

### Optional native Fill for regular tabs

- In **Settings → Browser → Passwords & Login**, turn on **Enable CLI Fill fallback** and choose Bitwarden, 1Password, a choice at fill time, or manual sign-in only. This is off by default unless you previously chose a specific provider. The setting controls Pcode's Fill actions, not independent browser extensions. A missing CLI never triggers a different provider. “CLI detected” means Pcode found the command, not that your vault is connected or unlocked. Restart Pcode after installing a CLI.
- Right-click on a sign-in page, or use the key in the toolbar or handoff banner. If both CLIs are installed, choose **Fill from Bitwarden** or **Fill from 1Password**. Pcode pauses the agent on that tab and queries only the selected manager. Pcode reads credentials locally through the CLI to fill the username, password, and one-time code. Multiple matches, cross-site frames, and shared hosting domains require confirmation. On pages with two sign-in forms, focus the one you want first. Pcode stops collecting page console and network messages for a filled host in that tab, even if you go back to it.
- For Bitwarden, run `bw login` in your own terminal and enable Touch ID in Bitwarden Desktop 2026.9.0+. Pcode accepts CLI 2026.10.0+, but **2026.11.2 or newer is recommended**. If Touch ID never appears, check `bw --version` and update the CLI before retrying. For 1Password, enable CLI integration in the desktop app and approve the `op` request there.
- Bitwarden unlock lasts for one Fill. The account picker expires after one minute, and a one-time code can require another approval. Pcode ignores inherited `BW_SESSION` and sends only the site origin to `bw`. Path-specific logins may not appear; Regex, Never and unknown URI modes are excluded. Native Fill never needs your vault master password. Never paste passwords or session keys into chat.

For manual help the banner can highlight a control and show what will happen next. You can opt in to resuming after following a same-site link to a different path. Login and approval handoffs require explicit resumption.

### Touch ID with Bitwarden Desktop

Pcode downloads [Bitwarden’s Firefox 2026.11.1 release](https://github.com/bitwarden/clients/releases/tag/browser-v2026.11.1), checks its SHA-256 digest, and adapts the extension for WebKit. Review the permissions before accepting. The extension can access sites during protected sign-in and may use the Mac’s shared clipboard.

Desktop pairing is experimental and **off by default**. It uses Bitwarden’s own WebExtension connector, not the CLI or a password stored by Pcode. Bitwarden lists [supported browsers and setup instructions](https://bitwarden.com/help/biometrics/); Pcode is not an officially supported browser.

1. Open Bitwarden Desktop from `/Applications`, sign in and enable **Unlock with Touch ID** and browser integration. Pcode requires the signed desktop connector and a registered Firefox native messaging manifest that authorizes this exact extension. If the registration is missing, leave pairing off. Do not edit host files or copy them between browsers.
2. When Bitwarden shows **New permission needed**, click **Continue**, then review Pcode’s prompt and choose **Allow** to pair. Bitwarden will lock and reload. Alternatively, enable **Allow Bitwarden Desktop pairing for Touch ID** in **Passwords & Login** before opening Bitwarden and approve the Desktop permission there. To turn pairing off, choose **Done** and clear that setting.
3. Sign into the extension with the same account. In Bitwarden's extension settings, enable **Unlock with biometrics**. Complete Bitwarden’s approval prompts, then lock (don't log out of) the extension and try unlocking it with Touch ID.

**Desktop connected** indicates a transport connection, not a successful biometric unlock. Desktop must be running. Touch ID cannot replace initial sign-in or two-factor verification. Choose **Done** in the last Bitwarden tab to disconnect. Native Bitwarden Fill in regular tabs remains a separate Touch ID option.

### Agent pinned to its tab

The agent stays pinned to the tab it started on (or explicitly opened or switched to), so switching to another tab to read docs never redirects the agent's clicks onto your tab.

While the agent is acting, the page shows an accent border, rings each clicked or typed element, and displays a floating caption (typed values and sensitive inputs never appear in captions). When a tab is paused or waiting for you, the border, tab pill, and session sidebar globe flag orange. Actions like `browser_navigate`, `browser_screenshot`, and `browser_request_human` open Browser beside the active session automatically if it is not already showing.

### Tools and site trust prompts

The session and its dedicated `browser` sub-agent can use the tabs you've shared. For example, ask it to open your app in a background tab, submit a test form, wait for a confirmation dialog and report any failed requests.

| Tool | What it does |
| --- | --- |
| `browser_navigate` | Loads a URL and waits for it to finish |
| `browser_snapshot`, `browser_find` | Read the page, dialog, viewport or subtree, including open shadow roots and accessible same-origin frames. Search, page through controls, or show only changes. Refs follow the same element within its document. |
| `browser_wait_for` | Wait for text to appear or disappear, an element state, URL substring, dialog or new download completion. A click can include the wait and return updated controls. |
| `browser_press`, `browser_select`, `browser_check`, `browser_fill_form` | Dispatch keys, choose an option, set a toggle or preflight and fill a batch of nonsensitive fields. |
| `browser_hover`, `browser_drag`, `browser_scroll_to`, `browser_history` | Interact with controls or move back, forward or reload. Synthetic events may not work on sites that require physical input. |
| `browser_click`, `browser_type`, `browser_scroll` | Clicks or types by `@eN` ref (refusing sensitive fields) and scrolls the page |
| `browser_screenshot`, `browser_click_at` | Capture a masked screenshot with optional ref labels. Coordinate clicks use viewport CSS pixels and require a fresh screenshot. |
| `browser_resize_viewport` | Lays the tab out at a device size so CSS breakpoints fire: `mobile` (390×844, with a mobile user agent), `tablet` (820×1180), or any width and height from 200 to 4000 CSS px; `reset` fills the pane again. `browser_screenshot(viewport=...)` resizes before capturing. The size stays until reset. |
| `browser_downloads`, `browser_upload` | Check tab download progress and outcomes. You choose the destination for saves and select upload files yourself in the native picker. Suggested paths never grant access. |
| `browser_network`, `browser_timeline` | Inspect recent main-page fetch/XHR status and timing, validation hints and nearby actions. Correlation is approximate. No headers or response bodies are recorded. |
| `browser_workflow` | Record and replay short, in-memory sequences of pane actions. Replay asks for approval and needs fresh values for typing and selection. |
| `browser_console_logs` | Reads buffered console logs, JS errors, and failed `fetch`/XHR requests |
| `browser_request_human` | Pauses the browser with a reason banner until you resume or cancel |
| `browser_tabs`, `browser_new_tab`, `browser_switch_tab`, `browser_close_tab` | Manages only tabs shared with this session's agent |

A click reports what changed, not just that it fired. A timeout does **not** mean the action failed: check the page before submitting again. A snapshot shows up to 120 controls and 4,000 characters of text; narrow the query or use the next offset when truncated.

For downloaded OAuth client JSON, use **Settings > Profiles > Environment & Secrets**. Choose Add Variable or replace a value, select **Import client secret from OAuth JSON…**, and review the variable name and visibility before saving. This imports only `client_secret` from an `installed` or `web` client into the masked field. It doesn't send the file to the model or remove the original download.

To reuse a routine, ask the agent to start a named workflow, perform the steps and stop recording. Replay starts at the same URL and stops on missing or ambiguous targets. Record only reversible tasks: stopping does not undo earlier steps. Recordings last only for that tool instance, not across restarts or separate agents.

Before the agent opens or acts on an untrusted host, Pcode shows a confirmation sheet: **Block** (default, also auto-blocks after 5 minutes), **Allow Once** (current tab until the host changes), or **Always Allow** (adds the host and its subdomains to **Trusted**). `localhost`, `127.0.0.1`, and `[::1]` are always allowed so local dev servers work without prompts, and your own manual browsing is never gated.

## Live browser (experimental)

A real Chrome that you and the session's agent share, beside the conversation. Press
`⌥⌘L` or the window button in the title bar to show it, and again to put it away. It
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

### Use a browser other than Chrome

If your employer manages Chrome on your Mac, its extensions run in the live browser too, and
some can read every page. To use another browser there, install one built on the same engine
and set it in any session:

```text
/config set live_browser_app /Applications/Microsoft Edge.app
```

New live browsers use it. Saved logins stay with the browser you saved them in. Edge works
like Chrome here. Vivaldi doesn't: it draws pages at the wrong size.

### Keep a project's logins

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

## Darken light websites

When Browser is dark, a moon appears in the address field. Click it to show light websites in dark colors, using the same Adaptive Dark Mode as Safari. It applies to open and new tabs right away, without a reload. Sites with their own dark mode keep it, and sites that ask to stay light do.

If a site looks wrong, click the moon again and turn off **Adapt** for that site. The same menu turns the feature off everywhere. In a narrow window, find both under **⋯**.

Screenshots the agent takes always show the page's original colors. Adaptive Dark Mode needs the WebKit that ships with Safari 27.3; without it, the moon isn't shown.

## PDFs, selections, and link previews

- PDFs open in a native viewer with real text selection, find, zoom, and page controls along the bottom. Links in the PDF open in the same tab. Password-protected PDFs, files over 64 MB and documents the native viewer can't read from the cache stay in WebKit's built-in viewer.
- Select text on a page or in a PDF, then right-click and choose **Ask Agent About Selection** to preview it in the panel. It isn't sent until you submit a question. To ask about a web page element instead, use the pointer tool, click the element, and review the captured snippet. Press Esc to cancel.
- Right-click a link and choose **Peek Link** to preview it in a popover using the tab's profile, then **Open** to load it in the tab.

## Browser Library

Press `⌘T` and type `bookmark` on a web page. Choose **Bookmark for This Project** to keep the link with the active project, or **Bookmark for All Projects** to share it across projects within this browser profile. Open `⌘T` again and the current project's bookmarks appear first below **New Blank Tab**, followed by shared links when space permits. Type to search the full set by title, address, folder or tag. Switching projects changes which links appear without opening tabs or contacting any site.

Type `library` in `⌘T` to open **Browser Library**, or press `⌘Y` to go directly to its **History** section. Use the profile picker to switch collections. In **Bookmarks**, choose **All projects** to see links from other projects. Select multiple bookmarks and click **Edit** to replace folders or comma-separated tags in one go. **Pins & Favourites** and **Archive** let you open, remove or copy selected pages to bookmarks. HTML export includes saved links and folders but omits project paths, tags and profile assignments. Imported links still arrive as pinned tabs.

For equally good text matches in address suggestions, frequent visits carry less weight as they age. Favourites, shared bookmarks and especially current-project bookmarks get a boost. Saving a link doesn't add it to your browsing history.

**Agent History** is separate and off by default. Enable **Settings > Browser > History > Save agent browsing history** to record future agent visits by profile. They never count toward address suggestions. Turning recording off leaves previously recorded pages available to search or delete. Clearing a history section in the Library clears just that section; **Clear Browsing History** in profile settings clears both.

## Clean history, console debugging, and native auth

Each session's connected tabs stay alive in Browser when you switch sessions (a globe icon on the sidebar row marks sessions with an active or waiting browser; see [projects and sessions](sessions.md)).

- Per-profile history records only pages you navigate to yourself (up to 5,000 entries, with optional agent history kept separately), stripping URL fragments, credentials, and token-like query parameters (`code`, `token`, `auth`, `otp`, `*_token`). Local addresses (`localhost`, `*.localhost`, IPv4, bracketed IPv6) default to `http://`, and `javascript:` URLs search instead of executing.
- Open **⋯ → Show Console** for `console.*` logs, uncaught JS errors, unhandled rejections, and failed `fetch`/XHR requests on the current page (up to 200 per tab, cleared on navigation). Bearer tokens, API keys, query strings, and fragments are scrubbed; clearing the drawer also clears what `browser_console_logs` reads. For full DOM and network inspection, right-click any page for **Inspect Element** or attach from Safari's **Develop** menu.
- To check a mobile or tablet layout without resizing the window, pick a size from the device button in the toolbar (or **⋯ → Viewport**): **Responsive**, **Mobile** (390×844) or **Tablet** (820×1180). The page is laid out at exactly that CSS size, centered in the pane, and scrolls if the pane is smaller. The size shows above the page; click its **×** to go back to Responsive. Each tab keeps its own setting until you change it or quit. Mobile also sends an iPhone user agent, which sites that pick a layout by user agent only see after a reload.
- Sized OAuth and SSO popups open in their own window, macOS Keychain client certificates work for mTLS logins, and external app links (`slack://`, `mailto:`, authenticators) prompt before handoff.

## Profiles, agent lockout, and settings

Browser profiles share Pcode's account profiles under **Settings > Profiles** (see [settings, profiles and usage](settings.md)). Each profile isolates its own cookies, site storage, and browsing history, and new tabs in a session automatically use the profile matched to that project's folder.

In **Settings > Profiles**, each profile has an **Allow agent to control this profile's browser tabs** toggle (on by default). Turn it off for any profile whose accounts should stay off-limits to the agent: tabs in that profile are hidden from `browser_tabs` (title and URL withheld) and refused by every agent browser tool. Use **Clear Browsing History…** in the same section to wipe address-bar suggestions while keeping cookies and logins intact.

![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-light.png#only-light){ .shot-medium }
![Pcode Settings Browser tab showing Profiles, Open Links In, Agent Sites trust lists, and Search engine](../assets/screenshots/app/settings-browser-dark.png#only-dark){ .shot-medium }

*Settings > Browser controls link handling, site trust rules for agent browsing, and your default search engine.*

Configure link handling, trust rules, and search in **Settings > Browser** (`⌘,`):

| Setting | Options and default | What it controls |
| --- | --- | --- |
| **Open Links In** | **Default Browser** (default) or **Pcode Browser** | Where `http://` and `https://` links clicked in a session's transcript, terminal, or `/links` open (using that project's profile when set to **Pcode Browser**) |
| **Session Links** | **Automatic** (default), **Beside Sessions** or **Browser (Full Width)** (shown when links open in Pcode Browser) | Where a link clicked in a session appears. **Automatic** uses a Browser that's already showing, else opens Browser beside Sessions in a wide window and full width in a smaller one (see [open links from a session](#open-links-from-a-session)) |
| **Route terminal CLI commands** | Off (default) or On (available when **Open Links In** is **Pcode Browser**) | Sets `$BROWSER` and prepends a `PATH` shim for `open` in new Pcode terminals and agent shells so CLI auth flows (`gcloud auth login`, `gh auth login`, `aws sso login`, bare `open https://...`) open in Pcode Browser using the project's profile in its Space. Files, folders, and `open` calls with flags (`-a`, `-b`, etc.) pass straight through to `/usr/bin/open`. Turning this off takes effect immediately, even in already-open terminals. |
| **Darken light websites** | Off (default) or On (needs Safari 27.3's WebKit) | Shows light websites in dark colors while Browser is dark. See [Darken light websites](#darken-light-websites) |
| **Archive Tabs** | **After 12 Hours** (default), **After 24 Hours**, **After 7 Days**, **After 30 Days**, or **Never** | How long an unpinned Browser tab can sit unused before it closes into the Archive |
| **Agent Sites** | **Ask for New Sites** (default) or **Allow All but Blocked**, plus **Trusted** and **Blocked** lists | Which hosts the agent may open without prompting. Entries match subdomains, **Blocked** overrides **Trusted**, bare public suffixes (`com`, `co.uk`) are rejected, and shared hosts (`vercel.app`, `github.io`) require an explicit `*.` wildcard |
| **Search** | **Google** (default), **DuckDuckGo**, **Bing**, **Kagi**, or **Custom** | Search engine for non-URL address bar input (**Custom** takes an `http://` or `https://` template with `%s`) |

You can also open any web URL in Pcode Browser from any terminal with `pcode open-url [--profile NAME|ID] [--project PATH] <url>` while **Open Links In** is set to **Pcode Browser** (it resolves your profile and Space from the current session or directory when omitted). If you prefer an external browser profile per Pcode profile, set `BROWSER` under **Settings > Profiles > Environment & Secrets** (with **Visible to shell commands** enabled); both `$BROWSER`-aware CLIs and the `open` shim respect it.

### Use Pcode as your default browser

Pcode appears under **System Settings > Desktop & Dock > Default web browser**. Once you pick it, links from other apps open in the current Space's Browser, using its new-tab profile if set. Links clicked in a session open in Pcode Browser with that session's profile, whatever **Open Links In** says, and **Open in Default Browser** sends the page to your next registered browser. A link that launches Pcode opens as soon as the window is up. HTML files also go to your next registered browser, since Pcode Browser doesn't open local files.

See [keyboard shortcuts](shortcuts.md) for browser shortcuts.
