# GUI Sandbox

The GUI Sandbox lets an agent use a macOS app (your own dev build, an app such as Slack
or Notes, iOS Simulator) without taking over your screen. Pcode
puts the app on a hidden virtual display, and the agent looks at it with
screenshots and an accessibility tree, then clicks and types into it there.
Your pointer, keyboard focus and windows stay where they are.

Here an agent is asked to fix a discount at checkout. It tries the app, makes the fix, and
answers with a before and after you can slide between and a video of the fixed app:

<video controls muted playsinline preload="none" width="1008" height="1080" poster="../../assets/videos/gui-sandbox-demo.jpg" aria-label="An agent fixes a checkout discount, then shows a before and after slider and a video of the fixed app">
  <source src="../assets/videos/gui-sandbox-demo.mp4" type="video/mp4">
</video>

*A scripted session with a made-up shop, sped up while the agent works. Its sandbox steps replay an
earlier run: the pictures and the video in the answer were taken then, with the real tools.*

```text
gui_launch("build/Debug/MyApp.app")   → Launched MyApp (pid 4312); 1 window(s) on the GUI Sandbox.
gui_tree()                            → @g1 AXWindow "MyApp" [0,0 1440x810]
                                          @g2 AXButton "Sign up" [620,380 200x44]
gui_click(ref="@g2")                  → Pressed @g2.
gui_screenshot()                      → (a 1440x810 PNG of the virtual display)
gui_screenshot(close_up=True)         → (just the app, sharp enough to read small text)
```

The agent can also:

- **Do what the app offers for one item**, such as **Reply…** on a certain message, or open its
  right-click menu.
- **Attach files.** It pastes them in, then puts back what was on your clipboard. For about two
  seconds the clipboard holds the files.
- **Catch lost text.** After typing it reads the field back, and doesn't press Return if some of
  the text is missing.

## Allowing it

The first time an agent wants an app in a session, the composer asks, for example,
**Let the agent use Slack?** Choose **Allow for This Session**, **Always Allow** or
**Don't Allow**. In an app you're signed in to, the agent acts as you.

To decide for every app, choose **Change in Settings…** on the prompt, or open
**Settings > Agents > GUI Sandbox** and set **Let agents use the GUI Sandbox**:

| Choice | What happens |
| --- | --- |
| **Ask for Each App** (default) | Each session asks once for each app. Restarting Pcode or reopening the session asks again. |
| **Allow Without Asking** | Agents can use any app straight away, in every session. |
| **Off** | Agents can't use it, and you aren't asked. Apps they launched are closed. |

Under **Apps**, you can set one app to **Allow**, **Ask** or **Deny**, whatever you chose for
the rest. **Always Allow** adds an app there. Denying one that an agent is using takes it away
at once. A plain executable that isn't an app can only be allowed for the session.

Allowing an app in Pcode doesn't give Pcode the macOS permission to control it. An app you set
to **Allow** says **Needs macOS permission** while that is missing, and **Grant…** opens the
right list in System Settings.

Password managers, Keychain Access, System Settings and Pcode itself are always refused.

## Apps you already have open

The agent gets a copy of its own when the app allows it, and yours is left alone. Many apps,
such as Slack, allow only one. If yours is open, the agent uses that one:

- Its windows move to the hidden display. You can watch and use them in the **Apps** tab.
- When the agent closes it or the session ends, the windows go back to where they were and the
  app stays open. Pcode never quits an app you opened.
- One session can have it at a time.
- **… > Move to My Screen** gives you the windows back sooner.

The agent is told that the app is yours, with what you have open in it. It only gets the
app it asked for: if your new build doesn't start, it never gets an installed copy instead.

It also needs two macOS permissions. When an agent needs one that's missing, the
composer offers **Open System Settings**, which takes you to the right list. Once
you grant Accessibility there, the agent carries on by itself. You can also use
the **Grant…** buttons in the same settings section.

