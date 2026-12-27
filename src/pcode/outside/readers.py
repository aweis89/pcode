"""Each coding agent's saved sessions: which there are, and what was said in one.

Claude Code and Codex are read from their files. Antigravity and Grok Build are
asked over ACP, which both serve for exactly this (`session/list`, then
`session/load`, which replays the conversation), so their private stores are not
touched. Shapes were checked against Claude Code 2.1.330, Codex 0.149, agy 1.6
and grok 2.0.25.

Nothing here writes to another tool's session.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import io
import json
import os
import re
import shutil
from collections.abc import Iterator
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import TYPE_CHECKING, Any

from pcode.outside.turns import Call, Say, Turn, clipped, translated

if TYPE_CHECKING:
    from pcode.acp_backend import AcpBackend

LABELS = {
    "claude": "Claude Code",
    "antigravity": "Antigravity",
    "grok": "Grok Build",
    "codex": "Codex",
}
# Starting a CLI and asking it for its sessions takes about 2 s; replaying a long one, longer.
LIST_TIMEOUT = 15.0
LOAD_TIMEOUT = 120.0
TITLE_CHARS = 100


class OutsideError(ValueError):
    """A session could not be read, in words for the user."""


@dataclass(frozen=True)
class Found:
    """A session another tool saved."""

    tool: str
    id: str
    title: str
    cwd: str
    # Seconds since the epoch.
    updated: float
    branch: str = ""

    @property
    def ref(self) -> str:
        return f"{self.tool}:{self.id}"

    @property
    def label(self) -> str:
        return LABELS[self.tool]


@dataclass(frozen=True)
class Conversation:
    title: str
    cwd: str
    turns: list[Turn]


def _title(text: str) -> str:
    line = " ".join(text.split())
    return line if len(line) <= TITLE_CHARS else line[: TITLE_CHARS - 1].rstrip() + "…"


def _json_lines(file: io.TextIOBase) -> Iterator[dict]:
    for line in file:
        with contextlib.suppress(ValueError):  # Torn by a crash, or still being written.
            if isinstance(row := json.loads(line), dict):
                yield row


def _dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}


# --- Claude Code ---

# What Claude Code puts in a user message that the user did not write.
_REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>\s*", re.DOTALL)
_COMMAND = re.compile(r"<command-name>(.*?)</command-name>", re.DOTALL)
_COMMAND_ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.DOTALL)
_COMMAND_NOISE = re.compile(r"\s*<(?:local-command-\w+|bash-std\w+|task-notification)>")
_INTERRUPTED = "[Request interrupted by user"


def claude_projects() -> Path:
    configured = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    return (Path(configured).expanduser() if configured else Path.home() / ".claude") / "projects"


def claude_file(identity: str) -> Path | None:
    # The ID names a file, so nothing else may get into the pattern.
    if not re.fullmatch(r"[0-9a-fA-F-]{36}", identity):
        return None
    return next(claude_projects().glob(f"*/{identity}.jsonl"), None)


def claude_answer(message_id: str, cwd: str) -> tuple[str, str] | None:
    """The newest session run in `cwd` that holds this answer, and the answer's last row.

    A session holding an answer holds the whole conversation up to it.
    """
    from claude_agent_sdk import project_key_for_directory

    def changed(path: Path) -> float:
        with contextlib.suppress(OSError):
            return path.stat().st_mtime
        return 0.0

    folder = claude_projects() / project_key_for_directory(cwd)
    for path in sorted(folder.glob("*.jsonl"), key=changed, reverse=True):
        found = None
        with contextlib.suppress(OSError), path.open(encoding="utf-8", errors="replace") as file:
            for line in file:
                if message_id not in line:  # Most lines, without parsing them.
                    continue
                with contextlib.suppress(ValueError):
                    row = json.loads(line)
                    if (
                        row.get("type") == "assistant"
                        and _dict(row.get("message")).get("id") == message_id
                    ):
                        found = row["uuid"]
        if found:
            return path.stem, found
    return None


def claude_opens_in(identity: str, cwd: str) -> bool:
    """Whether `claude --resume` run in `cwd` finds this session."""
    from claude_agent_sdk import project_key_for_directory

    path = claude_file(identity)
    return path is not None and path.parent.name == project_key_for_directory(cwd)


def _claude_entrypoint(path: Path) -> str:
    """What started the session: "cli", "claude-desktop", "sdk-py"…"""
    with path.open(encoding="utf-8", errors="replace") as file:
        for count, row in enumerate(_json_lines(file)):
            if entrypoint := row.get("entrypoint"):
                return str(entrypoint)
            if count >= 50:
                break
    return ""


def claude_sessions(workspace: Path) -> list[Found]:
    from claude_agent_sdk import list_sessions

    found = []
    for info in list_sessions(directory=str(workspace)):
        path = claude_file(info.session_id)
        # Run by a program through the SDK, as every one of pcode's own is. Claude
        # Code's own /resume leaves these out too.
        if path is None or _claude_entrypoint(path).startswith("sdk-"):
            continue
        found.append(
            Found(
                "claude",
                info.session_id,
                _title(info.summary or info.first_prompt or ""),
                info.cwd or str(workspace),
                info.last_modified / 1000,
                info.git_branch or "",
            )
        )
    return found


def _claude_text(content: object) -> str:
    """What the user typed in a message, or "" for one Claude Code wrote itself."""
    texts = []
    for block in [content] if isinstance(content, str) else content or []:
        if isinstance(block, dict) and block.get("type") in {"image", "document"}:
            texts.append(f"[{block['type']}]")
            continue
        text = block if isinstance(block, str) else str(_dict(block).get("text") or "")
        text = _REMINDER.sub("", text).strip()
        if not text or text.startswith(_INTERRUPTED) or _COMMAND_NOISE.match(text):
            continue
        if command := _COMMAND.search(text):
            args = _COMMAND_ARGS.search(text)
            text = f"{command[1].strip()} {args[1].strip() if args else ''}".strip()
        texts.append(text)
    return "\n\n".join(texts)


def _block_text(content: object) -> str:
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return "" if content is None else json.dumps(content, ensure_ascii=False, default=str)
    return "\n".join(
        str(block.get("text") or "") if "text" in block else f"[{block.get('type', 'content')}]"
        for block in content
        if isinstance(block, dict)
    )


def _tool_blocks(row: dict, kind: str) -> list[dict]:
    content = _dict(row.get("message")).get("content")
    return [b for b in content if _dict(b).get("type") == kind] if isinstance(content, list) else []


def _claude_messages(identity: str, path: Path) -> list[dict]:
    """The session's messages in order, whole.

    The SDK picks the live branch among rewinds, but stops at a compaction and
    leaves out a message typed while Claude was working (an `attachment` row).
    From the message it ends on, this follows the conversation to its start.
    """
    from claude_agent_sdk import get_session_messages

    messages = get_session_messages(identity)
    if not messages:
        return []
    with path.open(encoding="utf-8", errors="replace") as file:
        rows = {row["uuid"]: row for row in _json_lines(file) if row.get("uuid")}
    kept = {message.uuid for message in messages}
    cursor, seen = messages[-1].uuid, set()
    while cursor and cursor not in seen:
        seen.add(cursor)
        row = _dict(rows.get(cursor))
        # A compaction starts a new chain, and names what came before it here.
        cursor = row.get("parentUuid") or row.get("logicalParentUuid")
    kept |= seen
    # Tools run in parallel are rows beside the chain: the same answer's other calls,
    # and the results of any of them.
    answers = {_dict(rows[u].get("message")).get("id") for u in seen if u in rows} - {None}
    kept |= {u for u, row in rows.items() if _dict(row.get("message")).get("id") in answers}
    called = {
        block.get("id") for u in kept if u in rows for block in _tool_blocks(rows[u], "tool_use")
    }
    found = []
    for uuid, row in rows.items():
        results = {block.get("tool_use_id") for block in _tool_blocks(row, "tool_result")}
        if row.get("isSidechain") or (uuid not in kept and not results & called):
            continue
        attachment = _dict(row.get("attachment"))
        if row.get("type") in {"user", "assistant"}:
            # The summary stands for messages that are all still here.
            if row.get("isMeta") or row.get("isCompactSummary"):
                continue
            kind, content = row["type"], _dict(row.get("message")).get("content")
        elif (
            attachment.get("type") == "queued_command" and attachment.get("commandMode") == "prompt"
        ):
            kind, content = "user", attachment.get("prompt")
        else:
            continue
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        blocks = [_dict(block) for block in content] if isinstance(content, list) else []
        found.append(
            {"uuid": uuid, "type": kind, "blocks": blocks, "time": str(row.get("timestamp") or "")}
        )
    return found


def _settled_rows(rows: list[dict]) -> list[dict]:
    """`rows` up to a call at the end that has no result yet: it is still running.

    What follows then comes over, whole, when catching up.
    """
    last = max(
        (i for i, row in enumerate(rows) if row["type"] == "user" and _claude_text(row["blocks"])),
        default=0,
    )
    while True:
        done = {block.get("tool_use_id") for row in rows for block in row["blocks"]}
        place = next(
            (
                i
                for i, row in enumerate(rows[last:], last)
                if any(
                    b.get("type") == "tool_use" and b.get("id") not in done for b in row["blocks"]
                )
            ),
            None,
        )
        if place is None:
            return rows
        rows = rows[:place]


def claude_turns(identity: str, after: str = "") -> list[Turn]:
    """The turns of a Claude session, or only what came after the message `after`.

    Each turn's key is its last message, so one still being answered when it was
    copied goes on from there. Raises `OutsideError` if `after` is no longer in
    the conversation, as after a rewind past it.
    """
    path = claude_file(identity)
    if path is None:
        raise OutsideError("That Claude Code session is no longer saved.")
    rows = _claude_messages(identity, path)
    if after:
        place = next((i for i, row in enumerate(rows) if row["uuid"] == after), None)
        if place is None:
            raise OutsideError(
                "The Claude Code session was rewound past what pcode copied. "
                f"For a fresh copy, run `pcode import claude:{identity}` in a terminal."
            )
        rows = rows[place + 1 :]
    rows = _settled_rows(rows)
    turns: list[Turn] = []
    calls: dict[str, Call] = {}
    for row in rows:
        blocks = row["blocks"]
        if row["type"] == "user":
            for block in blocks:
                if block.get("type") != "tool_result":
                    continue
                if call := calls.get(str(block.get("tool_use_id"))):
                    call.output = clipped(_block_text(block.get("content")))
                    call.failed = bool(block.get("is_error"))
            if text := _claude_text(blocks):
                turns.append(Turn(text, time=row["time"]))
        else:
            if not turns:
                if not after:
                    continue  # An answer to something that is not in the file.
                turns.append(Turn("(The last turn went on in Claude Code.)", time=row["time"]))
            for block in blocks:
                if block.get("type") == "text" and str(block.get("text") or "").strip():
                    turns[-1].steps.append(Say(str(block["text"])))
                elif block.get("type") == "tool_use":
                    call = translated(
                        str(block.get("name")), _dict(block.get("input")), str(block.get("id"))
                    )
                    calls[call.id] = call
                    turns[-1].steps.append(call)
        if turns:
            turns[-1].key = row["uuid"]
    return turns


def claude_conversation(identity: str) -> Conversation:
    from claude_agent_sdk import get_session_info

    info = get_session_info(identity)
    turns = claude_turns(identity)
    title = (info.summary if info else "") or (turns[0].prompt if turns else "")
    return Conversation(_title(title), (info.cwd if info else "") or "", turns)


# --- Codex ---

# Context Codex sends as if the user had: `<environment_context>…</environment_context>`,
# instructions files. Its tags are snake_case; markup a user pastes is not.
_CODEX_CONTEXT = re.compile(
    r"\s*(?:<(\w+_\w+|skill|INSTRUCTIONS)>.*</\1>\s*$|# AGENTS\.md instructions)", re.DOTALL
)
# What reading a file whose rows are not the shape expected can raise.
_MALFORMED = (OSError, EOFError, ValueError, TypeError, KeyError, AttributeError)
# How many of the newest Codex sessions to open when looking for a project's.
CODEX_SCAN = 300


def codex_sessions_dir() -> Path:
    configured = os.environ.get("CODEX_HOME", "").strip()
    return (Path(configured).expanduser() if configured else Path.home() / ".codex") / "sessions"


@contextlib.contextmanager
def _open_rollout(path: Path) -> Iterator[io.TextIOBase]:
    if path.suffix == ".zst":
        from compression import zstd

        with zstd.open(path, "rt", encoding="utf-8", errors="replace") as file:
            yield file
    else:
        with path.open(encoding="utf-8", errors="replace") as file:
            yield file


def _codex_files() -> list[Path]:
    found = []
    for path in codex_sessions_dir().glob("**/rollout-*.jsonl*"):
        if path.suffix in {".jsonl", ".zst"}:
            with contextlib.suppress(OSError):
                found.append((path.stat().st_mtime, path))
    return [path for _, path in sorted(found, reverse=True)]


def _codex_prompt(row: dict) -> str:
    payload = _dict(row.get("payload"))
    if (
        row.get("type") != "response_item"
        or payload.get("type") != "message"
        or payload.get("role") != "user"
    ):
        return ""
    texts = []
    for block in payload.get("content") or []:
        block = _dict(block)
        if block.get("type") == "input_image":
            texts.append("[image]")
        elif (text := str(block.get("text") or "").strip()) and not _CODEX_CONTEXT.match(text):
            texts.append(text)
    return "\n\n".join(texts)


def _codex_head(path: Path) -> tuple[dict, str]:
    """A rollout's `session_meta` and its first prompt, reading no further than that."""
    meta: dict = {}
    with _open_rollout(path) as file:
        for count, row in enumerate(_json_lines(file)):
            if row.get("type") == "session_meta" and not meta:
                meta = _dict(row.get("payload"))
            elif prompt := _codex_prompt(row):
                return meta, prompt
            if count >= 200:
                break
    return meta, ""


