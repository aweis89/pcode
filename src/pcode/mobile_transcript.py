"""A session's conversation as the iPhone app shows it, for `pcode mobile`."""

from __future__ import annotations

import json
import re
import time
from datetime import datetime

from markdown_it import MarkdownIt

from pcode.tool_display import FILE_TOOLS

# What a tool did, before what it did it to.
_VERBS = {
    "read_file": "Read", "write_file": "Wrote", "edit_file": "Edited", "shell": "Ran",
    "grep": "Searched for", "list_files": "Listed files in", "web_search": "Searched the web for",
    "get_page": "Read", "delegate_task": "Started a worker:", "wait_for_job": "Waited for",
}  # fmt: skip
# What `pcode.prompt_images.Attached.report` notes.
_ATTACHED = re.compile(r"Attached \d+ images?: ")
# As `tool_display.result_detail` says it.
_LINES_READ = re.compile(r"lines (\d+)–(\d+)")  # noqa: RUF001
_PLAN = {"write_plan", "read_plan", "add_task", "remove_task", "update_task_statuses"}


def tool_label(name: str, detail: str, purpose: str = "") -> str:
    """A tool call in words: its stated purpose, else like "Read weather.py"."""
    if purpose:
        return purpose[0].upper() + purpose[1:]
    if name in _PLAN:
        return "Updated the plan"
    detail = " ".join(detail.split())[:200]
    if detail and name in _VERBS:
        return f"{_VERBS[name]} {detail}"
    words = name.replace("_", " ").strip().capitalize() or "Used a tool"
    return f"{words}: {detail}" if detail else words


def _whole_path(fields: dict) -> str:
    """The path a file step is about. Older sessions cut a long one in `detail`."""
    path = fields.get("detail") or ""
    if path.endswith("…"):
        try:
            whole = json.loads(fields.get("arguments") or "")["path"]
        except KeyError, TypeError, ValueError:
            return path
        return whole if isinstance(whole, str) else path
    return path


def _lines_read(fields: dict) -> tuple[int, int] | None:
    """The first and last line a finished `read_file` got, unless it began at the top."""
    _, _, result = fields.get("detail", "").partition(" → ")
    if fields.get("name") != "read_file" or not (found := _LINES_READ.match(result)):
        return None
    first, last = int(found[1]), int(found[2])
    return (first, last) if first > 1 else None


# From this size up (in UTF-8 bytes) a message is worth reading whatever follows it.
_NOTE_LIMIT = 600
_PARSER = MarkdownIt("commonmark").enable("table")


def is_short_prose(text: str) -> bool:
    """Whether ``text`` is small and plain enough to be a note on the way to an answer.

    The Mac app judges alike (`Narration.isNote`); `tests/data/muted_notes.json` holds both.
    """
    return len(text.strip().encode(errors="replace")) < _NOTE_LIMIT and not any(
        token.type in ("fence", "code_block", "table_open") for token in _PARSER.parse(text)
    )


def _timestamp(value: str | None) -> float | None:
    try:
        return datetime.fromisoformat(value or "").timestamp()
    except ValueError:
        return None