- **Accessibility** lets Pcode move the agent's windows onto the display and
  read and drive their controls.
- **Screen Recording** is for screenshots, recordings and showing apps in the Inspector. Only
  the virtual display is ever captured, never your own screens.

macOS 27 renamed the Accessibility list under **System Settings > Privacy &
Security**, and 27.3 no longer adds apps to it for you:

| macOS | List | What to do |
| --- | --- | --- |
| 27.3 and later | **System & App Protection Override** | Click **+**, choose Pcode, then **Override System Protections** or **Choose Apps** (see below). |
| 27.0 to 27.2 | **Device Control and Data Access** | Turn on Pcode. |
| Earlier | **Accessibility** | Turn on Pcode. |

On macOS 27.3 and later you decide how much to allow:

| | Choose Apps | Override System Protections |
| --- | --- | --- |
| **Reach** | Only the apps you add (set each to **Always**) | Every app on your Mac |
| **Launch, read, move windows, screenshots** | Yes | Yes |
| **Press buttons, fill in fields** | Yes | Yes |
| **Shortcuts, scrolling, clicks elsewhere** | No | Yes |

With **Choose Apps**, Pcode asks about each new app, and about full access only when
an action can't be done without it. A plain executable (`npm start`, a SwiftPM
binary) isn't an app you can choose, so it always needs full access.

macOS ties these permissions to the app's signature. If you build Pcode.app
yourself, `make app` signs every build with a certificate it makes for your Mac,
so they last across rebuilds. The Homebrew app may need them again after an
update. If a tool reports a missing permission you've already granted, remove
Pcode from the list and add it again.

## Watching it work

**Apps** appears in the title bar when the agent launches an app, with the number open and a dot
while the agent is working in one. It opens by itself the first time, so you can watch and click in
the app yourself. Click **Apps** to put it away, and again to bring it back.

In the sidebar, a display icon marks every session with apps open there, so you can see who is using it.
Point at the icon for the apps' names, or click it to open that session's **Apps** tab. It changes
colour while you have taken the apps over.

## What the agent can touch

- **Only apps it opened in this session, with your permission** (and the child processes of
  those it launched, so `npm start` or an Electron CLI works). It can't see or drive your
  other apps, other sessions' apps, or Pcode itself. Password managers, Keychain Access and
  System Settings are refused outright.
- **Only the virtual display.** Clicks and scrolls outside it are refused, and
  a click lands only if the frontmost window at that point belongs to one of
  the session's apps.
- **No passwords.** Password fields show as `[REDACTED]` in the tree, and typing
  into one is refused; the agent asks you to type it yourself.
