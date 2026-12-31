# Context, limits and caching

## Where the fixed prompt goes

`/status` breaks down the **prompt overhead**: the instructions and tool schemas sent with every request before conversation history begins.

```text
Prompt overhead           ~7.4k tokens · 3% of 200k · estimated
  Instructions            ~4.3k
    ~/AGENTS.md           ~2.8k · instructions
    AGENTS.md             ~675 · instructions
    Coding guidance       ~228
    Planning tool         ~162
    Assistant config      ~105 · paths only · 1 skill
    File tools            ~102
    Sub-agents            ~90
    Web research          ~74
    Tool output limits    ~60
    Terminal instructions ~15
  Tool schemas            ~3.2k · 16 tools
    Largest               write_plan 625 · grep 314 · edit_file 310 · shell 259
```

Each instruction file gets its own line so oversized `AGENTS.md` files stand out immediately. Skills cost only their path in `Assistant config` until invoked; see [Skills as slash commands](workspace.md#skills-as-slash-commands). Counts are character-based estimates (~4 chars/token) reflecting the last request sent.

**First retained input** shows the input token count reported for the first response still in context, including messages and cached tokens. In a fresh session with a short question this gives a better sense of startup cost. After compaction this is still the original request's size, including messages that may have been removed. For multi-step turns that report context fill, **First retained context** shows that fill instead of cumulative billing. Neither figure is part of the fixed overhead estimate.

## Context compaction

Compaction replaces older conversation history with a structured summary (goals, decisions, current state, file paths, verification results, next steps) while keeping recent messages verbatim (~20k tokens, scaled down for smaller windows).

Two things sit beside the summary, so they never depend on how well it was written:

- **Your own messages**, word for word, up to about 8k tokens: the first one and then the newest. Very long pastes are shortened. A limit you set early ("never touch this file") survives any number of compactions.
- **A short note of facts**: files changed with the file tools, open plan steps, running shell jobs and workers, and how to search this session for anything the summary left out.

```text
/compact
/compact Preserve auth debugging findings, exact file paths, and failing tests
/autocompact on | off | 200k | auto
```

- Manual (`/compact`): runs while idle using the current model (Ctrl+C cancels). Adds a `/tree` checkpoint on the current branch without deleting or redacting saved history; earlier tool output stays reachable via session recall and spill handles.
- Automatic (`autocompact`): on by default; triggers before any request at 400k tokens, or near 90% of the context window when that is less (saving a checkpoint first). Set your own cap with `/autocompact 200k` (minimum 50k; works mid-turn), higher than 400k if you want to use more of a large window; `/autocompact auto` goes back to the default. The command also saves your choice for new sessions; in Pcode.app, the [context pill](app/composer.md#context-limit) can set a limit for one session only. Long-running workers compact the same way.
- Before a switch to a smaller backup: when your plan has 10% or less left and the next model in your [fallback chain or Rate-Limit Backups](providers.md#fallback-chains-sub-agents-and-advisor) has a smaller window, pcode compacts early, at the size that backup would. The current model writes the summary while it can still read the whole conversation, instead of the backup having to cut it down to fit. Running turns do it before their next request, and idle open sessions within a minute or so. This needs a plan whose usage pcode can read (Claude Code, Codex, Antigravity or Grok Build, default account); `antigravity:` and `grok:` sessions keep their own context, so they are left alone, as are workers. `/autocompact off` turns it off.
- After a refusal: if the provider refuses a request as too long, pcode compacts and sends it again instead of failing the turn (unless `/autocompact off`).
- Cached summaries (`autocompact_in_context`): on by default. When the prompt cache is still warm (the last response arrived within about 5 minutes, or 30 on OpenAI, Codex and Google Cloud), automatic compaction asks the conversation's own model for the summary with the same instructions and tools, so the provider reads the history from its cache and only the request for a summary and the summary itself are new tokens. `claude:` models do this by forking the Claude Code session. The summary can include a few quoted excerpts. If the cache is cold, there is no Claude Code session to fork, or the attempt fails, it falls back to the separate summary above. `/compact` always uses the separate summary, and `antigravity:` and `grok:` models compact their own context either way.
- On the model's request (`compact_tool`): on by default. The model has a `compact_context` tool, so it can compact when it finishes a phase of work, such as exploring the code, and say what the summary must keep, instead of being interrupted wherever the limit falls. Small contexts are refused (under 100k tokens, or half the automatic limit if that is lower), as are more than 5 requests in one turn, and `/autocompact off` refuses them all. `pcode config set compact_tool off` removes the tool from the next launch. `antigravity:` and `grok:` models, workers and side questions don't use it.
- Codex Astra: Pcode uses the maximum window Codex advertises for your account. Automatic compaction still defaults to 400k. To keep more history, raise the limit in the context pill or run `/autocompact 700k` on a model with an 872k window.
- Custom windows: if a deployment isn't in the model catalog, pass `PCODE_CONTEXT_WINDOW=128000` (applies to both the footer and automatic compaction). See [Context settings](configuration.md#context).

## Images

Images enter the conversation via [`read_file`](tools.md#images) or [prompts naming an image file](commands.md#images-in-a-prompt). Vision support comes from provider metadata or the model catalog (`claude:` and `grok:` models always count as vision-capable). Set `PCODE_IMAGE_INPUT=on` to send images to a model listed as text only, or `off` to never send them.

- Models without vision receive a placeholder note instead of failing, and pasting an image warns you before you send; switching to a vision model with `/model` sends the image on the next request.
- When nothing says whether a model takes images, pcode sends them and says support is unknown.
- If the provider rejects an image, pcode sends the request again without it, tells you, and leaves it out of later requests to that model.
- Each request carries at most **20 images and 12 MB total**. Past that, the oldest images drop out in batches of 10 (leaving notes telling the model to re-read if needed) so the prompt cache only shifts every 10 new images rather than every turn.

## Tool output limits

Large tool results (default `10,000` characters or more) are reduced **once before entering model history**, for all tools across the main agent and workers:

- `spill` (default): saves raw output to `~/.local/state/pcode/tool-results` (owner-only, written even with `--no-save`, kept indefinitely unless `tool_output_retention_hours` is set) and gives the model a handle plus a `1,000`-character head/tail preview. The model reads slices back with `read_tool_result` (line or byte range) or searches them with `grep_tool_result`.
- Command output: `shell` and the job tools show as much of the start and end as fits under the threshold rather than the short preview, unless you set `tool_output_preview_chars` yourself.
- `read_file` returns as many whole lines as fit under the threshold (at most `50,000` characters) and says which `offset` continues, so reading a long file needs no handle. The window never goes below `4,000` characters, so under a smaller threshold long reads still spill.
- `grep` clustering: a `grep` over the threshold with more than 50 matches returns inline match counts per file instead of spilling a giant list, so the model can narrow its query in one step.
- `truncate` / `off`: lossy inline truncation (`head`, `tail`, or `head_tail`) with no new spill files, or no reduction. Existing spill handles still read back in both modes.

Configure via `tool_output_mode`, `tool_output_threshold`, `tool_output_preview_chars`, `tool_output_max_chars`, `tool_output_strategy`, and `tool_output_retention_hours` (restart to apply); see [Tools and sub-agents](configuration.md#tools-and-sub-agents).

## Prompt cache notices

When a request reuses less than half of a previously cached prefix (>= 1,024 tokens, within the provider's ~5-minute cache window), pcode shows a muted note in the footer until your next prompt (`cache miss 0/166k` or `cache drop 41k/166k`; `sub-agent cache …` for workers) and logs the notice in `transcript.jsonl`.

```text
~/p/pcode@main · steering · claude:claude-opus-5-5 (high) · 92k/1m · cache miss 0/166k · Ctrl+/ Keys
```

Notices are informational (expected after `/compact`, enabling an MCP server/extension, or idle cache expiry). Disable with `pcode config set cache_notices off` (then `/reload` or restart). To inspect request fingerprints when debugging unexpected drops, enable `debug on` and see [Prompt caching](https://github.com/aweis89/pcode/blob/master/dev/prompt-caching.md#reading-a-cache-notice).