def codex_sessions(workspace: Path) -> list[Found]:
    found = []
    for path in _codex_files()[:CODEX_SCAN]:
        # Damaged or half-written: the others are still worth listing.
        with contextlib.suppress(*_MALFORMED, _zstd_error()):
            meta, prompt = _codex_head(path)
            # `exec` is a script's, and a dict is a sub-agent's.
            if not prompt or meta.get("source") == "exec" or isinstance(meta.get("source"), dict):
                continue
            branch = str(_dict(meta.get("git")).get("branch") or "")
            found.append(
                Found(
                    "codex",
                    str(meta.get("id") or ""),
                    _title(prompt),
                    str(meta.get("cwd") or ""),
                    path.stat().st_mtime,
                    branch,
                )
            )
    return found


def _zstd_error() -> type[Exception]:
    from compression.zstd import ZstdError

    return ZstdError


def codex_file(identity: str) -> Path | None:
    if not re.fullmatch(r"[0-9a-fA-F-]{36}", identity):
        return None
    return next((path for path in _codex_files() if identity in path.name), None)


def _codex_call(payload: dict) -> Call:
    kind = payload["type"]
    identity = str(payload.get("call_id") or payload.get("id") or "")
    if kind == "local_shell_call":
        name, args = "shell", _dict(payload.get("action"))
    elif kind == "custom_tool_call":
        name, args = str(payload.get("name")), {"input": payload.get("input")}
    else:
        name = str(payload.get("name"))
        try:
            args = _dict(json.loads(payload.get("arguments") or "{}"))
        except ValueError:
            args = {"arguments": payload.get("arguments")}
    command = args.get("command")
    if name in {"shell", "container.exec"} and command:
        # argv, usually ["bash", "-lc", SCRIPT].
        if isinstance(command, list):
            script = len(command) == 3 and command[1] in {"-lc", "-c"}
            command = command[2] if script else " ".join(map(str, command))
        name, args = "shell_command", {"command": str(command)}
    return translated(name, args, identity)


