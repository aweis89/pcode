"""Agent-to-user questions, notifications and per-session attention flags.

`ask_user` and `notify_user` write two small files so every surface sees them with
zero polling overhead on routine turns:

1. `<session_dir>/<session_id>/attention.json` — persisted flag for kinds that
   need human attention (`question`, `blocked`, `incomplete`), cleared when the
   user sends the next turn or dismisses it in Pcode.app.
2. `<notification_dir>/<timestamp_ms>-<id>.json` — short-lived drop-box event
   watched by Pcode.app to show an in-app toast (when focused) or native macOS
   notification (when in the background).
"""

from __future__ import annotations

import json
import os
import tempfile
import time
from collections.abc import Callable
from dataclasses import asdict, dataclass, field, replace
from datetime import datetime, timezone
from pathlib import Path
from typing import Literal
from uuid import uuid4

from pcode.prompt_source import source_kind

KINDS = ("question", "handover", "blocked", "incomplete", "info")
ATTENTION_KINDS = frozenset({"question", "handover", "blocked", "incomplete"})
ATTENTION_FILE = "attention.json"
# What starts a turn, or joins one, with no answer in it (`Steer.source`).
UNATTENDED_SOURCES = frozenset({"job", "handback", "schedule", "side"})
MAX_EVENT_AGE_SECONDS = 600.0
MAX_OPTIONS = 6
MAX_OPTION_CHARS = 120
MAX_MESSAGE_CHARS = 300
MAX_QUESTION_CHARS = 500
MAX_QUESTIONS = 4
MAX_HEADER_CHARS = 24
MAX_DETAIL_CHARS = 200


@dataclass(frozen=True)
class QuestionOption:
    """One answer the user can pick."""

    label: str
    description: str = ""
    recommended: bool = False


@dataclass(frozen=True)
class AskedQuestion:
    """One question of an `ask_user` call, answered on its own step of the card."""

    question: str
    header: str = ""
    options: tuple[QuestionOption, ...] = ()
    multi_select: bool = False

    @classmethod
    def clean(cls, raw: object) -> AskedQuestion | None:
        """Bounded and whitespace-normalized, or None without any question text."""
        if not isinstance(raw, dict):
            return None
        question = _line(raw.get("question"), MAX_QUESTION_CHARS)
        if not question:
            return None
        options: dict[str, QuestionOption] = {}
        listed = raw.get("options")
        for item in listed if isinstance(listed, list | tuple) else ():
            fields = item if isinstance(item, dict) else {"label": item}
            label = _line(fields.get("label"), MAX_OPTION_CHARS)
            if not label or label in options:
                continue
            options[label] = QuestionOption(
                label,
                _line(fields.get("description"), MAX_DETAIL_CHARS),
                fields.get("recommended") is True,
            )
            if len(options) >= MAX_OPTIONS:
                break
        return cls(
            question,
            _line(raw.get("header"), MAX_HEADER_CHARS),
            tuple(options.values()),
            raw.get("multi_select") is True and len(options) > 1,
        )


def _line(value: object, limit: int) -> str:
    return " ".join(str(value or "").split())[:limit].rstrip()


def clean_questions(raw: object) -> tuple[AskedQuestion, ...]:
    if not isinstance(raw, list | tuple):
        return ()
    cleaned = (AskedQuestion.clean(item) for item in raw)
    return tuple(question for question in cleaned if question is not None)[:MAX_QUESTIONS]


@dataclass(frozen=True)
class SessionNotification:
    """One agent notification (both the live drop-box event and persisted attention state)."""

    id: str
    session_id: str
    kind: str
    message: str
    question: str = ""
    options: tuple[str, ...] = ()
    workspace: str = ""
    title: str = ""
    created_at: str = ""
    # What `ask_user` asked. A lone question also fills `question` and `options`, for
    # surfaces with room for one line and a few buttons (the menu bar, macOS alerts).
    questions: tuple[AskedQuestion, ...] = ()
    tool_call_id: str | None = None
    # Original zero-based question indices, as JSON object keys on every client.
    sent_answers: dict[str, dict] = field(default_factory=dict, hash=False)

    def to_dict(self) -> dict:
        return asdict(self)

    @classmethod
    def from_dict(cls, raw: dict) -> SessionNotification | None:
        if not isinstance(raw, dict):
            return None
        kind = str(raw.get("kind") or "").strip()
        message = str(raw.get("message") or "").strip()
        if kind not in KINDS or not message:
            return None
        raw_options = raw.get("options")
        options: list[str] = []
        if isinstance(raw_options, list):
            for item in raw_options:
                cleaned = " ".join(str(item).split())[:MAX_OPTION_CHARS]
                if cleaned and cleaned not in options:
                    options.append(cleaned)
                    if len(options) >= MAX_OPTIONS:
                        break
        return cls(
            id=str(raw.get("id") or ""),
            session_id=str(raw.get("session_id") or ""),
            kind=kind,
            message=message[:MAX_MESSAGE_CHARS],
            question=str(raw.get("question") or "").strip()[:MAX_QUESTION_CHARS],
            options=tuple(options),
            workspace=str(raw.get("workspace") or ""),
            title=str(raw.get("title") or ""),
            created_at=str(raw.get("created_at") or ""),
            questions=clean_questions(raw.get("questions")),
            tool_call_id=raw.get("tool_call_id") or None,
            sent_answers=sent if isinstance(sent := raw.get("sent_answers"), dict) else {},
        )


