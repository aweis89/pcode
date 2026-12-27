"""Sessions made in other coding agents: Claude Code, Antigravity, Grok Build and Codex.

pcode copies one when the user picks it, and never writes to the original.

- `turns` holds a conversation in no tool's own format, and turns it into model
  messages and transcript rows.
- `readers` lists and reads each tool's saved sessions.
- `store` copies turns into a pcode session, at import and when catching up.
- `cli` is `pcode import`, which Pcode.app also runs.

A copy remembers where it stopped (`SessionInfo.outside`), so turns added to the
original later can be brought over: appended if the pcode session has not moved
on, else as a branch in /tree.
"""
