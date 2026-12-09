# Keybindings

Use `/bind` to put any slash command, extension command, or built-in `@action` on a prompt shortcut key:

```text
/bind T /show-thinking off
/bind r /reflect
/bind e @copy
```

With the default `ctrl` prefix, **Ctrl+E** now copies your draft (or opens `/copy` to choose a response when the draft is empty). Adding a binding leaves existing keys alone; run `/unbind y` to remove the original.

Bindings apply only to the main prompt. They do not change [popup keys](commands.md#popup-keys), search fields, or ordinary editor motions.

## Sending and newlines

| Key | Action |
| --- | --- |
| Enter | Send using the selected send mode, or accept a selected completion |
| Shift+Enter | Insert a newline |
| Ctrl+Enter | Interrupt the current turn and send the draft; send normally when idle |
| Ctrl+J | Insert a newline (portable fallback) |
| ↓ | Insert a newline when on the last line with nothing to complete or recall |
| Alt+Enter | Insert a newline (Emacs mode only) |

Ctrl+Enter overrides the active send mode for that send only (no effect on an empty draft).

Shift+Enter and Ctrl+Enter need a terminal that reports modified Enter keys distinctly. pcode requests Kitty's keyboard protocol outside tmux and `modifyOtherKeys` inside tmux while editing, restoring the previous mode afterward. If Shift+Enter still submits, use Ctrl+J (or map Shift+Enter to send LF / `\x0a` in your terminal) and check [Newlines in tmux](terminal.md#newlines-in-tmux) if you use tmux.

## Prefixes and action menus

The default `key_prefix` is **`ctrl`**: hold Ctrl while pressing the action key (**Ctrl+L** for models, **Ctrl+Y** to copy). There is no global leader by default. **Ctrl+/** opens contextual help, and shortcuts listed there work immediately while it is open (in Emacs mode, Ctrl+/ replaces Ctrl+_ undo; Ctrl+X Ctrl+U still undoes).

To use a global leader instead, set `key_prefix` and restart:

```sh
pcode config set key_prefix ctrl+b           # Ctrl+B, then key
pcode config set key_prefix ctrl+p           # Ctrl+P, then key
pcode config set key_prefix "ctrl+x ctrl+p"  # multi-key leader sequence
pcode config set key_prefix ctrl             # direct Ctrl chords (default)
pcode config unset key_prefix                # restore default
```

With a leader configured, press and release it to open the action menu (including custom bindings), then press the plain action key; **Esc** dismisses it without touching your draft. The leader works regardless of focus, including inside popup search lines.

A leader takes over its old editor key (for example, `ctrl+b` replaces backward-character; if tmux also uses Ctrl+B, pass it through or pick another leader such as `ctrl+space`, `ctrl+]`, `ctrl+\`, or `f2`). Valid leader keys are `ctrl+`<letter>, `ctrl+space`, `ctrl+]`, `ctrl+\`, `ctrl+^`, and `f1`–`f24`. Terminal-reserved chords (`ctrl+c`, `ctrl+d`, `ctrl+h`, `ctrl+i`, `ctrl+j`, `ctrl+m`, `ctrl+[`, `ctrl+_`) are refused.

In direct `ctrl` mode, only terminal-safe Ctrl chords work; bindings never override reserved keys like Ctrl+C, Ctrl+J, or Enter. Keys without a direct Ctrl chord (uppercase letters, digits, punctuation, or reserved letters like `c`) require a global leader or an enabled vi leader.

## Managing bindings

| Command | Effect |
| --- | --- |
| `/bind` or `/bind list` | List effective prompt bindings (defaults, custom, disabled) |
| `/bind KEY` | Show the binding for one key |
| `/bind KEY /command args` | Bind a slash or extension command and its arguments |
| `/bind KEY @action` | Bind a named built-in action |
| `/unbind KEY` | Disable a key, including a default binding |
| `/bind reset KEY` | Restore one key's default, or remove an added key |
| `/bind reset` | Restore every default binding |
| `/bind actions` | List available `@action` targets |

`KEY` is one printable, non-whitespace character (not a chord name like `ctrl+c`). Uppercase and lowercase keys are distinct behind a leader.

Arguments to `/command args` are saved verbatim, and pressing the key runs the target directly without inserting text into the editor or altering your draft. Unknown commands and invalid declared choices are rejected when saving; free-form commands validate when run. If a bound extension command is later unloaded, pressing its key reports an error without touching your draft.

## Default actions

Hold Ctrl with each key by default, or press your global or vi leader first.

| Key | Named target | Action |
| --- | --- | --- |
| `s` | `@send-mode` | Cycle the send mode for the next send |
| `l` | `@model` | Open the model picker |
| `n` | `@effort-up` | Increase reasoning effort |
| `p` | `@effort-down` | Decrease reasoning effort |
| `o` | `@tasks` | Show or hide the activity panel |
| `t` | `@thinking` | Choose thinking visibility |
| `g` | `@commands` | Cycle command output: off, activity panel, scrollback |
| `^` | `@previous-session` | Switch to the previous session (`/attach -`) |
| `y` | `@copy` | Copy the draft, or open `/copy` to choose a response when the draft is empty |
| `q` | `@side-threads` | Open or toggle the [`/btw` viewer](side-questions.md#the-popup) (or [drawer](side-questions.md#threads-in-a-drawer)) |
| `\` | `@next-side-thread` | Cycle to the next [`/btw`](side-questions.md#threads-in-a-drawer) thread in the drawer |

Three more defaults run slash commands directly (disable with `/unbind KEY`, restore with `/bind reset KEY`):

| Key | Command | Action |
| --- | --- | --- |
| `v` | `/paste-image` | Paste an image from the clipboard into the prompt |
| `z` | `/show-edits` | Show or hide edit diffs in scrollback |
| `]` | `/group-tools` | Fold or expand runs of tool calls |

With vi editing, Ctrl+V is also quoted insert and visual-block selection; run `/unbind v` to get those back. If your terminal intercepts Ctrl+V to paste text, bind `/paste-image` to another key.

`@copy` differs from binding `/copy`: `@copy` copies the draft when one is present and runs `/copy` when the editor is empty, whereas `/copy` always copies from conversation responses. Likewise, `@thinking` opens the visibility selector, while `/show-thinking off` sets a specific mode.

## Optional vi editing

The prompt uses Emacs-style editing by default. Enable vi editing for the next launch:

```sh
pcode config set editing_mode vi
```

The editor starts in insert mode; Escape enters normal mode, `i`/`a` resume inserting, and `o`/`O` open lines below/above. Enter still submits (or accepts a completion), and Ctrl+J inserts a newline. Because Escape switches modes, Escape then Enter submits rather than inserting a newline (making Alt+Enter Emacs-only). Vi mode waits 100 ms for terminal escape sequences to complete so Escape feels instant.

In normal mode, `j` and `k` move by wrapped screen row (`gj`/`gk`), stepping into history at the top or bottom of the prompt; operators like `dj` still act on whole lines. Set `pcode config set vi_wrapped_rows off` for line-at-a-time `j`/`k`. Restore Emacs editing with `pcode config unset editing_mode` and restart.

### Leave insert mode with jj

```sh
pcode config set vi_escape_sequence jj
```

Restart after setting it. Works in the main prompt's insert mode (not popup search fields) for any printable sequence without spaces (`jj`, `jk`, etc.); Escape still works. Type the sequence within a second (a non-matching key inserts the pending text immediately, and bracketed paste always inserts literally). Restore Escape-only with `pcode config unset vi_escape_sequence`.

### Use Space as the vi leader

Add a leader that works in the main prompt's vi normal mode:

```sh
pcode config set vi_key_prefix '<space>'
```

Inside pcode, use `/config set vi_key_prefix <space>` (the shell command needs quotes). A single printable character like `,` or `\` also works; default is `off`. Restart to apply.

In normal mode, press Space to open the action list, then press an action key: Space `l` opens the model picker, and after `/bind c @copy`, Space `c` copies your draft or opens `/copy`. The vi leader shares its mappings with the global prefix, which stays active. Escape, Ctrl+C, or pressing the leader again dismisses the menu. The vi leader is inactive in insert, replace, visual, and operator-pending modes, and in popup search fields. Disable with `pcode config unset vi_key_prefix`.

### Vi editing in Pcode.app

Pcode.app's native composer follows `editing_mode`, `vi_escape_sequence`, `vi_wrapped_rows`, and `vi_key_prefix`, editable in **Settings > Advanced** (where changes apply to open composers immediately; `pcode config` changes apply to panes opened afterward). The composer starts in insert mode, returns to it after each send, and shows a block caret in normal mode.

Normal and visual mode support counts, standard motions (`h j k l w b e W B E 0 ^ $ gg G f F t T ; ,`), `d`/`c`/`y` operators with text objects (`iw aw i" a' i( a{ i[ i<` etc.), `dd cc yy D C Y x X s S p P r ~ J u`, Ctrl+R, `v`/`V`, and mouse selections. Enter sends, and Escape in normal mode closes the `/btw` drawer.

Leader presses read `bindings.json` live, so `/bind` changes work in Pcode.app too. Slash-command targets run without touching your draft, and most `@action` targets map to their app equivalents (`@thinking` and `@commands` are terminal-only).

## Storage and when changes apply

Bindings are user-wide and saved in `bindings.json` inside your config directory (`$PCODE_CONFIG_DIR`, `$XDG_CONFIG_HOME/pcode`, or `~/.config/pcode`). Project `.pcode/preferences.json` files cannot define them.

`/bind` and `/unbind` apply immediately in the current terminal (other running terminals read the file on next start or on their own `/bind` edit). Changes to `key_prefix`, `editing_mode`, `vi_escape_sequence`, and `vi_key_prefix` require restarting the prompt. See [Configuration](configuration.md#keybindings).