def _utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def notification_dir() -> Path:
    """Directory Pcode.app watches for live `notify_user` drop-box events."""
    if value := os.environ.get("PCODE_NOTIFICATION_DIR"):
        return Path(value).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "notifications"


def _safe_session_id(session_id: str) -> str | None:
    clean = session_id.strip()
    if (
        not clean
        or "\x00" in clean
        or "/" in clean
        or "\\" in clean
        or clean in (".", "..")
        or ".." in clean
    ):
        return None
    return clean


def attention_path(session_dir: Path, session_id: str) -> Path | None:
    """Path to `<session_dir>/<session_id>/attention.json`, or None for an invalid ID."""
    clean = _safe_session_id(session_id)
    if not clean:
        return None
    directory = session_dir / clean
    if directory.is_symlink():
        return None
    return directory / ATTENTION_FILE


def _atomic_write_json(target: Path, payload: dict) -> None:
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if target.is_symlink():
        return
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=target.parent, prefix=".tmp-", delete=False
        ) as handle:
            os.fchmod(handle.fileno(), 0o600)
            temporary = Path(handle.name)
            json.dump(payload, handle, ensure_ascii=False)
            handle.flush()
        os.replace(temporary, target)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _clean_options(options: list[str] | tuple[str, ...] | None) -> tuple[str, ...]:
    if not options:
        return ()
    cleaned: list[str] = []
    for raw in options:
        text = " ".join(str(raw).split())[:MAX_OPTION_CHARS]
        if text and text not in cleaned:
            cleaned.append(text)
            if len(cleaned) >= MAX_OPTIONS:
                break
    return tuple(cleaned)


def load_attention(session_dir: Path, session_id: str) -> SessionNotification | None:
    """Read a session's active attention flag, or None if unset or unreadable."""
    path = attention_path(session_dir, session_id)
    if path is None or path.is_symlink():
        return None
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return None
    return SessionNotification.from_dict(raw)


_messages_sent = 0


def message_sent() -> None:
    """The user sent this process's session a message meant for the turn under way."""
    global _messages_sent
    _messages_sent += 1


def messages_sent() -> int:
    """For a sub-agent's waits: it has no steering of its own to see a message in."""
    return _messages_sent


def message_arrived(session_dir: Path, session_id: str, source: str = "") -> None:
    """A message reached the session, which settles whatever it had asked for.

    A question is the exception for messages nobody wrote: a finished job or a scheduled
    prompt gets the agent going again without answering anything. A hand-over is settled by
    whoever waits for it: a sub-agent's goes on after a message.
    """
    flag = load_attention(session_dir, session_id)
    if flag is None or flag.kind == "handover":
        return
    # The host has already settled this exact batch. Its prompt can reach a turn
    # much later, even after a new question has replaced it.
    if source == "question_reply":
        return
    if flag.kind == "question" and source_kind(source) in UNATTENDED_SOURCES:
        return
    clear_attention(session_dir, session_id)


def submit_answers(
    session,
    session_id: str,
    event_id: str,
    sent_count: int,
    answers: dict[str, dict] | None,
    submit: Callable[[], None],
) -> None:
    """Accept one batch on the host loop, before the prompt can reach a turn.

    An accepted reply can be queued or steered. Keep its progress on the flag,
    not on the turn, and reject stale clients rather than replaying their picks.
    """
    if session is None or session.info.id != session_id:
        raise ValueError("This session changed before the answer was sent.")
    directory = session.directory
    flag = load_attention(directory.parent, directory.name)
    if (
        not flag
        or flag.kind != "question"
        or flag.id != event_id
        or len(flag.sent_answers) != sent_count
    ):
        raise ValueError("This question has changed or was already answered.")
    if answers is None:
        # A phone answers the entire remaining batch. Check its version on this
        # same host loop, not on the gateway before a concurrent Mac reply.
        submit()
        settle(directory.parent, flag)
        return
    if not answers or answers.keys() & flag.sent_answers.keys():
        raise ValueError("This question has changed or was already answered.")
    questions = {str(i): question for i, question in enumerate(flag.questions)}
    for index, answer in answers.items():
        question = questions.get(index)
        if (
            not question
            or not isinstance(answer, dict)
            or answer.get("question") != question.question
            or answer.get("header") != question.header
            or not isinstance(answer.get("typed"), str)
            or not isinstance(answer.get("skipped"), bool)
            or not isinstance(answer.get("picked"), list)
            or not all(isinstance(label, str) for label in answer["picked"])
            or not (answer["skipped"] or answer["picked"] or answer["typed"].strip())
        ):
            raise ValueError("Invalid answer for this question.")
    updated = replace(flag, sent_answers=flag.sent_answers | answers)
    if len(updated.sent_answers) == len(questions):
        submit()
        settle(directory.parent, flag)
        return
    path = directory / ATTENTION_FILE
    _atomic_write_json(path, updated.to_dict())
    try:
        submit()
    except Exception:
        if load_attention(directory.parent, directory.name) == updated:
            _atomic_write_json(path, flag.to_dict())
        raise


