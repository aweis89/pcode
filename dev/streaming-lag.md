# How far streamed text falls behind the model

Pcode.app reveals replies smoothly instead of printing tokens as they land, so it is always a
little behind. This is how much, what sets it, and how to measure it again. The user-facing
summary is in [docs/transcript.md](../docs/transcript.md#how-far-behind-the-model-it-can-be-pcodeapp).

## What sets it

- **Ready text shows within 1.0 s of arriving** (`RevealQueue.lagLimit`), if the reader is
  following it. The scroll may use 0.7 s of that (`scrollLagLimit`), because a row is only
  revealed once it is in view. Speeds rise as much as that takes; overdue text shows at once.
- **The limit starts when text can be shown, not when it arrives.** Tables, charts and code
  nested in a list or quote are held until the block is complete, and so is all prose in `rows`.
  Their delay is the time the model takes to write the block, plus up to 1.0 s.
- **At about 110 tokens/s and below, prose in `typed` doesn't reach the limit:** the usual pace
  keeps up. Changes to the limit show only on faster models, on code, or in bursts.

## At current model speeds

These timings are for the Mac. The iPhone uses the same reveal queue and scroll glide
(`AnswerReveal`, `PageGlide`), but measures lines with UIKit and gets its text in batches every 0.1 s.

Live thought bodies use the same open ink sweep as prose in `typed`. The benchmark models
prose, not the timing of thought deltas or their transition into folded rows.

Seconds behind, typical / longest, from `uv run python dev/reveal_lag_bench.py`:

| Tokens/s | Models near it | Streamed prose, `typed` | Same, in 0.25 s bursts | Code, 300 lines | Prose, `rows` |
| --- | --- | --- | --- | --- | --- |
| 60 | GPT-6.3 Astra (60), GPT-6.2 Sol (66), Gemini 4 Argon (64) | 0.3 / 0.4 | 0.3 / 0.6 | 0.5 / 0.8 | 1.9 / 6.4 |
| 80 | Gemini 4 Carbon (80) | 0.3 / 0.4 | 0.3 / 0.6 | 0.5 / 0.7 | 1.5 / 4.9 |
| 110 | Claude Fable 5.2 (109), Gemini 4 Neon (110), Grok 4.7 (99) | 0.3 / 0.6 | 0.3 / 0.9 | 0.9 / 1.0 | 1.3 / 3.6 |
| 128 | Claude Opus 5.6 (128) | 0.5 / 1.0 | 0.4 / 1.0 | 0.9 / 1.0 | 1.2 / 3.1 |
| 170 | Claude Sonnet 5.6 (168), GPT-6 Luna (154) | 0.9 / 1.0 | 0.8 / 1.0 | 0.8 / 1.0 | 1.0 / 2.4 |
| 200 | Gemini 4 Hydrogen (196) | 1.0 / 1.0 | 0.9 / 1.0 | 0.8 / 1.0 | 1.0 / 2.0 |
| 255 | Claude Haiku 5.5 (254), Gemini Helium (256) | 1.0 / 1.0 | 0.9 / 1.0 | 0.8 / 1.0 | 0.9 / 1.6 |
| 330 | Amazon Ergo (333), Muse Ember (325) | 1.0 / 1.0 | 0.9 / 1.0 | 0.8 / 1.0 | 1.0 / 1.3 |
| 800 | Celeris-1 (810) | 1.0 / 1.0 | 0.9 / 1.0 | 1.0 / 1.0 | 0.9 / 1.0 |

Model speeds are Artificial Analysis measurements as republished by
[LLMs Ranked](https://llmsranked.com/best/fastest/) and, for Celeris-1,
[BenchLM](https://benchlm.ai/llm-speed), read on 26 December 2026. They vary by day, provider and
effort: most other trackers had the same models up to about 20% faster or slower that week.

## What the numbers leave out

The script compiles the app's real `RevealQueue` and `SmoothScrollGlide`, but feeds them a
simplified layout: 4 characters a token, 96-character lines, 20 paragraphs of 60 to 1,500
characters. It doesn't include the network, the session host, layout and drawing time, or a slow
main thread, so a real session can be somewhat later. The terminal UI paces itself separately
(`src/pcode/pacing.py`), holds every block until it is complete, and isn't covered.

Rerun it after changing the pacing, and update both tables. The driver mirrors how
`LiveMessage.updateDraft` throttles updates, so change it there too if that changes.
