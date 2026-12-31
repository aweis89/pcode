# Prompts for judging visuals

Do models answer with the right kind of visual, and is it drawn well? Run these when
`_FORMAT_INSTRUCTIONS` in `src/pcode/agent.py` changes, or a new main model comes out:

```sh
make visual-prompts                                  # every prompt on the three main models
make visual-prompts ARGS='--only cards --model claude:claude-opus-5-6'
```

It uses your own logins and quota: 54 short sessions, about 8 minutes. Each runs in a fresh copy
of a small sample project (`shop`, `mobile`, `sales`) or an empty one, without your settings,
skills, extensions or memories, so the result doesn't depend on who runs it or what they work on.
Two things are still shared: `/tmp`, where a model may come across mockups from an earlier run,
and the Antigravity app's own folder, `~/.gemini`.

[prompts.json](prompts.json) has the prompts, from backend, infrastructure, data, web and mobile
work, and the visuals that would be right for each. An empty `wanted` means the answer should
have none: a needless picture is a mistake too. Add a prompt when people report an answer that
should have had a visual, or had one it didn't need.

The script checks only the kind, that the terminal's parsers can read each block, and that
compared files are there. It doesn't read Mermaid. Look at the answers in Pcode.app, in a dark
and a light theme, for the rest: cut off or tiny text, marks in the wrong place, empty pictures.
For `cards`, also move the sliders, send the settings back and ask for them to be applied.

This can't say whether people find the visuals useful. Only they can, in
[the feedback discussion](https://github.com/aweis89/pcode/discussions/4) and issues.

## December 30, 2026

One run of each prompt, so a difference of one or two means little.

| Model | Right |
| --- | --- |
| `claude-opus-5-6` | 18 of 18 |
| `gpt-6.3-astra` | 18 of 18 |
| `gemini-4-neon` | 15 of 18 |

Neon drew a diagram for `queues` and a chart for `best-month`, which each need only a sentence or
two, and never closed the block of its `retries` diagram, which leaves it as code. An earlier run
the same day, less well separated from the user's own setup, gave 18, 18 and 17: `queues` again.

The answers of that earlier run, drawn in the app, showed three faults in the app itself,
since fixed:

- A mark between two times (`mark: 10:50` on hourly data) had no line, only its name beside the
  heading.
- Two phone-sized pages were stacked and tiny, with room to stand side by side.
- The small pictures under three compared pages stayed empty.