- **iOS Simulator** is shared by every session, so it's off unless you turn on
  **Allow iOS Simulator** in the same settings section. See
  [iOS Simulator](#ios-simulator).

## iOS Simulator

With **Allow iOS Simulator** on, an agent can test an iPhone or iPad app: it boots a
simulator and opens it with `gui_launch("simulator", [udid])`.

Xcode 27 replaced the Simulator app with Device Hub, which also controls real devices.
Pcode uses whichever your Mac has (Simulator if both), and with Device Hub:

- **Real devices stay off limits.** The agent gets one window, of one simulator it names. It
  can't see or use the device list, the toolbar or any other Device Hub window. If another
  device has the same name as the simulator, Pcode refuses to open it.
- **Clicks and scrolling are simpler.** Device Hub ignores the mouse while it's in the
  background, so the agent presses the controls iOS describes to accessibility, fills in text
  fields and scrolls by pages. It can't swipe, drag, long-press or double-tap, or tap in web
  pages and custom-drawn views. The same goes for your own clicks in the **Apps** tab; use
  **Move to My Screen** for the rest.
- **If the agent only finds the buttons around the phone,** that simulator has accessibility off, as
  a new one can. Pcode tells the agent how to turn it on, which restarts the simulator.
- **It stays open.** Quitting Device Hub shuts down every simulator, so Pcode closes only the
  window it opened.

## Recordings

Ask the agent to show you what it built, and it can record a video of its apps
and put it in its answer. Click the video to play it large, or see
[what else you can do with one](transcript.md#pictures-video-sound-and-documents).

> Add the sign-up form, then record yourself signing up with it.

- **Sharp enough to read:** it shows the app's windows at full Retina resolution,
  not the empty display around them.
- **You can follow along:** each click, key press and scroll is marked on the
  video, since the agent has no visible pointer. Keys and typed text are named in
  a strip under the app, so they never cover it.
- **Smooth when it matters:** for an animation, the agent can record at 60 frames a second
  instead of 15, and show it [before and after](transcript.md#before-and-after) side by side.
- **It keeps up:** the picture follows a window that moves. If the app opens more
  than fits, it zooms out to show all of it, and back in afterwards.
- **No waiting:** stretches where nothing on screen changes are cut.
- **Only the session's own apps are in it**, never your screens or another
  session's apps.

While it records, the app in the **Apps** tab is outlined in red and your clicks, keys and
scrolling don't reach it, so they can't end up in the video. Try anyway and Pcode offers
**Take Over**, which ends the recording and gives you the app. **Stop Recording** and
closing the app end it too. The agent always gets what was recorded so far. A recording stops by itself at five minutes of
video.

Videos are MP4 files in `~/.local/state/pcode/recordings`, readable only by you,
and deleted after 30 days. Copy one elsewhere to keep it or attach it to a pull
request.

## Watching and taking over

While a session has apps on the display, **Apps** in the title bar shows them live. Click, scroll and type in an app right there; the agent waits
until you stop, and has to take a fresh look before it clicks or types again. Only while the
agent [records](#recordings) do you need to take over first. The picture streams only while the tab is showing.

The outline around the app says who has it: your accent color while the agent works, orange
while you have taken over, and red while it is being recorded.

| Control | What it does |
| --- | --- |
| **Take Over** | Keeps the agent off the apps, including screenshots and recordings, until you press **Hand Back**. What it was about to do waits, then it looks again and carries on, even if a message from you ended its turn meanwhile. |
| **… > Move to My Screen** | Brings the session's apps to your main display and keeps the agent off. **Bring It Back** returns them. |
| **… > Rescue All Windows** | Brings every GUI Sandbox window to your main display. Also in Settings. |

When a session closes, Pcode quits the apps it launched, and gives back
[those you had open](#apps-you-already-have-open). The virtual display
goes away once no session has apps on it, and when Pcode quits. Any window still
on it is moved back to your main display first, so nothing gets stranded.

## Limitations

- A new app's first window can flash on your main display for a moment before
  it's moved over.
- Input goes straight to the app's process without activating it. Most apps
  accept that; a few ignore events while in the background, and then a click
  may do nothing.
- Apps that don't publish an accessibility tree (some games, custom-drawn
  canvases) show few or no refs. The agent can still use screenshots and
  coordinates.
- Finding out that an app allows only one copy means trying a second, which can bring
  yours to the front for a moment. Pcode does that once for each build of an app until it
  restarts.
- A window that was minimized or full screen doesn't go back to that.
- If you bring an app the agent is using to the front, from the Dock for example, its windows
  are still on the hidden display. Use the **Apps** tab.
- macOS shows the virtual display in **System Settings > Displays** while it
  exists, as "Pcode GUI Sandbox".

## Pcode's own UI tests

Pcode's Swift test suite uses the same virtual display, so test windows don't
pop up over your work while `make app-test` runs. Set `PCODE_TESTS_VISIBLE=1`
to show them on your main screen instead, for example to watch a failing test:

```sh
PCODE_TESTS_VISIBLE=1 make app-test ONLY=LiveBrowserTests
```

Windows opened during a test run go there automatically, whether the test or the
app opened them.