def codex_conversation(identity: str) -> Conversation:
    path = codex_file(identity)
    if path is None:
        raise OutsideError("That Codex session is no longer saved.")
    meta: dict = {}
    turns: list[Turn] = []
    calls: dict[str, Call] = {}
    try:
        with _open_rollout(path) as file:
            for row in _json_lines(file):
                payload = _dict(row.get("payload"))
                kind = payload.get("type")
                if row.get("type") == "session_meta" and not meta:
                    meta = payload
                # A rewind leaves the turns it dropped in the file.
                if row.get("type") == "event_msg" and kind == "thread_rolled_back":
                    if dropped := int(payload.get("num_turns") or 0):
                        del turns[-dropped:]
                if row.get("type") != "response_item":
                    continue
                if prompt := _codex_prompt(row):
                    turns.append(Turn(prompt, time=str(row.get("timestamp") or "")))
                elif not turns:
                    continue
                elif kind == "message" and payload.get("role") == "assistant":
                    if text := _block_text(payload.get("content")).strip():
                        turns[-1].steps.append(Say(text))
                elif kind in {"function_call", "custom_tool_call", "local_shell_call"}:
                    call = _codex_call(payload)
                    calls[call.id] = call
                    turns[-1].steps.append(call)
                elif kind in {"function_call_output", "custom_tool_call_output"}:
                    if call := calls.get(str(payload.get("call_id"))):
                        output = payload.get("output")
                        if isinstance(output, dict):
                            call.failed = output.get("success") is False
                            output = output.get("content")
                        call.output = clipped(_block_text(output))
    except (*_MALFORMED, _zstd_error()) as error:
        raise OutsideError(f"Could not read that Codex session: {error}") from error
    _number(turns)
    return Conversation(_title(turns[0].prompt) if turns else "", str(meta.get("cwd") or ""), turns)


