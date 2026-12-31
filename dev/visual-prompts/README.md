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

Set the expectation in [prompts.json](prompts.json) before running. Add a prompt when people
report an answer that should have had a visual, or had one it didn't need.

## Reading results.json

- **Selection** asks whether the answer chose an appropriate kind. `required` needs at least
  one of the listed kinds. `optional` accepts no visual or only the listed kinds. `discouraged`
  expects none. A broken drawing still counts as choosing a drawing.
- **Format** checks each message separately, including one shown before a question. `none`
  means no visual, `valid` means the checks passed, `recovered` means an SVG fence was missing
  but the reader could recover the drawing, and `unreadable` means a block or file failed.
  Recovery is still a formatting error. The script checks fences, the terminal's parsers and
  local files, not Mermaid syntax, working JavaScript or correctness of the data.
- **Editorial review** is manual. For each answer with a visual, fill in two booleans under
  `review` (null means unjudged). `added_value`: does the picture make a relationship,
  trend or choice easier to grasp? `redundant`: would cutting repeated explanation improve
  the answer? Both can be true. A takeaway sentence alone isn't redundancy. Don't combine
  these judgments with syntax or selection into one score.

Look at the answers in Pcode.app in dark and light themes for cut off or tiny text, misplaced
marks and empty pictures. For `cards`, also move the sliders, send the settings back and ask
for them to be applied.

This can't say whether people find the visuals useful. Only they can, in
[the feedback discussion](https://github.com/aweis89/pcode/discussions/4) and issues.

## December 31, 2026: same responses, new rubric

Re-scoring the original 54 responses (excluding retrospective forks), selection matched on
18/18 for Opus and Astra and 17/18 for Neon. This isn't a test of the revised instructions.

- `queues`: optional. Neon's diagram made atomic versus separate writes easy to see, but the
  surrounding explanation repeated much of it. Credit the visual and flag the repetition.
- `best-month`: discouraged. Neon gave the right month and amount; the chart was valid but
  the question didn't call for a trend.
- `retries`: required. Neon chose an SVG but omitted the closing Markdown fence. The reader
  recovers it; report the format separately as `recovered`.

## December 30, 2026: original combined score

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
