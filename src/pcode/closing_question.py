"""Whether a session's last message left the user a question in plain text.

`ask_user` flags its session itself. This is for the ones written into an answer, so that a
session waiting on one isn't put away as done. Pcode.app has the same rules
(`ClosingQuestion.swift`); `tests/data/closing_questions.json` holds both to them.
"""

from __future__ import annotations

import json
import re
from pathlib import Path

# The last message is near the end of a journal, after at most a few small records.
TAIL_BYTES = 256 * 1024
_FENCE = re.compile(r"^\s*```.*?(?:^\s*```|\Z)", re.DOTALL | re.MULTILINE)
_CODE = re.compile(r"`[^`\n]*`")
_LIST_ITEM = re.compile(r"\s*(?:[-*+]|\d+[.)])\s")
# A mark inside a link or a word (`?page=2`) ends nothing.
_QUESTION = re.compile(r"[?？][\"'”’»)\]*_]*(?:\s|$)")


def ends_asking(text: str) -> bool:
    """Whether `text` closes with a question: in its last paragraph, or above the choices
    listed under one."""
    text = _CODE.sub("", _FENCE.sub("", text))
    for paragraph in reversed([part for part in re.split(r"\n\s*\n", text) if part.strip()]):
        if _QUESTION.search(paragraph):
            return True
        if not _LIST_ITEM.match(paragraph):
            return False
    return False


def session_ends_asking(directory: Path) -> bool:
    try:
        with (directory / "transcript.jsonl").open("rb") as file:
            file.seek(0, 2)
            file.seek(max(0, file.tell() - TAIL_BYTES))
            lines = file.read().splitlines()
    except OSError:
        return False
    for line in reversed(lines):
        if b'"Message"' not in line:
            continue
        try:
            record = json.loads(line)
        except ValueError:
            continue  # Cut off by the start of the tail.
        if record.get("kind") == "Message" and not record.get("parent_call_id"):
            return ends_asking(str(record.get("markdown") or ""))
    return False