# --- Antigravity and Grok Build, over ACP ---


def acp_backend(tool: str) -> AcpBackend:
    if tool == "grok":
        from pcode.grok import GROK

        return GROK
    from pcode.antigravity import ANTIGRAVITY

    return ANTIGRAVITY


@contextlib.asynccontextmanager
async def _connected(tool: str, cwd: Path):
    from pcode.antigravity import Connection

    connection = Connection(cwd, acp_backend(tool))
    try:
        await connection.start()
        yield connection
    finally:
        await connection.close()


async def acp_sessions(tool: str, workspace: Path) -> list[Found]:
    async with asyncio.timeout(LIST_TIMEOUT), _connected(tool, workspace) as connection:
        found: list[Found] = []
        cursor = None
        while True:
            # Every folder's: a project's worktrees are its sessions too.
            reply = await connection.request("session/list", {"cursor": cursor} if cursor else {})
            for info in reply.get("sessions") or []:
                info = _dict(info)
                if not info.get("sessionId"):
                    continue
                found.append(
                    Found(
                        tool,
                        str(info["sessionId"]),
                        _title(str(info.get("title") or "")) or "Untitled",
                        str(info.get("cwd") or ""),
                        _timestamp(info.get("updatedAt")),
                    )
                )
            following = reply.get("nextCursor")
            if not following or following == cursor:
                return found
            cursor = following


