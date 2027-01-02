# iPhone and iPad app

Status (2026-12-31): it lists every session in the Status view's groups, follows one
live, changes its model and effort, sends it messages with pictures and files, shows the files its answers name, shows what it changed and whether that is merged, stops it, starts new ones and forks them from any finished answer or from the latest turn, on any computer it was told
about, in the simulator or on an iPhone.

```
app/ios (SwiftUI) ── WebSocket, encrypted, a key per phone ── pcode mobile (src/pcode/mobile.py) ── session hosts
```

## Run it

Requires iOS 26 or later. Test [dictation](../docs/app/composer.md#dictation) on a physical phone for microphone routing, interruptions and on-device models.

Opening the microphone takes about 0.3 s on an iPhone Air (audio session 45 ms, voice processing
105 ms, engine start 145 ms), and the first buffer arrives 0.1 s later. Keeping the engine between
dictations, or building it ahead of time, was measured and saves nothing: the same work moves into
`prepare` or `setCategory`.

```sh
xcodebuild -downloadPlatform iOS     # once: the simulator, about 9 GB
pcode mobile                         # leave running
make ios-run                         # build, install, launch, already connected
make ios-test
```

`PCODE_MOBILE_OPEN=<host id> make ios-run` opens a session with no tap, and
`xcrun simctl io booted screenshot out.png` takes the picture. The first boot of
a new simulator is slow for a few minutes: a launched app may not be on screen
yet, which is not a crash.

`app/scripts/ios.sh ui-test` taps and types its way through the app: it connects,
switches between two computers, starts a session, sends a message, and stops a long
reply. It starts sessions in the first project and uses the first session listed on
`PCODE_MOBILE_URL`, so point it at a `pcode mobile
--port N` with its own `PCODE_HOST_DIR`, `PCODE_SESSION_DIR` and `XDG_STATE_HOME`,
and a saved session in a throwaway project. Record it with `xcrun simctl io <device>
recordVideo`. `make ios-test` leaves these tests out.

`ONLY=testFilesInTheConversationOpen` needs more of that session: an answer that names
`gateway.py:506` and `TranscriptView.swift:5000-5004`, both files of its project, and before it
a `read_file` step for lines 500–524 of `gateway.py`.

`ONLY=testReviewingChangesAndAttachmentsInOrder` needs a first session that changed three files or
more and whose answer shows four pictures, clips, documents or pages.

`ONLY=testLinesOfADiffGoInTheMessage` needs a first session that changed two files or more, the
first two by two lines or more in a row.

For an 11-inch iPad simulator, set `PCODE_IOS_DEVICE` to its name or UDID.
With two saved sessions on the throwaway server, run
`ONLY=testSidebarSwitchPreservesDraft app/scripts/ios.sh ui-test` to check the
landscape sidebar and keyboard shortcuts. If the first session has tool steps,
it also opens and closes the Work inspector.

To measure scrolling, give the test a file to write to. It scrolls through 40 turns and reports the
main thread's CPU time for each frame, which other work on the Mac changes little. Budget 8.3 ms at
120 Hz. `PCODE_SCROLL_KIND` (`text`, `pictures`, `video`, `figures`) leaves out the rest:

```sh
TEST_RUNNER_PCODE_SCROLL_BENCH=/tmp/scroll.txt ONLY='TranscriptOpeningTests/scrollPastMedia()' app/scripts/ios.sh test
```

`PCODE_SCROLL_ROWS` names a JSON file with the rows of a real conversation (`Transcript.rows`, with
each answer's `media`) to scroll instead. Made-up ones hid that text, and not media, cost the most.

Then measure on a phone. A fling runs on its efficiency cores, where three pieces in one frame took
7 ms that a Mac's simulator never showed. `xctrace record --device <UDID> --template "Animation
Hitches"` says which frames were late, and its `time-profile` what ran in them. Check that there are
about 120 `hitches-updates` a second: with the phone locked or another app in front there are none,
which reads as perfect.

## On an iPhone or iPad

By default `make ios-device` updates every reachable paired iPhone and iPad. Set `PCODE_IOS_DEVICE` to a name or UDID to update just one.

Once: sign in to Xcode with an Apple account (a free one will do), connect the
phone by cable and tap Trust, turn on Settings > Privacy & Security > Developer
Mode, and put the phone and the Mac on the same tailnet. Then turn on Phone access in
Pcode.app's Settings > Phone (or run `pcode mobile on`), and:

```sh
make ios-device
```

It hands the app a link like the QR code's, and the app keeps what it needs, so it opens
from the Home Screen afterwards. The first launch may need approving in Settings > General >
VPN & Device Management. An app signed with a free account stops opening after 7
days: run it again.

Keep Tailscale on while using the app: it is how the phone reaches the Mac. It is not what
keeps the traffic private, though the address is a `ws://` one: that is encrypted from the
phone to the Mac (below).

`error: the following command failed with exit code 0 but produced no further output` is not a
failed build: `xcodebuild -quiet` prints it above files that compiled with warnings. A build that
did fail ends in `Build failed for <device>`.

If the phone stays `unsupported` in `xcrun devicectl list devices` after Trust, the
CoreDeviceService process is stale: kill it by PID and it comes back on its own.

## When it crashes, freezes or shows nothing

**On the Mac first.** `~/.local/state/pcode/mobile.log` has each phone connecting and leaving,
and how long each fork, start and first transcript took. The app's own reports land in
`~/.local/state/pcode/phone-reports/` when it next starts and connects: iOS's diagnostics
(crashes, hangs) with `trail_before`, what the app did in the run that died, and `trail`, the run
that sent it. In the trail, `open`, `transcript` and `shown` with the same ID say where a blank
screen got stuck: no `transcript` is the Mac or the network, no `shown` is the phone laying it out.
A `reopen` is a reconnect with the conversation already on screen, so no `shown` follows it.
The log and the trail have no text of a conversation, title or path. iOS's own diagnostics are
kept as they came, and the message of a crash can have some.

**Off the phone,** which needs it paired and in reach, but not the app to start:

```sh
phone=<UDID from `xcrun devicectl list devices`>
xcrun devicectl device info files --device $phone --domain-type systemCrashLogs | grep PcodeMobile
xcrun devicectl device copy from --device $phone --domain-type systemCrashLogs \
    --source PcodeMobile-<time>.ips --destination /tmp/crash.ips
xcrun devicectl device copy from --device $phone --domain-type appDataContainer \
    --domain-identifier com.pcode.mobile \
    --source "Library/Application Support/Reports/trail.log" --destination /tmp/trail.log
```

An `.ips` is a line of JSON and then a JSON object. Its frames have names already; MetricKit's have
only a binary's UUID and offsets, so take the `.ips` when there is one.

**A freeze looks like a crash.** `0x8BADF00D`, "Failed to terminate gracefully", means the app was
already stuck when the user swiped it away, and the main thread's stack says on what. A freeze
nobody swiped away leaves no `.ips`. In a simulator the app sits at 100% CPU: `sample` its pid.

**Try it under a long conversation.** SwiftUI's update loop hung only with several screens of
Markdown on it, never with a short session. Never move the first responder, or turn off a focused
text view, inside `updateUIView`: see `MessageField.settle`.

## Connecting a phone

`src/pcode/mobile_setup.py` does it all, for Pcode.app's Settings > Phone and for the
command line alike: `pcode mobile status|on|off|link|remove|reset`, one JSON line each. `on` is a
LaunchAgent, `com.pcode.mobile`, which restarts itself within a minute of a pcode update.
`link` is what the QR code holds, `pcode://connect?name=&url=&relay=&key=&code=`, which the app
scans itself and the iPhone's own camera opens in it. `key` is the Mac's public key and
`code` lets in one phone, once, for 10 minutes.

**Who may connect** is `src/pcode/mobile_access.py` (it says what is sent) and `PhoneKey.swift`.
Phone and Mac each have an Ed25519 key and sign the name of the encrypted channel they are in.
The Mac keeps phones' public keys and unused codes in `mobile-access.json`, its own key in
`mobile-key`. It is all in the first messages of the socket, not in HTTP headers, so a relay
can pass it on.

**The encryption** is `src/pcode/mobile_channel.py` and `SecureChannel.swift`: the Noise Protocol
(`Noise_NN_25519_ChaChaPoly_SHA256`) with new keys for each connection, so a key that is stolen
later opens nothing recorded before. Written here on CryptoKit and `cryptography`, as it is
about 60 lines a side; both are checked against the vectors of two other implementations (`tests/data/noise_vectors.json`).
A relay sees when messages are sent and how long they are, and can only hold them back: one
it changes, repeats or drops ends the connection. There is no way to connect without
encryption, so an app and a pcode from either side of this change can't talk. Whoever
changes the handshake changes `PROLOGUE` with it.

**To replace Tailscale** (with a relay, say), write a class with `name`, `check` and
`connect` in `src/pcode/mobile_network.py` and return it from `current`. The tab, the
code and the iPhone app only see its name, its address and what it says is wrong. A
relay can pass the WebSocket's messages on as they are. Three things are still between one side
and the network, not phone and Mac: the check for a computer's proof over HTTP
(`mobile_network.answers`), the limit on connections that haven't said who they are, and how the
Mac notices that a phone is gone (`PONG_SECONDS`), which a relay has to tell it by closing.

## Decisions and why

- **Rows are reduced on the Mac.** The app gets `prompt`, `answer`, `tool` and
  `note` rows, not pcode's events. Host protocol versions must match exactly, and
  a phone's app will often be older than the Mac's pcode. Unknown message types
  and fields are ignored; only a changed `VERSION` refuses to connect.
- **A turn is its message, what the model wrote, and a line of work between each two**
  (`TranscriptItem`). Text never folds: guessing which message was the answer kept hiding real
  ones. The Mac says which are `final` (a turn's last one, a reply to a mid-turn message, and
  one the user wrote right after), which only decides their buttons, and which are `muted`:
  short, and the model went on from them. See [Muted notes](quiet-transcript.md#muted-notes).
  Tool calls and thoughts fold into the line, which opens a sheet. While a turn runs, its last
  line stays on `Thinking`, `Working` (once actions start), or `Answering` beside the action
  count rather than naming individual running commands, so fast tool bursts never flash in the
  scrollback. Never inline: a turn can have hundreds of steps, and opening them would lose the
  reader's place. Failures, warnings and Stopped are shown unfolded.
- **Following goes past notes.** It stops where a message longer than the page starts, and goes
  on once a call follows that message (`TranscriptItem.goesOn`).
- **A long conversation is laid out from its end.** All at once took about two seconds, most of
  it measuring text. The turns where reading starts show first, and older ones come in above in
  batches of a few screens (`layOutOlder`), with the page scrolled by as much in the same frame.
  Not while a finger moves it, nor while following an answer. `TranscriptText` keeps the sizes it
  measured, as stacks ask for the same ones again. Hand `ForEach` an array, not a slice: with a
  slice every text on screen was updated again for each batch.
- **Only what is near the screen is in the window.** With no lazy stack, SwiftUI goes through every
  view in the page's tree for each frame of a scroll, in sight or not: 7 ms for a conversation of
  260 texts, where a page of two takes 1.6. So each item has a SwiftUI tree of its own
  (`HostedItem`), and it and each text in it leave the window while far away (`Holder`). They are
  kept, as making them again is what takes long, and come back one a frame, or at once if they
  would show (`PageWatch`). A picture is let go of while far too, by a view that loads it without
  SwiftUI (`NearPicture`): as state, it had its surroundings made again three times in the middle
  of a scroll. Nothing leaves while VoiceOver runs. What needs
  the page's scroll view (`.scrollView`, `onScrollVisibilityChange`) finds none inside an item.
- **State that changes as a scroll starts or stops must not be read by the page's `body`** (`Motion`).
  Items are equatable, so that the page can change without them.
- **Answers have no bubble,** which would squeeze code and tables. A table is a
  grid when each row fits on one line, or when wrapping its one long column makes it fit.
  Else one that is mostly figures scrolls sideways with its first column staying put, since
  figures are read down a column, and any other is shown as records.
- **Charts are drawn by the Mac app's code.** `app/shared/Figures` is compiled into both
  apps (each project includes the folder), so the format and the look can't drift;
  platform parts (hover or tap, menus, sheets) stay in each app. `tests/data/chart_cases.json`
  holds the format's cases, for both apps and the terminal's parser.
- **Files an answer shows are fetched from the Mac** (`mobile_files.py`, `MediaStore.swift`). A
  finished answer's row lists them (`media`) with their sizes, so a picture has its place before
  it loads and nothing below it moves. While the answer streams, each has a placeholder. The
  phone asks only for what a row lists, since an older pcode never answers.
- **Only files the open session's answers show can be fetched,** by the path as written, and only
  of the kinds an answer shows, judged by the real name behind any link. The Mac decides from its
  own copy of the conversation. A connected phone can already do more, so this is a second line.
- **One piece is on its way at a time,** whatever the file, so a video holds up neither the
  pictures nor a ping. Pictures and videos up to 5 MB load once they are within a page of the screen; anything else
  on a tap. A video's poster comes from the Mac first (`poster` message, advertised as `posters`
  in `hello`; Quick Look makes it), and from the video itself once that is here.
  The Mac sends up to 100 MB. The phone keeps them in Caches, by computer, path and `stamp`, up
  to 500 MB. Leaving the session stops what is coming; a lost connection only pauses it.
- **Project files open from the words that name them** (`mobile_sources.py`, `SourceSheet.swift`).
  The Mac finds the names in finished answers and file steps, checks that each is a file, and lists
  them in the row (`sources`), so nothing that leads nowhere looks like a link. The text itself is
  sent on a tap, as it is then. The phone keeps the last eight in memory and asks with their `stamp`.
- **Only named files in the session's own folders can be opened,** judged after following links.
  Files that usually hold secrets, `.git` and a session in the home folder are left out. A name
  without its folders counts when one file that Git does not ignore fits it. In a worktree that is gone, the main
  checkout's copy opens and says so.
- **The Mac colors files and diffs** (`code_colors.py`, `mobile_diff.py`), with Pygments. It has the
  whole files: read without the rest, one in eight of this repo's Python diffs got clearly wrong
  colors, mostly inside docstrings. A removed line gets its colors from the old version and any
  other from the new one. Edits Git has no versions of are read hunk by hunk. What each part is goes
  over as numbers, and the phone picks the colors. Pygments has a process of its own, since a
  pattern that takes forever would hold up every phone, and is stopped after a few seconds.
- **Prism colors code blocks on the phone** (`CodeColors.swift`, `app/shared/Code`), as the Mac app
  does, because an answer's text is still coming in. Both get `app/resources/prism-bundle.js`, which
  `app/scripts/bundle_prism.py` writes: 56 common languages load with it, and 229 more each on its
  first use, in about a millisecond. All at once took ten times as long to load. Twelve of
  Prism's are left out, as they change a common language for good. A line of 5,000 characters or
  more keeps the whole block plain: some patterns take seconds on one.
- **A `UITextView` shows source files** (`SourceReader.swift`). It only draws as wide as itself, so it
  is as wide as the longest line and moves sideways inside a scroll view, with the line numbers
  beside that. Its own Find can't do that, so `SearchedSource` finds, marks and goes to matches. It uses
  the older layout (TextKit 1), all of it at once: 70 ms for 6,700 lines, where guessing put line
  4,000 far off. VoiceOver gets the lines that show, as a text view goes through the whole file.
  Runestone did this at first. Without its grammars, which made the app 42 MB and not 18, it
  wasn't worth a fork to give it our colors.
- **Files and diffs are read in order** (`Pager`). Tapping a changed file opens it among all of
  them, and tapping a picture, file or drawing opens the session's slideshow there
  (`SessionAssets`, the same list as Pcode.app's). A page becomes the current one once the scroll
  rests, and only it and its neighbours exist. A web page keeps sideways drags for its own
  controls, so there only the buttons turn the page. Quick Look can't show pages, drawings or
  files still to load, so it is only a button, for selecting text in a picture or marking it up.
  Side threads have no slideshow and still open Quick Look.
- **iOS can't show an SVG,** so one is kept as a picture `SVGRenderer` made. A `compare` block
  shows its sides under their headers. Matching small screenshot pairs use a draggable divider by default. `view: stacked`
  and `view: side-by-side` select the grid instead. Accessibility text sizes always stack.
- **A page has the Mac's rules,** `WebPageRules.swift`, compiled into both apps. Its own dialogs
  (`alert`, `confirm`) don't show on the phone.
- **Both sides must find the same files in an answer.** `tests/data/media_cases.json` and
  `compare_cases.json` hold the cases, for `mobile_files.py` and `MarkdownBlock`.
- **Drawings are written once and coloured by each app.** An `svg` block names its colours by
  role (`{{text}}`, `{{accent}}`; the list is `ThemedDrawing.colorNames`), and the app fills in
  its own for light or dark. `SVGRenderer` draws them, and the Mac's `.svg` files, with WebKit:
  AppKit drops arrowheads and UIKit has no SVG. An `svg` block that names no colours is source
  to read and stays code, unless it is large and has several labels: models draw mockups in the
  real thing's colours, and 10,000 characters of source is no answer. `tests/data/drawing_cases.json` holds the format's cases.
- **Layout tags become an ordinary `svg` block.** One written in `<row>`, `<box>` and `<arrow>`
  is sized and routed by us (`LayoutTags.swift`, `LayoutPlacement.swift`, `LayoutRoutes.swift`,
  painted in `LayoutPainting.swift`), so models write a third of the tokens or less. The router
  is meant for neighbours and a few longer arrows; the prompt sends tangles to ordinary SVG.
- **Mermaid sequences and schemas are laid out by MermaidKit and painted by us**
  (`MermaidDrawing.swift`), so both apps know a diagram's size before drawing it and use their
  own colours. One that MermaidKit only partly understood, or that would be too small to read,
  stays code, and so does every other kind.
- **Models are named by one rule for both apps,** `app/shared/Names/ModelShorthand.swift`.
- **What is still arriving doesn't change kind.** While an answer streams, a chart holds its
  place at its final height, and a table's header, a half-written row and a fence's language
  wait until it is clear what they are (`MarkdownBlock.parse(isStreaming:)`).
- **Both apps use `MarkdownSettler`, `RevealQueue` and `SmoothScrollGlide`** (`app/shared/Streaming`).
  The phone's parser marks safe blank lines; a list can continue across one.
- **An answer is written out in reading order** (`AnswerReveal`). One queue covers all its blocks: a
  mask uncovers each text, and markers, tables and figures show once the text above them has. What
  was there when the reader came is not written out again. SwiftUI sets a text's new width up to a
  frame after its new content, so a changed width means measure again, not a rotation.
- **Following scrolls in one motion** (`PageGlide`), which sets the scroll view's offset itself.
  Animating `ScrollPosition` for each line restarted the motion each time, with jumps of up to 70 points
  in a frame. `TranscriptOpeningTests` samples every frame; set `TEST_RUNNER_PCODE_SCROLL_TRACE` to a
  path to keep the samples.
- **120 Hz needs `CADisableMinimumFrameDurationOnPhone`** in `Info.plist`. Without it iPhones hold
  display links to 60 Hz. The simulator always runs at 60, so check this on a phone.
- **It scrolls along only from the end.** An answer is read from the "Worked"
  line above it (`TranscriptItem.reading`): a finished one opens there, and one coming in stops
  following there, once, instead of running off the top. Latest goes on past it.
  When rows must go (`Transcript.trim`), old steps go before anything that was said.
- **It observes, it does not attach.** An attached terminal marks the session
  seen, and approvals go to the terminal attached last, falling back only when
  that connection drops. A suspended phone would hold one up.
- **A message joins the running turn** (`steering`), and the app shows it as
  waiting until the model has it. Slash commands are not run (they need a
  terminal): the model gets them as plain text.
- **An attached file goes ahead of its message,** in pieces small enough for a ping to get
  through between them. The Mac keeps it with the pasted images (`mobile_uploads.py`) and
  says how to name it, and the message then names it by path, as one written in Pcode.app
  does: no session or host needs to know. The app shows such paths as "Image 1" or the
  file's name (`SentMessage`). Photos are made smaller on the phone, which also drops where
  they were taken; screenshots go as they are. `hello`'s `upload_limit` says a Mac takes files.
- **Send never waits.** The message leaves the box for `Gateway.outbox` and shows as a faded
  bubble until the conversation has it. One at a time per session, so they arrive in order;
  with no connection they wait for the next one. A connection lost while a file goes up starts
  that message over, but one lost after the message itself went out is "Not sent", since the
  Mac may have it (it goes once the conversation shows it). Later ones wait for a failed one
  to be retried or taken back. The outbox is in memory, as drafts are: closing the app loses it.
- **What a session changed** (`mobile_changes.py`) is worked out in Python as Pcode.app does in
  Swift: Git's record of the session's worktrees (`changes.json`), which outlives the merge,
  then the edit events for files anywhere else. Change one side's rules and change the other's
  (`RecordedChanges.swift`, `WorkGlance`). Only the open session is looked at, and GitHub is
  asked only about it. Git runs only in the session's own project: in a folder macOS guards, such
  as `~/Documents`, it hangs until someone answers a question on the Mac.
- **CI on pushed work** is a line under the last answer, by the Mac's rules and in its words
  (`app/shared/CI`, [session display](session-display.md#ci-on-pushed-work)). It shares a row of
  fixed height with the answer's buttons, since it comes a moment after the answer.
- **A diff is asked for by a listed file's id,** never a path, and is each commit's part in turn,
  then what is uncommitted. It stops at 1,000 lines or 128 KB. Long lines wrap, or
  scroll sideways from a button. Tapped lines go in the message as a quote, like a file's. No comments, staging or merging: a phone is for checking what was done.
- **A call is one step** however often pcode sends its start, which it does each time what a
  worker is doing changes. The same step several times in a row is listed once, with a count.
- **A new session starts as a pane in Pcode.app does** (`pcode --host --spawn-only`,
  in a process of its own, with the project's direnv), so it gets the project's
  profile, model and worktree setting. A project whose launch code is not trusted yet
  has to be opened on the Mac first. The phone picks from projects with saved
  sessions; it cannot name another folder.
- **A session is on screen before the Mac has it** (`Launch`, `Gateway.launch`). Starting or
  forking takes seconds, so the sheet closes at once on a conversation with the message in it (and,
  for a fork, the rows it goes on from). Once the Mac answers, the session's name takes the launch's
  place in the same screen, with whatever was typed. The first message is this device's own bubble
  until the prompt's row comes: the Mac's copy of it, queued and then briefly in neither place, would
  make it blink. One that fails stays in the list, to edit or try again. The message box names the
  model the sheet showed until the Mac says (`Launch.expectedChoice`).
- **The list's selection says which conversation is open** (`Gateway.show`), never its screen's
  `onAppear` and `onDisappear`. SwiftUI can call those in any order while a sheet closes over the
  screen. That closed a new session's conversation while it was on screen, which left it on
  "Loading conversation" for good: in `mobile.log`, a `Started a session` with no `Sent session`
  after it. For the same reason the screen resets nothing when it is said to disappear.
- **What is at hand shows first, and the Mac's copy takes its place** (`Gateway.atHand`): a new
  session's message, or the conversation as it was when last left. The last 20 are kept, in memory
  only. One with a later answer since (`Session.mark`) is waited for instead, as it would open at
  the old answer and then jump. "Updating" shows only once the Mac takes over a second.
- **New Session shows what the Mac would start with** (`options` message, advertised as
  `"options": true`): the project's model by its name, its effort, and the context limit on it
  (`pcode.mobile_options`), which the sheet can change for that session only. A model whose window isn't known has no limit to set, as on
  the Mac.
- **Forking copies lock-free and works even while a turn is running** (`fork` message,
  advertised as `"fork": true` in `hello`). Finished answers carry their `turn` ID
  (`run_id`) so each response's `⋯` menu can fork right after that turn (`--fork-turn`);
  the session toolbar and list context menu fork from the active tip (passing
  `--fork-keep-turn` when a first message is sent, or handing back the running prompt as
  a draft in `done` when empty). `ForkSessionView` mirrors `NewSessionView` so the user
  can change the model or start typing before waiting on worktree creation.
- **Add to Message quotes are drawn, not printed.** `PromptQuote` (`app/shared/Names`) has the words
  both apps send a quote in and reads them back, so a prompt from either shows its quotes beside a
  bar above what was typed. Only that exact form counts; a `>` someone typed stays as typed.
- **Long-pressing a sent prompt opens Copy, Add to Message, and Edit** (`edit` message,
  advertised as `"edit": true` in `hello`). Main turn prompts carry their `turn` ID
  (backfilled on live turns via `session_changed`), and tapping Edit loads the prompt into
  the composer with an "Editing prompt" banner while preserving any unsent draft. Sending
  calls the host's `edit_prompt` RPC (cancelling any running turn, branching from before
  that turn, and queuing the revised prompt).
- **A project in `~/Desktop`, `~/Documents` or `~/Downloads` is tried before a host starts there**
  (`mac_privacy.py`). macOS judges the service as its own Python, not as Pcode.app, and a read it
  hasn't been allowed hangs until someone answers on the Mac. Trying raises that prompt, which
  outlives the try, so the phone can say to allow it. That Python is signed ad hoc, so expect
  macOS to ask again after an update of it.
- **The sliders in chat open display controls.** Thinking is a device preference with its own submenu: Show All keeps
  model-provided thoughts inline, Latest Only (the Mac's Auto-collapse) keeps the latest open over the calls
  it led to, then folds it into Work once the model moves on (the next thought, a message or the
  end of the turn, as on the Mac), and Hide (default) omits them from both. It does not change model effort or the Mac's view.
- **An answer or thought being written is sent as what was added to it** (`appended` in a `rows` message),
  and whole once it is done, which is how it turned out. Only to an app that says it `appends`
  when it opens a session; an older one gets the whole row each time.
- **The list is the Mac's To Do** (`SidebarView`): Pinned, Needs You, To Do, Running, then Done,
  folded. Empty groups are omitted. A swipe, the title menu or the button under the last answer marks it done
  (`finish`), which syncs like pins: the server writes `mobile-done.json` for Pcode.app to take
  in, and reads the app's marks from `app-done.json`. The server decides what is done
  (`_Done.has`, the same rules as `SessionDone.isDone`; the app also shares which work needs the user), so the phone needs none of them. The
  other view is Status, with Unread and Read, and is all there is with a pcode that doesn't say
  `done_sync`.
- **Spaces are read from the file Pcode.app saves them in** (`mobile_spaces.py`), not shared through one
  like `app-pinned.json`: it is written on every change, and this works with the app closed. Each session
  says which Spaces its project is in, by the same rules as `ProjectScope.includesProject`, so change both
  together. A phone narrows the list itself and keeps its own choice for each computer. Without that, pins
  of every Space showed on the phone and looked as if they didn't sync.
- **What is unread comes from Pcode.app** (`app-unread.json` in the state directory, written by
  `ReadStateStore`). A host's `unseen` flag only says that nobody was attached when it finished,
  and the app is attached to every session it has open. The flag still counts for what finished
  after the app last wrote the file, such as while the app is closed.
- **Reading on the Mac marks a session read on the phone, not the other way round.** The phone
  remembers which turn it has seen of each session (`mark`).
- **Usage is the Mac's Plan Usage panel** (`UsageSheet` from the sidebar or chat controls), with the same
  bars (`app/shared/Usage`). The Mac answers a `usage` message from the readings `/model auto` and
  Pcode.app keep on disk, then again once the providers were asked, which takes up to half a
  minute. The button only shows for a pcode that says it has `usage`.
- **A stopped session is shown from its journal** and starts again only when it is
  sent something. A look starts nothing.
- **`pcode mobile` keeps the sessions a phone uses running** for an hour after it
  last opened or messaged them. A host with no terminal stops 15 seconds after its
  answer, before anyone looks at the phone again.
- **Each computer runs its own `pcode mobile`,** and the app connects to one at a
  time, so nothing has to be shared between them.
- **Green means it answered** (`MachineState`). An open socket proves nothing: it stays
  open when the Mac goes to sleep, and a relay would answer the WebSocket's pings by itself. So
  the app sends a `ping` message through the encrypted channel every 10 seconds, gives up after 15,
  and is green only once this connection has also sent its session list. Other computers
  are asked, only while the Computers sheet is open, for the proof `mobile_network.answers`
  uses, which needs no connection and doesn't say who asks. They are blue, not green:
  they can be reached, but are not the one being controlled. "Last seen" is the last
  such proof.
- **Open `ask_user` questions sync live across Mac and phone** (`questions` in `hello`,
  `question` on session rows and as a live message for the open session, and
  `dismiss_question`). Answering sends the same shared `AnsweredQuestion.format` plain-text
  reply as Pcode.app so both devices render the styled Q&A bubble and the first answer wins.
- **Side threads (`/btw`) adapt to the detail container's width** (`SessionInspector.sideSplitThreshold = 880`,
  advertised as `"asides": true` in `hello`). At 880 pt and up (13-inch portrait iPad at 1024 pt,
  11-inch landscape with sidebar at ~882 pt), `/btw` docks as a right-hand column of
  `min(380, max(340, detailWidth - 540))`, mutually exclusive with Work and Changes; below 880 pt
  (11-inch portrait iPad, iPhone, narrow Split View), it opens as an interactive `.medium`/`.large`
  sheet that keeps main scrollable behind `.medium`. Single-model target overrides, Summarize/Merge,
  Reference in New Session, text-selection quoting both ways, and saved journal `btw:` threads all
  work; main Stop (`cancel_turn`) no longer cancels running side threads.
- **No Wake button.** Wake on LAN is a broadcast on the local network, which Tailscale
  doesn't carry and iOS allows only with an entitlement. Another awake Mac on the same
  network could send it one day. Until then the app says to keep the Mac awake.
- **iOS doesn't tell an app the phone's own name,** only "iPhone", so the Mac numbers them.
  When each was last connected is in `mobile-phones.json`.
- **A phone can run commands on the Mac,** since a message can ask for one.
- **Loopback only.** Reaching it from a phone is Tailscale's job (`tailscale
  serve` in front of it), not a port opened here. A key is required anyway,
  and requests from web pages are refused.

## Next

1. Approvals, asked of every device at once with the first answer winning.
2. The relay for everyone, in place of Tailscale: a prototype is in [relay.md](relay.md).
3. Push notifications (needs a paid developer account).
4. Earlier history.
