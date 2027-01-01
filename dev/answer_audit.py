"""Replay every saved session and check that the phone shows all its turns said.

    uv run --no-sync python dev/answer_audit.py

Run it after changing what a turn keeps in view or mutes. It reads `~/.local/state/pcode`
and changes nothing there. What the model wrote is never folded away, so the first number
must stay 0. The rest is for judging the muting rule: what it dims, and how much of it is
longer than the answer it makes way for.
"""

from __future__ import annotations

from pathlib import Path

from pcode.host import observer_history
from pcode.mobile_transcript import Transcript
from pcode.sessions import SessionError, SessionJournal

SESSIONS = Path.home() / ".local/state/pcode/sessions"


def size(text: str) -> int:
    return len(text.encode(errors="replace"))


def main() -> None:
    sessions = missing = answers = muted = 0
    longer = []
    for path in sorted(SESSIONS.glob("*/transcript.jsonl")):
        try:
            records = observer_history(SessionJournal.read(path.parent))
        except OSError, SessionError:
            continue
        sessions += 1
        transcript = Transcript()
        transcript.load(records)
        rows = [row for row in transcript.rows if row["kind"] in ("prompt", "answer")]
        shown = {row["text"] for row in rows}
        said = [r["markdown"] for r in records if r.get("kind") == "Message" and not r.get("side")]
        missing += sum(1 for text in said if text.strip() and text not in shown)
        for index, row in enumerate(rows):
            if row["kind"] == "prompt":
                continue
            answers += 1
            if not row.get("muted"):
                continue
            muted += 1
            last = next((later for later in rows[index + 1 :] if later.get("final")), None)
            if last is not None and size(row["text"]) > max(200, 2 * size(last["text"])):
                longer.append((path.parent.name[:8], row["text"], last["text"]))
    print(f"{sessions} sessions, {answers} messages")
    print(f"{missing} missing, {muted} muted, {len(longer)} of them over twice the next answer:")
    for identity, text, last in longer:
        print(f"{identity}  {' '.join(text.split())[:100]}\n{'':10}{' '.join(last.split())[:100]}")


if __name__ == "__main__":
    main()