def _timestamp(value: object) -> float:
    try:
        return datetime.fromisoformat(str(value)).timestamp()
    except ValueError:
        return 0.0


async def acp_conversation(tool: str, identity: str, workspace: Path) -> Conversation:
    label = LABELS[tool]
    info = next((s for s in await acp_sessions(tool, workspace) if s.id == identity), None)
    if info is None:
        raise OutsideError(f"That {label} session is no longer saved.")
    updates: asyncio.Queue = asyncio.Queue()
    # Its folder may be gone; the CLI still has to start somewhere that exists.
    cwd = Path(info.cwd) if info.cwd and Path(info.cwd).is_dir() else workspace
    async with asyncio.timeout(LOAD_TIMEOUT), _connected(tool, cwd) as connection:
        connection.updates = updates
        # Replays the whole conversation, then answers.
        await connection.request(
            "session/load", {"sessionId": identity, "cwd": str(cwd), "mcpServers": []}
        )
        connection.updates = None
    replayed = []
    while not updates.empty():
        if isinstance(update := updates.get_nowait(), dict):
            replayed.append(update)
    return Conversation(info.title, info.cwd, acp_turns(replayed))


def acp_turns(updates: list[dict]) -> list[Turn]:
    from pcode.antigravity import _tool_args, _tool_output

    turns: list[Turn] = []
    places: dict[str, tuple[Turn, int]] = {}
    reports: dict[str, dict[str, Any]] = {}
    speaking = ""
    for update in updates:
        kind = update.get("sessionUpdate")
        if kind in {"user_message_chunk", "agent_message_chunk"}:
            block = _dict(update.get("content"))
            text = str(block.get("text") or "") if block.get("type") == "text" else "[image]"
            if kind == "user_message_chunk":
                if speaking != kind:
                    turns.append(Turn(""))
                turns[-1].prompt += text
            elif turns:
                steps = turns[-1].steps
                if speaking == kind and steps and isinstance(steps[-1], Say):
                    steps[-1] = Say(steps[-1].text + text)
                else:
                    steps.append(Say(text))
            speaking = kind
        elif kind in {"tool_call", "tool_call_update"} and turns:
            identity = str(update.get("toolCallId") or "")
            # Later reports of a call leave out what they do not change.
            report = reports.setdefault(identity, {})
            report.update({key: value for key, value in update.items() if value})
            name = str(report.get("name") or report.get("kind") or "tool")
            args = {k: v for k, v in _tool_args(report).items() if k != "title"}
            call = translated(name, args, identity)
            if report.get("status") in {"completed", "failed"}:
                output = _tool_output(report)
                text = output if isinstance(output, str) else json.dumps(output, default=str)
                call.output = clipped(text)
                call.failed = report["status"] == "failed"
            if identity in places:
                turn, place = places[identity]
                turn.steps[place] = call
            else:
                places[identity] = (turns[-1], len(turns[-1].steps))
                turns[-1].steps.append(call)
            speaking = ""
    turns = [turn for turn in turns if turn.prompt.strip()]
    for turn in turns:
        turn.steps = [s for s in turn.steps if isinstance(s, Call) or s.text.strip()]
    _number(turns)
    return turns


