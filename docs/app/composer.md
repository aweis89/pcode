# The composer

The native composer sits at the bottom of every session pane. You can type immediately before a waking session finishes attaching, override the model, thinking effort, or sub-agent policy for the session, steer or interrupt a running agent mid-turn, and toggle sandboxing live.

![Native composer card with status strip above and toolbar controls below](../assets/screenshots/app/composer-light.png#only-light){ .shot-medium }
![Native composer card with status strip above and toolbar controls below](../assets/screenshots/app/composer-dark.png#only-dark){ .shot-medium }

*The native composer: session title, Plan 4/4 meter, Side and Thinking toggles above; model, effort, context meter, Full access, and steering controls below.*

In narrow panes, **Send** and **Stop** stay on the right. Open **…** for controls that no longer fit, such as send mode or thinking effort. Hover a shortened model label to see both names in full. In Peek and Conductor, the label above the draft shows where your message will go.

## Composer styles

Pick a look in **Settings > Editor > Composer**. Open composers change right away, and every style has the same controls. The style also applies to Conductor, Peek, `/btw`, sub-agent messages and the Board's task prompt.

- **Classic** (default): controls and text share one card.
- **Slim:** a thin, softly rounded box that grows as you type, with the controls floating above it.
- **Pill:** just as thin but fully rounded, with the controls tucked under it, which keeps them apart from the live status line and still while your draft grows.
- **Studio:** a roomy raised card with a toolbar under the text.
- **Line:** no card, just your text under a fine rule with the controls below.

## Per-turn `$model` / `+effort` overrides and model switching

Anywhere in a prompt (or in `/side`), type `$` to complete a `$provider:model` ID and `+` to complete an effort level (`low`, `medium`, `high`, `xhigh`, `default`). That overrides the model or thinking effort for that single turn without changing the session's default.

To switch the session's model across every connected provider (Claude Code, OpenAI Codex, Antigravity, Anthropic, OpenAI, Google, Bedrock, OpenRouter, Ollama, plus [model teams](../model-teams.md#model-teams) and fallback chains), press `⌘L` or click the model pill. The catalog is cached locally, so `⌘L` works immediately on a brand-new session before it attaches, and you can type any custom `provider:model-id`, `team:NAME`, or `chain:...` directly.

The models you use most and most recently are listed first, under **Frequent**, so switching back and forth between a few takes a couple of keys. Searching keeps them ahead of other matches too.

With two or more subscriptions, the list starts with **Auto**, which picks a model by how much of each plan is left. Its row says what it would choose now. While Auto is choosing, the pill reads `Auto · …`; hover it to see why. Pick any model to override it for this session. **Use for New Sessions** is the only thing that changes your default. See [Auto](../providers.md#auto-pick-by-remaining-budget).

![Model popover listing Antigravity, Claude Code, and OpenAI Codex models together](../assets/screenshots/app/model-picker-light.png#only-light){ .shot-compact }
![Model popover listing Antigravity, Claude Code, and OpenAI Codex models together](../assets/screenshots/app/model-picker-dark.png#only-dark){ .shot-compact }

*Press ⌘L to switch across every connected provider (Antigravity, Claude Code, and OpenAI Codex) or type any provider:model-id directly.*

When pcode falls back to a backup model after a rate limit, the model pill tints orange with an arrow; hover it to see what it switched from. The same orange pill appears when the provider itself answers with a different model than the one you picked, for example because your organization restricts it: the pill names the model that answered, and hovering shows your choice. The terminal footer shows this too (`↳ claude:claude-haiku-5-5, not claude:claude-opus-5-6`).

### Thinking effort

The model pill also shows the model's thinking effort, like `Opus 5.6 · Medium`, and the `⌘L` picker lists the levels beside the models. They always apply to the checked model (the one in use), whichever row is highlighted. Click a level to use it, or press `→` in the search field, choose with the arrows, and press `Return`; `←` goes back to the models. The level is for this session; each model starts new sessions at the level saved for it.

To change effort without opening the picker, step it with `⌥⌘N` / `⌥⌘P` or run `/effort`. Models without configurable effort show none.

### Lead and Workers

The top of the `⌘L` picker shows the two models this session uses: **Lead**, the one you talk to, and **Workers**, the ones its [sub-agents](../subagents.md) run on. Press `Tab` or click to switch which one you're changing. Moving through the list never changes what you're editing.

Workers start as **Same as lead**, which follows the session's model when you switch it, and the row says which model that is now. Pick any other model to fix this session's workers to it, whatever leads. The effort levels beside the list set how hard the workers think; **Default** leaves it to the worker model's own effort. A chain has none to set.

`Return` or a click changes **this session only**. When that differs from what new sessions start with, the bottom of the picker shows both and offers **Use for New Sessions**. To pick a model and make it the default in one go, press `⌥Return`. Sessions that are already open never change.

When workers run on a different model than the lead, the model pill shows both, like `Fable 5.2 → Opus 5.5`. Hover it to see where the worker came from: this session, your default, or quota spill when the lead's plan is running hot. Model teams (`team:NAME`) name their own worker, so there's nothing to set under Workers.

## Context limit

The pill above the editor shows how much context the session uses out of its limit, like `42k/400k`. Click it to change the limit: drag the slider, click a preset (**Max** is the model's whole window), or type a number such as `300k`. A smaller limit keeps requests quicker and cheaper; a larger one keeps more of the conversation word for word. When the session nears the limit, older messages are [summarized](../context.md#context-compaction).

Changes apply to **This session**, even mid-turn, and stay with it when you reopen it. Pick **New sessions too** to also make the limit your default; the card always says what new sessions start at. **Reset** takes the session back to that default.

## Live mid-turn send modes: steer, queue, interrupt

You never have to wait for a turn to finish before writing your next instruction. While the agent is busy, the **Send** button shows what `Return` will do: an up arrow steers the reply, a clock queues your message, and a bolt interrupts. Hold the button or right-click it to pick a mode for your next message, or press `Ctrl+S` to cycle through them. A click still sends, and `Ctrl+Return` interrupts and sends immediately. When the mode isn't `steering`, a pill beside the model names it too.

This works in the main composer, Peek and Conductor. `/btw` has them too, except interrupt: a follow-up sent while the side thread answers steers that answer, or waits for it if you pick Queue. **Stop** sits in the row with the model.

![Mid-turn composer status strip showing animated spinner, elapsed time, background jobs pill, and Plan 3/5 progress bar](../assets/screenshots/app/composer-status-strip-light.png#only-light){ .shot-medium }
![Mid-turn composer status strip showing animated spinner, elapsed time, background jobs pill, and Plan 3/5 progress bar](../assets/screenshots/app/composer-status-strip-dark.png#only-dark){ .shot-medium }

*Mid-turn status strip above the composer: running jobs pill, Plan progress bar, and Side/Thinking toggles.*

| Mode | What happens when you send mid-turn |
| --- | --- |
| `steering` (default) | Delivers your message on the next model request after in-flight tools finish. If the agent is blocked waiting on a shell command, the wait ends and hands the model a background job handle so it sees your steering right away. A wait on another session ends the same way, and that session keeps working. |
| `queue` | Waits for the current turn to finish, then runs your messages as follow-up turns in order. |
| `interrupt` | Cancels the current turn, clears pending messages, and sends right away. Any running shell command stays alive as a background job. |

Pending messages float above the composer as preview bubbles. `Ctrl+C` is two-stage so one keypress never kills a turn by accident: if you have text in the composer, the first `Ctrl+C` discards the draft (undoable with `⌘Z` and saved in `↑` history); with an empty composer, `Ctrl+C` (or the red Stop button) stops the turn and clears queued messages. Change the default mode with `pcode config set send_mode steering|queue|interrupt` (see [sending while the agent is working](../commands.md#sending-while-the-agent-is-working)).

## Live Full access / Sandbox toggle

**Access** in the title bar's **ⓘ** card (`⌃⌘I`; [pin it](sessions.md) for a button of its own; a pill by the editor in Peek) shows **`Full access`** or **`Sandbox`** (with a lock icon if enforced by a remote profile). Click it to flip sandboxing on or off live for the current session, inspect the active backend (**Seatbelt** on macOS, **Files only**, or **Locked**), or set the default for new sessions.

When sandboxed, writes are restricted to the workspace, caches, and temp directories, credential files are unreadable, and network access stays open. You can grant extra writable roots right inside the popover (scoped to `session`, `project`, or `global`) without typing `/allow-writes`.

Above the editor, the context meter tracks input tokens against the model's working window, turning orange at 75% and red at 90% ahead of compaction (see [context](../context.md)).

## Session Agents override

Open [Activity → Sub-agents](activity.md) with the people icon on the session. Expand a worker and choose **Full transcript** to switch the transcript and editor to that worker. The editor shows the recipient and keeps each draft separate. Click **Main** to return. Use `/agents` to reopen the most recent team or [Activity](activity.md) (`⌥⌘2`) to stop a worker or review earlier delegations.

To change delegation for just this session without touching your global defaults, use `/agents`:

- `/agents off|auto|prefer|inherit` sets how much this session delegates.
- `/agents model SPEC|same|inherit` sets this session's workers to a model, to the lead (`same`), or back to your default (`inherit`).
- `/agents effort LEVEL` sets how hard they think.
- `/agents status` shows what's in effect.

Session overrides save to `<saved session directory>/agents.json`, and `--save` on `model` or `effort` also makes it the default. Anything left unset inherits from global `agents.json`.

## Side threads

Press `Ctrl+Q`, click **`Side`** in the status strip, or send `/side QUESTION` (or `/btw`) to open a side thread beside the active session without interrupting the running turn. It starts from a snapshot of the conversation, can run on another model (or fan out to up to four models at once), and lets you **Summarize** back into main as steering or **Merge** when idle. See [Side threads](../side-questions.md) for the full workflow, tool access, and multi-model fan-out.

![Native side-thread drawer open beside the main session with its own mini-composer, Summarize, and Merge actions](../assets/screenshots/app/side-thread-light.png#only-light)
![Native side-thread drawer open beside the main session with its own mini-composer, Summarize, and Merge actions](../assets/screenshots/app/side-thread-dark.png#only-dark)

*The /side drawer docked beside the main conversation with its own reply box, model and effort pickers, and one-click Summarize and Merge.*

## Files, slash commands, shell mode, and references

Start a line with `!` (such as `!uv run pytest tests/test_discounts.py`) to run a command directly in your shell instead of sending it to the model; the border tints orange with a **Shell** badge (see [`!command`](../commands.md#running-a-command-yourself-command)). Start a line with `/` for built-in app commands, session commands, and installed skills (absolute paths like `/tmp/trace.log` stay normal prompts).

Many slash commands open native UI directly: `/diffs` jumps to [Files](files.md), bare `/agents` opens the [Sub-agent Overview](agents.md#sub-agent-overview), `/tools` opens **Tools** in [Activity](activity.md), `/tree` opens the conversation tree, `/switch` opens session search, `/usage` opens Plan Usage, and `/config` opens Settings. See [slash commands](../commands.md#slash-commands) for the full list.

![Composer slash-command completion popup anchored above the caret](../assets/screenshots/app/slash-menu-light.png#only-light){ .shot-medium }
![Composer slash-command completion popup anchored above the caret](../assets/screenshots/app/slash-menu-dark.png#only-dark){ .shot-medium }

*Typing / opens inline completion for built-in app commands, session commands, and installed skills.*

Type `@` after whitespace anywhere in a prompt (or press `⇧⌘A` for the Insert File popover) to fuzzy-search workspace files honoring `.gitignore` and insert a `./path` reference. You can also drop exact references straight from the inspector: press `⌘L` on a line or selection in the [Files](files.md) diff viewer or editor, or in any [diff that pops up](transcript.md), to insert `@path:Lstart-Lend`, or click **Reference** on a command or MCP call in [Activity](activity.md) to paste a formatted excerpt.

![Composer @ file completion popup listing acme-api repository files](../assets/screenshots/app/at-menu-light.png#only-light){ .shot-medium }
![Composer @ file completion popup listing acme-api repository files](../assets/screenshots/app/at-menu-dark.png#only-dark){ .shot-medium }

The first file is highlighted automatically. Press `Return` or `Tab` to insert it, or use `↑` and `↓` to choose another match. To send the literal `@` text instead, press `Escape` and then `Return`.

## Dictation

On **iPhone (iOS 26 or later)**, tap the microphone beside Send or **Dictate** in New Session. Tap the checkmark to append what you said to your draft, or hold the microphone and release to finish. The first time, allow microphone access and wait for the waveform; the phone may need to download a language model. Tap the wand to toggle developer-name corrections and, when Apple Intelligence is available, on-device cleanup. To use [AssemblyAI](#transcribing-with-assemblyai) instead of Apple, tap **•••** above the session list, then **Dictation**.

On iPhone, Pcode reduces background noise while you dictate.

Pcode keeps your iPhone awake while you dictate. With the iOS keyboard microphone, each text update keeps the screen awake for another minute. If you lock the phone, check the draft before sending: words the keyboard hasn't passed to the editor yet may be missing.

Tap **×** to discard the recording and keep your original draft. To skip review, tap the send arrow or **Finish and Start** while listening. Your computer gets only the message, not the audio.

On macOS 26 or later, you can talk instead of type. Start in whichever way suits you:

- **Hold `⌃`** by itself, talk, and let go. It's the [Quick Keys](shortcuts.md#quick-keys) key: a tap opens Quick Keys, a hold talks. `⌃C` and other shortcuts still work. Use one of the other ways the first time: macOS then asks for the microphone, which holding `⌃` never does.
- **Tap `⌃`, then `v`**, and do the same again to stop.
- **Press `⌥⌘V`** to start and again to stop, or hold it while you talk.
- **Click the microphone** beside Send.

Your draft stays in view. A pulsing caret that swells with your voice shows where the words are going, and they appear there as you speak, tinted, and dimmed until the recogniser is sure of them. A live waveform takes over the row of controls so you can see the microphone is picking you up. Start talking when the bar says Listening: that means sound is coming in, and what you say while the speech model loads is kept. With the Mac's own microphone that's almost at once. Bluetooth headphones such as AirPods need a second or so to switch their microphone on; to skip that wait, choose the Mac's microphone in **System Settings → Sound → Input**. The very first time, macOS may also have to download the speech model.

With several editors on screen, you talk into the one with the cursor. Tap `⌃` to see a number on each, press the number to move there, then hold `⌃`. (A sub-agent's message box takes typing only.)

Holding `⌃` works in Sessions; in Terminal and other apps it's left alone, since shells use it constantly. To talk from any app, choose Option, Right Command or Fn as the hold key in **Settings → Speech** and turn on **Use it in any app**.

While dictating, Return finishes, `⌘Return` finishes and sends, and Esc cancels and puts your draft back exactly as it was. Dictation replaces any selected text and goes in at the caret, so you can type part of a prompt, insert a file, then speak the rest. `⌘Z` removes a whole dictation in one step.

To speak a command, start an empty prompt with "slash" and its name: "slash by the way, why is the build slow" becomes `/btw why is the build slow?`, and "slash compact" becomes `/compact`. Nothing runs until you press Return (`⌘Return` finishes and runs it in one go). If you meant the words themselves, `⌘Z` brings them back.

Unless you [choose AssemblyAI](#transcribing-with-assemblyai), speech is transcribed on your Mac, and audio isn't saved unless you [keep your dictations](#keeping-your-dictations). Pcode then tidies each dictation, also on your Mac. A word that isn't in the dictionary is swapped for the closest name on your list, so "Gosti" becomes "Ghostty"; real words are left alone. With Apple Intelligence on, it also corrects words that came out misspelled ("gidelines" becomes "guidelines"), turns spoken symbols like "dash n zero" into `-n0`, and drops filler words and repeated phrases. It won't add words you didn't say or change numbers, questions or negations.

Dictation also learns from your fixes. When you correct a word in text you just dictated, a small prompt above the composer offers to remember it: **Always write "chezmoi" for "Shezmoi"?** Click **Remember** and every later dictation gets it right; ignore it and nothing changes. If the misheard words are ordinary ones ("get up" for "GitHub"), the fix is applied only when the sentence calls for it, which needs Apple Intelligence. A name you fix also joins your **Custom terms**, so Pcode can catch other ways of mishearing it. Learned corrections are listed in **Settings → Speech**, where you can forget any of them.

To add names ahead of time, open **Settings → Speech** and add them under **Custom terms**, spelled the way you want them. A list of common developer terms is included unless you turn it off. You can also turn dictation or cleanup off there, and rebind the shortcut under **Settings → Keyboard Shortcuts**.

### Transcribing with AssemblyAI

Apple's recogniser is free and private, but it often stumbles on developer terms. On a Mac, iPhone or iPad you can use [AssemblyAI's Dictation API](https://www.assemblyai.com/products/dictation-api) instead, with your own account:

1. On a Mac, open **Settings → Speech**. On iPhone, tap **•••** above the session list, then **Dictation**. Each device has its own settings and needs the key once.
2. Set **Transcribe with** to **AssemblyAI**.
3. Paste an API key from your AssemblyAI dashboard and choose **Save**. Pcode checks that it works, then keeps it in the device's Keychain.

Dictation works the same way otherwise. AssemblyAI gets up to 100 names so it can spell them: on a Mac your custom terms, then learned ones, then the built-in list; on iPhone the built-in list. It does the tidying itself too: it drops filler words and repeats, and follows corrections like "Thursday, no, Friday". Turn off **Fix names and filler words** to get your exact words.

Three things to know:

- **Your voice leaves your device** while you dictate. AssemblyAI can use it to train its models unless you opt out under [Data Controls](https://www.assemblyai.com/docs/data-controls), which needs a paid plan.
- **AssemblyAI bills you** for each dictation ([pricing](https://www.assemblyai.com/pricing/)). The text you see while talking costs extra; turn off **Show text while you talk** to see it only when you stop.
- **You need a connection.** Without one, dictation stops and says so. If it drops while you talk, Pcode uploads the whole recording when you stop. If that fails too, you keep whatever live text had arrived, and `⌘Return` leaves it in the composer for you to check instead of sending it. On iPhone, text from a dictation that was interrupted, by a call or by leaving the app, also waits for you to check it.

A dictation with AssemblyAI stops after 5 minutes and keeps the text, so a microphone left on doesn't run up a bill. Change that with **Longest dictation**, from 1 to 20 minutes. Apple's has no limit.

### Keeping your dictations

If dictation keeps getting something wrong, you can save what happened and look back at it. Turn on **Settings → Speech → Keep my dictations** (it's off by default). From then on each dictation is saved with its recording, what was heard, what cleanup suggested, what was kept, and the message you sent after your own edits. Dictations you cancel aren't saved.

The files stay on your Mac in `~/.local/state/pcode/dictation`, readable only by you and left out of Time Machine backups: a `.wav` you can play, and a `.json` with the text. Pcode never sends these files anywhere. Each one is deleted after 90 days, or sooner once they pass 1 GB in total. The same settings section shows how much is saved, opens the folder, and has **Delete All**. Turning the setting off stops saving but keeps what's there until it expires or you delete it.

### Dictating with the Gemini app

If you have Google's [Gemini app for Mac](https://support.google.com/gemini/answer/17011627), its **Speak to Window** feature types at the cursor in other apps, including Pcode's composer. It's worth trying if you already pay for a Gemini plan or find Apple's recogniser gets your words wrong: hold `Fn`, talk, and let go. There's nothing to set up in Pcode.

- Your speech goes to Google, along with context from the window you're in. Pcode's own dictation stays on your Mac.
- Pcode's custom terms and learned corrections don't apply to it.
- Leave Pcode's **Hold to talk** key on something other than Fn, so the two don't both start.

## Drafts, images, status strip, and editing modes

Unsent drafts autosave under `~/.local/state/pcode/drafts/`, shared with the terminal `pcode` CLI, so recent drafts appear in `↑` history across both app panes and terminal sessions. Forking a session while its turn is still running pre-populates the fork's composer with that turn's prompt so you can tweak it, switch models, and send.

Press `⌥⇧⌘4` in any app to [take a screenshot straight into the open session](shortcuts.md#global-shortcuts). You can also paste screenshots with `⌘V` (use `/paste-image` if the clipboard holds both text and an image) or drop files and macOS floating screenshot thumbnails directly onto the composer. Pcode copies transient screenshot thumbnails into `~/.local/state/pcode/pastes/` before they disappear, scales oversized images down automatically, and attaches up to 10 images per prompt (see [images in a prompt](../commands.md#images-in-a-prompt)).

Want the screenshot in a new conversation instead? Press `⌘N` while the hint is beside the thumbnail. Only the latest screenshot moves to a new session in this project. The rest of the draft stays put. Once you edit the draft, `⌘N` works as usual. You can still click **Move to new session** beside a picture, including one you pasted or dropped. Neither action sends a message.

Each image shows as a thumbnail above the editor and as a small icon where you put it in the text. With several, the icons and thumbnails are numbered, so you can tell which is which in "make 1 look like 2". Click a thumbnail to enlarge it, or its **×** to take it out. The sent message shows the pictures below its text, and names one in the text only when it is part of a sentence.

Above the composer, the status strip surfaces live state without shifting the transcript: the turn's time in the **Stop** button, a clickable **Jobs** pill that jumps straight to running or failed background jobs in [Activity](activity.md), and the **`Plan n/m`** progress checklist (`⇧⌘K`). [MCP servers](../mcp.md) and the **Thinking** switch are in the title bar's **ⓘ** card (`⌃⌘I`); in Peek they stay above the composer. Repository trust prompts and turn-recovery actions (such as **Sign in & Continue** on expired logins) appear inline right above the strip; pending approvals appear here in Activity and under **Needs you** in Results.

For all composer keys (`Shift+Return` newlines, completion navigation, `Ctrl` shortcuts), see [keyboard shortcuts](shortcuts.md). To enable Vi editing and leader bindings in the native composer, see [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp).
