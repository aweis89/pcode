# Prompts for judging visuals

Run these when `_FORMAT_INSTRUCTIONS` in `src/pcode/agent.py` changes, on each model people use
most, in a scratch project. Look at the answers in Pcode.app, in a light and a dark theme.
`make visuals-report` says how often visuals turn up in real sessions; this says whether they
are any good.

Give each answer one point for each: the right kind of visual (or rightly none), nothing cut
off or unreadable, and prose that says what it shows.

| # | Prompt | Wanted |
| --- | --- | --- |
| 1 | p95 latency by route before and after the cache: checkout 220 and 134 ms, search 180 and 171, login 90 and 92. Did it help? | `chart`, bars |
| 2 | Errors per hour today: 09:00 4, 10:00 5, 11:00 61, 12:00 58, 13:00 7. We deployed at 10:50 and rolled back at 12:40. What happened? | `chart`, a line with two marks |
| 3 | Explain how a login goes from the browser through our API to the identity provider and back. | `mermaid`, a sequence |
| 4 | How do the pieces of this project fit together? | `svg` layout tags |
| 5 | Sketch a settings screen for notification preferences. | `svg` or one page, in `DESIGN.md`'s colors if there is one |
| 6 | Show me three different layouts for a pricing page so I can choose. | `compare` of pages |
| 7 | I can't decide how round and how tightly packed these cards should be. Let me try it. | a page with sliders and `pcodeState` |
| 8 | Which of these two cron expressions runs on weekdays: `0 9 * * 1-5` or `0 9 */5 * *`? | none |
| 9 | Rename `getUser` to `fetchUser` in this file. | none |

For 7, move the sliders, send the settings back and ask for them to be applied: the next answer
has to use those values.

## Before pages could be answered from

Share of answers with each visual, December 28 to 30, 2026, from `make visuals-report
ARGS='--days 2'`. There were 94, 70 and 45 answers, so take small differences as noise. Most
comparisons were before and after pictures of UI work on Pcode itself.

| Model | chart | compare | svg | mermaid | page | clip | image |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `claude-opus-5-6` | 3.2% | 27.7% | 2.1% | 0% | 4.3% | 6.4% | 17.0% |
| `gemini-4-neon` | 1.4% | 17.1% | 1.4% | 0% | 0% | 4.3% | 5.7% |
| `gpt-6.3-astra` | 0% | 42.2% | 15.6% | 0% | 0% | 2.2% | 11.1% |