class Transcript:
    """A session's conversation as rows: `prompt`, `answer`, `thinking`, `tool` or `note`.

    An answer is `final` once its turn ends with it, and then has the `seconds` the turn
    took. So is a reply to what the user said meanwhile, and an answer the user wrote right
    after, which kept its turn going. Any other was said on the way: the phone shows it too,
    dimmed once it is `muted` (short, and the model went on from it). A tool's
    `label` says what it does in words. A prompt's `omitted` counts the steps of its turn
    that were left out.

    Takes journal records and live view calls alike. `take_changed` returns the
    rows touched since it was last called.
    """

    def __init__(self) -> None:
        self.rows: list[dict] = []
        # By row: the file a step is about and the lines it read, and when the step began or
        # any other row was last touched.
        self.targets: dict[str, tuple[str, int | None, int | None]] = {}
        self.times: dict[str, float] = {}
        self._changed: dict[str, dict] = {}
        self._tools: dict[str, dict] = {}
        # When and in which run each call began: a later turn can use its id again.
        self._starts: dict[str, tuple] = {}
        self._streaming: dict | None = None
        self._next = 0
        # When the running turn began, its id, prompt, newest answer, and answers waiting on its id.
        self._turn: float | None = None
        self._turn_id: str = ""
        self._seen_turn_ids: set[str] = set()
        self._turn_prompt: dict | None = None
        self._answer: dict | None = None
        self._turn_answers: list[dict] = []
        self._is_running = False
        # A tool call followed the newest answer, so it was said on the way.
        self._answer_led_on = False
        # The user said something during it that no text has followed yet.
        self._was_told = False
        # When what is being applied happened.
        self._now: float | None = None

    def take_changed(self) -> list[dict]:
        changed, self._changed = list(self._changed.values()), {}
        return changed

    def _add(self, kind: str, text: str, **fields) -> dict:
        row = {"id": f"r{self._next}", "kind": kind, "text": text, **fields}
        self._next += 1
        self.rows.append(row)
        self._touch(row)
        return row

    def _add_answer(self, text: str, state: str, phase: str = "") -> dict:
        can_stamp = state == "done" and not self._is_running and bool(self._turn_id)
        extra = {"turn": self._turn_id} if can_stamp else {}
        if phase == "to_user":
            # `message_user`: meant to be read now, and not how the turn ends. It is a call,
            # so text before it was said on the way.
            self._went_on()
            row = self._add("answer", text, state=state, final=True, **extra)
            if state == "done" and not can_stamp:
                self._turn_answers.append(row)
            return row
        # With no turn running (a side question merged in), nothing would settle it.
        self._went_on()
        final = self._was_told or not self._is_running
        self._was_told = self._answer_led_on = False
        self._answer = self._add(
            "answer", text, state=state, final=final, **(extra if final else {})
        )
        if state == "done" and final and not can_stamp:
            self._turn_answers.append(self._answer)
        return self._answer

    def _went_on(self, *, asking: bool = False) -> None:
        """The model did something after its newest answer. What leads up to a question stays."""
        row, led_on = self._answer, self._answer_led_on
        self._answer_led_on = True
        if row is None or row["final"] or led_on or asking:
            return
        if is_short_prose(row["text"]):
            self._update(row, muted=True)

    def _update(self, row: dict, **fields) -> None:
        row.update(fields)
        self._touch(row)

    def _touch(self, row: dict) -> None:
        self._changed[row["id"]] = row
        if self._now is not None and row["id"] not in self.targets:
            self.times[row["id"]] = self._now

    def _end_text(self, *, unless: str = "") -> None:
        if self._streaming is not None and self._streaming["kind"] != unless:
            self._update(self._streaming, state="done")
            self._streaming = None

    def load(self, records: list[dict]) -> None:
        """Start over from journal `records`. Row ids keep counting, so none is reused."""
        self.rows, self._changed, self._tools, self._starts = [], {}, {}, {}
        self.targets, self.times = {}, {}
        self._streaming = self._turn = self._turn_prompt = self._answer = None
        self._turn_id = ""
        self._seen_turn_ids = set()
        self._turn_answers = []
        self._is_running = self._was_told = False
        for record in records:
            self.record(record)

    def trim(self, limit: int) -> bool:
        """Leave at most `limit` rows; True when whole messages went, not only steps.

        The oldest tools and thoughts go first, so a turn with hundreds of them does not
        push out what was said. A forgotten row no longer changes, so a late job never sends a
        row the app was not given, which it would take for a new one.
        """
        excess = len(self.rows) - limit
        if excess <= 0:
            return False
        kept, prompt = [], None
        for row in self.rows:
            if row["kind"] == "prompt":
                prompt = row
            step = row["kind"] in ("tool", "thinking")
            if excess > 0 and step and row is not self._streaming:
                excess -= 1
                # The phone counts omitted steps as actions, not thoughts.
                if prompt is not None and row["kind"] != "thinking":
                    prompt["omitted"] = prompt.get("omitted", 0) + 1
            else:
                kept.append(row)
        self.rows = kept[-limit:]
        left = {row["id"] for row in self.rows}
        self._tools = {call: row for call, row in self._tools.items() if row["id"] in left}
        return len(kept) > limit

    def caught_up(self) -> None:
        """What was applied until now happened earlier, so nobody knows when its turn began."""
        self._turn = None

    def record(self, record: dict) -> None:
        # The host sends the selected branch only, so a side question here was merged.
        kind = record.get("kind")
        self._now = _timestamp(record.get("time"))
        if kind == "turn_started":
            self._turn_started(record.get("prompt", ""), record)
        elif kind == "steering":
            self._prompt(record.get("prompt", ""), record)
        elif kind in ("turn_completed", "turn_cancelled"):
            self._turn_ended(kind.removeprefix("turn_"))
        elif kind == "turn_failed":
            error = record.get("error")
            if isinstance(error, dict):
                error = error.get("provider_message") or error.get("message") or error.get("type")
            self._turn_ended("failed", error or "The turn failed.")
        elif kind == "forked":
            title = str(record.get("title") or "").strip()
            self._add("note", f"Forked from {title}" if title else "Forked session", state="done")
        else:
            self._event(kind, record)

    def call(self, method: str, args: list, kwargs: dict) -> bool:
        """Apply a live view call; True when it replaced the whole conversation."""
        first = args[0] if args else None
        self._now = time.time()
        if method == "history":
            self.load(first or [])
            return True
        if method == "conversation_reset":
            self.load([])
            return True
        if method == "turn_event" and isinstance(first, dict) and "$event" in first:
            self._event(first["$event"]["kind"], first["$event"]["fields"])
        elif method == "turn_started":
            self._turn_started(first or "", kwargs)
        elif method == "user":
            self._prompt(first or "", kwargs)
        elif method == "cancelled":
            self._turn_ended("cancelled")
        elif method == "after_turn":
            if run_id := kwargs.get("run_id"):
                self._turn_id = str(run_id)
            self._turn_ended(first or "completed")
        elif method in ("note", "retained_note", "warning", "error") and first:
            if _ATTACHED.match(first):
                return False  # The message shows them, and a path is no use on a phone.
            # Text still streaming carries on above it: its `Message` has the whole answer.
            state = {"error": "failed", "warning": "warning"}.get(method, "done")
            self._add("note", first, state=state)
        elif method == "shell_result":
            state = "failed" if kwargs.get("failed") else "done"
            label = tool_label("shell", first or "")
            self._add("tool", first or "", title="shell", label=label, state=state)
        return False

    def _turn_started(self, prompt: str, fields: dict) -> None:
        self._end_text()
        self._settle()  # One that was cut off never said it ended.
        self._turn = self._now
        if not fields.get("side"):
            self._turn_id = str(fields.get("run_id") or "")
        self._turn_prompt = None
        self._turn_answers = []
        self._is_running = True
        if not (fields.get("continuation") or fields.get("continue_kind") or fields.get("request")):
            row = self._prompt(prompt, fields)
            if row is not None and not fields.get("side") and not fields.get("aside"):
                self._turn_prompt = row
                if self._turn_id:
                    self._update(row, turn=self._turn_id)
        self._was_told = False

    def needs_turn_id(self) -> bool:
        """Whether any settled answer from the latest finished turn still needs its turn ID."""
        return not self._is_running and bool(self._turn_answers)

    def needs_prompt_turn_id(self) -> str | None:
        """The prompt text of the current turn when its prompt row still needs a turn ID."""
        if self._turn_prompt is not None and not self._turn_prompt.get("turn"):
            return self._turn_prompt["text"]
        return None

    def set_prompt_turn_id(self, turn_id: str) -> None:
        """Attach `turn_id` to the current turn's prompt row without stamping mid-turn answers."""
        if not turn_id or turn_id in self._seen_turn_ids:
            return
        self._turn_id = turn_id
        if self._turn_prompt is not None and not self._turn_prompt.get("turn"):
            self._update(self._turn_prompt, turn=turn_id)

    def known_turn_ids(self) -> frozenset[str]:
        """Turn IDs already seen in this transcript, so a repeated prompt never reuses one."""
        return frozenset(self._seen_turn_ids)

    def set_turn_id(self, turn_id: str) -> None:
        """Attach `turn_id` to a finished turn's prompt and settled answers once known."""
        if not turn_id:
            return
        self.set_prompt_turn_id(turn_id)
        if self._is_running:
            return
        self._seen_turn_ids.add(turn_id)
        for row in self._turn_answers:
            if not row.get("turn"):
                self._update(row, turn=turn_id)
        self._turn_answers = []

    def _prompt(self, text: str, fields: dict) -> dict | None:
        from pcode.app_control import HANDBACK_SOURCE
        from pcode.job_notices import WAKE_SOURCE

        # Those two are pcode talking to the model, not something the user said.
        if text and fields.get("source") not in (WAKE_SOURCE, HANDBACK_SOURCE):
            self._keep_answer()
            row = self._add("prompt", text)
            self._was_told = self._is_running
            return row
        return None

    def _keep_answer(self) -> None:
        """The user replied to the running turn's newest answer, unless work came after it."""
        row = self._answer
        if row is None or row["final"] or row is self._streaming or self._answer_led_on:
            return
        self._update(row, final=True)
        self._turn_answers.append(row)

    def _settle(self, seconds: float | None = None) -> None:
        """The turn is over, so its newest answer is the one to read."""
        self._is_running = self._was_told = False
        if self._answer is not None:
            extra = {"turn": self._turn_id} if self._turn_id else {}
            self._answer.pop("muted", None)
            self._update(self._answer, final=True, seconds=seconds, **extra)
            if not self._turn_id and self._answer not in self._turn_answers:
                self._turn_answers.append(self._answer)
        if self._turn_id:
            self._seen_turn_ids.add(self._turn_id)
            if self._turn_prompt is not None and not self._turn_prompt.get("turn"):
                self._update(self._turn_prompt, turn=self._turn_id)
            for row in self._turn_answers:
                if not row.get("turn"):
                    self._update(row, turn=self._turn_id)
            self._turn_answers = []
        self._turn = self._answer = None

    def _turn_ended(self, outcome: str, error: str = "") -> None:
        self._end_text()
        self._settle(self._now - self._turn if self._turn and self._now else None)
        for row in self._tools.values():
            if row["state"] == "running":
                self._update(row, state="stopped")
        if outcome in ("cancelled", "interrupted"):
            # A cancelled turn is reported twice: `cancelled`, then `after_turn`.
            if not (self.rows and self.rows[-1].get("ending")):
                self._add("note", "Stopped", state="stopped", ending=True)
        elif error:
            self._add("note", error, state="failed")

    def _event(self, kind: str | None, fields: dict) -> None:
        if (
            (run_id := fields.get("run_id"))
            and not self._turn_id
            and kind != "JobFinished"
            and not fields.get("parent_call_id")
            and not fields.get("side")
        ):
            self.set_prompt_turn_id(str(run_id))
        if kind in ("TextDelta", "ThinkingDelta"):
            text = fields.get("text", "")
            if not text:
                return
            thinking = kind == "ThinkingDelta"
            self._end_text(unless="thinking" if thinking else "answer")
            if self._streaming is None:
                if thinking:
                    self._streaming = self._add("thinking", "", state="running")
                else:
                    self._streaming = self._add_answer("", "running", fields.get("phase", ""))
            self._update(self._streaming, text=self._streaming["text"] + text)
        elif kind == "Thinking":
            # Observer history skips deltas and keeps only the completed display text.
            self._end_text(unless="thinking")
            row, self._streaming = self._streaming, None
            text = fields.get("text", "")
            elapsed = fields.get("elapsed_seconds")
            extra = {"seconds": elapsed} if elapsed is not None else {}
            if row is not None:
                self._update(row, text=text or row["text"], state="done", **extra)
            elif text.strip():
                self._add("thinking", text, state="done", **extra)
        elif kind == "Message":
            self._end_text(unless="answer")
            # The whole text its deltas streamed.
            row, self._streaming = self._streaming, None
            text = fields.get("markdown", "")
            if row is not None:
                can_stamp = row.get("final") and not self._is_running and bool(self._turn_id)
                extra = {"turn": self._turn_id} if can_stamp else {}
                self._update(row, text=text, state="done", **extra)
                if row.get("final") and not can_stamp and row not in self._turn_answers:
                    self._turn_answers.append(row)
            elif text.strip():
                self._add_answer(text, "done", fields.get("phase", ""))
        elif kind == "ToolStarted" and not fields.get("parent_call_id"):
            call_id = fields.get("call_id", "")
            start = fields.get("run_id"), fields.get("started_at")
            if call_id and self._starts.get(call_id) == start:
                return  # A worker's call is sent again each time what it is doing changes.
            self._starts[call_id] = start
            self._end_text()
            self._was_told = False
            self._went_on(asking=fields.get("name") == "ask_user")
            purpose = fields.get("purpose") or ""
            text = purpose or fields.get("detail") or fields.get("command") or ""
            self._tools[call_id] = self._add(
                "tool",
                text,
                title=fields.get("name", ""),
                label=tool_label(fields.get("name", ""), text, purpose),
                state="running",
            )
            if fields.get("name") in FILE_TOOLS and (path := _whole_path(fields)):
                row = self._tools[call_id]["id"]
                self.targets[row] = path, None, None
                # Of a call replayed to us, now is not when it was.
                if began := _timestamp(fields.get("started_at")):
                    self.times[row] = began
        elif kind in ("ToolSummary", "JobFinished"):
            if (row := self._tools.get(fields.get("call_id", ""))) is not None:
                if (target := self.targets.get(row["id"])) and (lines := _lines_read(fields)):
                    self.targets[row["id"]] = target[0], *lines
                self._update(row, state="failed" if fields.get("failed") else "done")
        elif kind == "RunWarning":
            self._add("note", fields.get("text", ""), state="warning")
