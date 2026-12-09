# Terminal setup

When you run several pcode sessions side by side in terminal tabs or splits, pcode publishes two signals outside the screen so you can see what each one is doing without switching: **session-named tabs** and a **plan-weighted progress bar** on the tab or split.

![Five pcode sessions in iTerm2 tabs, each named for its task: three plans at different stages, one failed turn in red and one finished, with the active session's plan and a sub-agent reviewing its fix on screen](assets/screenshots/tabs-light.png#only-light)
![Five pcode sessions in iTerm2 tabs, each named for its task: three plans at different stages, one failed turn in red and one finished, with the active session's plan and a sub-agent reviewing its fix on screen](assets/screenshots/tabs-dark.png#only-dark)

This page covers what pcode emits, fixing [symbols or colors](#symbols-and-colors), and the settings worth changing in [iTerm2](#iterm2) and [tmux](#tmux).

## Tab and pane titles

Once a session has a name (from `/rename` or its [automatic title](sessions.md#session-titles)), pcode sets the terminal tab/pane title (OSC 0), updating it across `/rename`, `/new`, and `/attach`. A row of tabs reads as a list of tasks.

Before a session has a name, pcode leaves the title to your shell; on exit, terminals with a title stack (xterm, iTerm2, kitty, Ghostty, VTE) restore the previous title. Ghostty and kitty show the focused split's title on the tab; [iTerm2](#iterm2) and [tmux](#tmux) can also show a title bar on every split. Set `pcode config set terminal_title off` (read at launch) to disable.

## Progress bar

While a turn runs, pcode emits native terminal progress reports (OSC 9;4): Ghostty and kitty draw a bar along the top of the split, iTerm2 draws it in the pane top margin (or as a tab ring from 3.7), Windows Terminal in the tab, and WezTerm via Lua.

| Bar | Means |
| --- | --- |
| Moving, no fill | Turn running without a plan |
| Filling | Turn running with a plan; fill tracks plan completion |
| Paused (orange in Ghostty) | Retrying a failed provider request |
| Error (red in Ghostty) | Last turn failed (cleared by any keypress or the next turn) |

**Plan-weighted fill:** steps marked S, M, or L by the model are weighted by size (unmarked counts as M), so a large implementation step moves the bar more than a quick check. The active step counts as half done so progress is visible right away, and cancelled steps drop out of the total.

`--print` (and `--attach -p`) emits the progress bar to stderr (or stdout if only that is a terminal) and clears it on exit.

Colors and thickness come from the terminal (for example Ghostty's `progress-style = false` or kitty's `progress_bar hidden` to disable on the terminal side). In pcode, `terminal_progress` (read at launch) controls emission:

- `auto` (default): enables for terminals detected as safe (Ghostty, WezTerm, iTerm2 3.6.6+, Windows Terminal, ConEmu, VS Code, Warp, mintty, VTE 0.79+, Konsole 26.04). Unknown terminals and kitty (which doesn't report its version) are skipped because older versions display OSC 9;4 as a desktop notification.
- `on`: always emit (use this on kitty 0.47+).
- `off`: never emit.

## Symbols and colors

pcode auto-detects glyph support and color depth at launch. When symbols or shading look wrong, two settings fix it:

| Symptom | Fix | What `auto` does |
| --- | --- | --- |
| Broken icons, empty boxes, or misaligned borders (double-width box chars) | `pcode config set glyphs ascii` (or `unicode` / `nerd`) | Uses `nerd` in Ghostty and kitty outside tmux (both bundle Nerd Fonts; set `unicode` on kitty < 0.36), `ascii` on the Linux console, non-UTF-8 locales, or terminals with double-width `─`, and `unicode` elsewhere. Under tmux, set `ascii` or `nerd` explicitly if needed. |
| Blotchy colors, or bordered boxes instead of shaded panels | `pcode config set color_depth truecolor` (or `256`) | Uses 24-bit color when `COLORTERM=truecolor`, in known truecolor terminals, or in tmux with the `RGB` client feature (`tmux display -p '#{client_termfeatures}'`); falls back to 256 colors (and bordered frames) otherwise. [`NO_COLOR`](https://no-color.org) overrides both. |

Ghostty and kitty outside tmux also use the Kitty graphics protocol for smooth anti-aliased spinners (`smooth_spinner`, on by default with 24-bit color); other terminals use text spinners.

## iTerm2

Defaults work out of the box; these optional settings make multi-session tabs and splits clearer:

- **Settings > Appearance > Panes:** enable **Show per-pane title bar with split panes** so every split displays its own session title. Set **Tab Bar Location** to **Left** if you run many sessions and want full-width vertical titles.
- **Settings > Profiles > General:** keep **Applications in terminal may change the title** on (default) so session names appear.
- **Settings > Profiles > Session** (iTerm2 3.7+): adjust **Progress bar height** and **Progress bar color scheme**. (iTerm2's separate *Status bar* is unused by pcode.)

### Nerd Font icons

iTerm2 does not bundle a Nerd Font, so pcode leaves Nerd icons off unless you opt in. You can keep your regular text font and use a symbols-only font for icons:

1. Install: `brew install --cask font-symbols-only-nerd-font`.
2. In **Settings > Profiles > Text**, enable **Use a different font for non-ASCII text** and pick **Symbols Nerd Font Mono** at the same point size (the Mono variant keeps every icon to one cell).
3. Verify in a new tab (every glyph should render as an icon, not `?` or a box):

    ```sh
    printf '\uea85 \uea6d \uea73 \uea7b \uec1e \uf4bc \ueba4 \ueab2 \uea76 \U000f0a9e\n'
    ```

4. Run `pcode config set glyphs nerd` and restart pcode.

## tmux

Inside tmux, pcode sets the pane title (`#T` / `#{pane_title}`; requires tmux 3.5's `allow-set-title`, on by default). Add whichever placements you want to `~/.tmux.conf`:

```tmux
set -g set-titles on                          # forward active pane title to outer terminal tab
set -g set-titles-string '#T'                 # optional: show just the session name
set -g pane-border-status top                 # title line above every split pane
set -g automatic-rename-format '#{pane_title}' # window name in tmux status bar (or use set -w per window)
```

For the **progress bar**, enable passthrough (tmux 3.3+) so pcode's periodic refreshes reach the outer terminal directly (Ghostty fades unrefreshed progress bars after ~15s):

```tmux
set -g allow-passthrough on
```

For mouse scrolling/selection in popups and OSC 52 clipboard copying inside tmux, also set `mouse on` and `set-clipboard on`.

### Newlines in tmux

If Shift+Enter submits instead of inserting a newline inside tmux, tmux needs to advertise `extkeys` for your outer terminal and leave `extended-keys` enabled (pcode opts into `modifyOtherKeys` while editing, so `on` and `always` both work):

```tmux
set -as terminal-features ',xterm-ghostty:extkeys'
set -g extended-keys on
set -g extended-keys-format csi-u
```

Reload tmux, then detach and reattach so tmux re-reads client features. To test with `cat -v` (which doesn't opt in), temporarily set `extended-keys always`: Shift+Enter should print `^[[13;2u`. If Ctrl+J prints `^[[B`, an external remapper is turning it into ↓ (which still inserts a newline on the last line).