# --- Any of them ---


def _number(turns: list[Turn]) -> None:
    """Key turns by place, prompt and length, for a tool whose sessions only ever grow.

    A call at the end with no result yet is still running: it is left for later.
    """
    if turns:
        steps = turns[-1].steps
        running = (i for i, s in enumerate(steps) if isinstance(s, Call) and not s.answered)
        del steps[next(running, len(steps)) :]
    for index, turn in enumerate(turns):
        digest = hashlib.sha256(turn.prompt.encode()).hexdigest()[:16]
        turn.key = f"{index}:{digest}:{len(turn.steps)}"


def _after(turns: list[Turn], seen: str, label: str) -> list[Turn] | None:
    """What came after the turn keyed `seen`, or None if it is not there."""
    known, _, length = seen.rpartition(":")
    place = next((i for i, t in enumerate(turns) if t.key.rpartition(":")[0] == known), None)
    if place is None:
        return None
    newer = turns[place + 1 :]
    turn = turns[place]
    if more := turn.steps[int(length) :]:
        # It was still being answered when it was copied.
        newer.insert(0, Turn(f"(The last turn went on in {label}.)", turn.key, turn.time, more))
    return newer


def available(tool: str) -> bool:
    """Whether there is anything to ask, without starting it."""
    if tool == "claude":
        return claude_projects().is_dir()
    if tool == "codex":
        return codex_sessions_dir().is_dir()
    return shutil.which(acp_backend(tool).command) is not None


async def sessions(tool: str, workspace: Path) -> list[Found]:
    if tool == "claude":
        return await asyncio.to_thread(claude_sessions, workspace)
    if tool == "codex":
        return await asyncio.to_thread(codex_sessions, workspace)
    return await acp_sessions(tool, workspace)


async def conversation(tool: str, identity: str, workspace: Path) -> Conversation:
    if tool == "claude":
        return await asyncio.to_thread(claude_conversation, identity)
    if tool == "codex":
        return await asyncio.to_thread(codex_conversation, identity)
    from pcode.antigravity import AcpError

    try:
        return await acp_conversation(tool, identity, workspace)
    except TimeoutError as error:
        raise OutsideError(f"{LABELS[tool]} took too long to answer.") from error
    except (AcpError, OSError) as error:
        raise OutsideError(f"{LABELS[tool]} could not open that session: {error}") from error


async def newer_turns(tool: str, identity: str, seen: str, workspace: Path) -> list[Turn]:
    """The turns added since the one keyed `seen`."""
    if tool == "claude":
        return await asyncio.to_thread(claude_turns, identity, seen)
    turns = (await conversation(tool, identity, workspace)).turns
    newer = _after(turns, seen, LABELS[tool])
    if newer is None:
        raise OutsideError(
            f"The {LABELS[tool]} session no longer matches what pcode copied, as after a "
            f"rewind. For a fresh copy, run `pcode import {tool}:{identity}` in a terminal."
        )
    return newer


def session_file(tool: str, identity: str) -> Path | None:
    """The file a session grows in, for the tools that keep one."""
    if tool == "claude":
        return claude_file(identity)
    return codex_file(identity) if tool == "codex" else None