def has_open_question(session_dir: Path, session_id: str) -> bool:
    flag = load_attention(session_dir, session_id)
    return flag is not None and flag.kind == "question"


def settle(session_dir: Path, event: SessionNotification) -> None:
    """Remove `event`'s flag, unless the session has asked for something else since."""
    flag = load_attention(session_dir, event.session_id)
    if flag is not None and flag.id == event.id:
        clear_attention(session_dir, event.session_id)


def forget_hand_over(directory: Path) -> None:
    """Drop what a host that died was waiting for; called with the session's lock."""
    flag = load_attention(directory.parent, directory.name)
    if flag is not None and flag.kind == "handover":
        clear_attention(directory.parent, directory.name)


def clear_attention(session_dir: Path, session_id: str) -> bool:
    """Remove a session's attention flag. Returns True if a file was removed."""
    path = attention_path(session_dir, session_id)
    if path is None or path.is_symlink():
        return False
    try:
        path.unlink()
        return True
    except OSError:
        return False


def prune_events(directory: Path, *, max_age: float = MAX_EVENT_AGE_SECONDS) -> None:
    """Best-effort cleanup of old drop-box event files so the directory stays small."""
    if directory.is_symlink():
        return
    cutoff = time.time() - max_age
    try:
        entries = list(directory.iterdir())
    except OSError:
        return
    for entry in entries:
        if entry.suffix != ".json" or entry.is_symlink():
            continue
        try:
            if entry.stat().st_mtime < cutoff:
                entry.unlink(missing_ok=True)
        except OSError:
            continue


def publish_traffic(
    source: str, target: str, operation: Literal["ask_host", "send_to_host", "start_session"]
) -> None:
    """Best-effort sidebar cue, never an attention flag or a native notification."""
    if not source or not target or source == target:
        return
    try:
        directory = notification_dir()
        if directory.is_symlink():
            return
        now = time.time()
        _atomic_write_json(
            directory / f"{int(now * 1000)}-{uuid4().hex}.traffic.json",
            {"source": source, "target": target, "operation": operation, "timestamp": now},
        )
        prune_events(directory)
    except OSError:
        # Sidebar availability must never affect the result of a delivered tool call.
        pass


def publish(
    *,
    session_dir: Path | None,
    session_id: str,
    kind: str,
    message: str,
    question: str = "",
    options: list[str] | tuple[str, ...] | None = None,
    workspace: str = "",
    title: str = "",
    event_dir: Path | None = None,
    questions: tuple[AskedQuestion, ...] = (),
    tool_call_id: str | None = None,
) -> SessionNotification:
    """Persist attention state (when actionable) and emit a live notification event."""
    if kind not in KINDS:
        raise ValueError(f"Unsupported notification kind: {kind!r}")
    clean_message = " ".join(message.split())[:MAX_MESSAGE_CHARS]
    if not clean_message:
        raise ValueError("Notification message must not be empty.")
    clean_question = " ".join(question.split())[:MAX_QUESTION_CHARS]
    clean_options = _clean_options(options)

    event = SessionNotification(
        id=uuid4().hex[:12],
        session_id=session_id.strip(),
        kind=kind,
        message=clean_message,
        question=clean_question,
        options=clean_options,
        workspace=workspace,
        title=" ".join(title.split())[:120],
        created_at=_utc_now(),
        questions=questions,
        tool_call_id=tool_call_id,
    )
    payload = event.to_dict()

    if kind in ATTENTION_KINDS and session_dir is not None and event.session_id:
        target = attention_path(session_dir, event.session_id)
        if target is not None and target.parent.is_dir():
            _atomic_write_json(target, payload)

    drop_dir = event_dir or notification_dir()
    if not drop_dir.is_symlink():
        stamp_ms = int(time.time() * 1000)
        _atomic_write_json(drop_dir / f"{stamp_ms}-{event.id}.json", payload)
        prune_events(drop_dir)
    return event
