"""What a compaction keeps beside its summary: the user's words, recent steps, known facts.

A summary is a paraphrase. The user's own messages are a few percent of a context
and hold every constraint, so they are carried over word for word. So is what pcode
knows for certain (changed files, the plan, what is running, where the full history
is), which a summarizing model can only get right by luck.

All of it is one request right after the summary, its parts marked with `KIND`, so
the next compaction takes it apart again instead of nesting it.
"""

import logging
import re
from dataclasses import dataclass, field, replace

from pydantic_ai.messages import (
    ModelRequest,
    ModelResponse,
    TextContent,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai_harness.compaction import estimate_token_count

# Private: the tail must split history where Harness's own cut would.
from pydantic_ai_harness.compaction._shared import find_token_cutoff, safe_cutoff_from

logger = logging.getLogger(__name__)

# `TextContent.metadata` key naming what a carried text is. Kept on the text, not
# the request: Pydantic AI merges neighbouring requests and drops their metadata.
KIND = "pcode.carried"
# Characters for all carried user messages (about 8k tokens), and for any one.
USER_CHARS = 32_000
MESSAGE_CHARS = 6_000
MAX_FILES = 40
EDIT_TOOLS = frozenset({"edit_file", "write_file"})

HEADER = (
    "[pcode] This conversation was compacted: the summary above replaces its older part. "
    "The user's own messages from that part follow word for word, oldest first{left_out}. "
    "They are history, not new requests: most are already dealt with, and later ones win "
    "over earlier ones. Limits and preferences in them still apply."
)
# How the text pcode adds to a conversation starts; none of it is the user's. As
# much of each fixed wording as it takes not to match something a user would write.
_PCODE_TEXT = re.compile(
    r"\[pcode\] |\[Request (?:interrupted by user|ended without a response)\]$"
    r"|\[j\d+\] [^\n]* → [^\n]* after "
    r"|The (?:background )?delegation [^\n]* was stopped before it reported, because the run "
    r"|<(?:sub-agents|model-team|implementation-routing|manager-mode|plan-mode|session-work"
    r"|work-guidance|mcp-servers|conductor-context)>\n"
)
# Put ahead of a resumed worker's task, in the same text (`worker_channel.interrupted_note`).
_RESUMED = re.compile(r"\[pcode\] Your last run was cut off [^\n]*\n\n")
_USER = re.compile(r"<user-message>\n(.*)\n</user-message>", re.DOTALL)


@dataclass(frozen=True)
class Facts:
    """What pcode knows at the moment of a compaction."""

    plan: list[str] = field(default_factory=list)
    running: list[str] = field(default_factory=list)
    # Whether the model can search this session's saved history.
    searchable: bool = False


async def runtime_facts(runtime, plan_store) -> Facts:
    """What pcode knows of a conversation. Failing to tell must not stop a compaction."""
    try:
        return await _gather(runtime, plan_store)
    except Exception:
        logger.warning("Could not gather facts for a compaction", exc_info=True)
        return Facts()


async def _gather(runtime, plan_store) -> Facts:
    """The plan, jobs and workers of a conversation, and whether its history can be searched."""
    plan = [
        f"[{item.status.value}] {item.content}"
        for item in await plan_store.get_items()
        if item.status.value not in ("completed", "cancelled")
    ]
    running = [f"shell job {job.id}: {job.label()}" for job in runtime.jobs.running()]
    identities = set()
    for capability in runtime.agent.root_capability.capabilities:
        identities.add(getattr(capability, "id", None))
        if (hub := getattr(capability, "hub", None)) is not None:
            running += [
                f"worker {handle.id}: {handle.purpose or ' '.join(handle.task.split())[:80]}"
                for handle in hub.handles()
                if handle.running
            ]
    searchable = runtime.session is not None and "ext.session_history" in identities
    return Facts(plan, running, searchable)


def _carried(part) -> list[TextContent]:
    """The texts an earlier compaction carried over in `part`."""
    if not isinstance(part, UserPromptPart) or isinstance(part.content, str):
        return []
    return [
        item
        for item in part.content
        if isinstance(item, TextContent)
        and isinstance(item.metadata, dict)
        and KIND in item.metadata
    ]


def _user_text(part) -> str:
    """What the user wrote in `part`, or nothing if pcode or a capability wrote it."""
    if not isinstance(part, UserPromptPart):
        return ""
    texts = []
    for item in [part.content] if isinstance(part.content, str) else part.content:
        if isinstance(item, str):
            texts.append(item)
        elif not isinstance(item, TextContent):
            texts.append("[attachment, not kept]")
        elif item.metadata is None:
            texts.append(item.content)
    text = _RESUMED.sub("", "\n".join(texts).strip(), count=1)
    return "" if _PCODE_TEXT.match(text) else text


def user_messages(messages) -> list[str]:
    """The user's messages in `messages`, oldest first, with those already carried over."""
    found = []
    for message in messages:
        if not isinstance(message, ModelRequest):
            continue
        for part in message.parts:
            if carried := _carried(part):
                found += [match[1] for item in carried if (match := _USER.fullmatch(item.content))]
            elif text := _user_text(part):
                found.append(text)
    return found


def _clip(text: str, limit: int) -> str:
    if len(text) <= limit:
        return text
    head, tail = limit * 2 // 3, limit // 3
    return f"{text[:head]}\n[… {len(text) - head - tail:,} characters left out …]\n{text[-tail:]}"


def _within(texts: list[str], budget: int) -> list[str]:
    """`texts` clipped to `budget` characters: the first, which set the task, then the newest."""
    # No one message may crowd out the rest.
    limit = min(MESSAGE_CHARS, budget // 3)
    clipped = [_clip(text, limit) for text in texts]
    keep, spent = set(), 0
    for index in [0, *range(len(clipped) - 1, 0, -1)] if clipped else ():
        if spent + len(clipped[index]) > budget:
            continue
        keep.add(index)
        spent += len(clipped[index])
    return [text for index, text in enumerate(clipped) if index in keep]


def changed_files(messages) -> list[str]:
    """Paths the file tools changed in `messages`, latest last, with those already carried over."""
    calls: dict[str, str] = {}
    files: dict[str, None] = {}
    for message in messages:
        for part in message.parts:
            for item in _carried(part):
                files.update(dict.fromkeys(item.metadata.get("files") or ()))
            if isinstance(message, ModelResponse) and isinstance(part, ToolCallPart):
                if part.tool_name in EDIT_TOOLS:
                    try:
                        path = part.args_as_dict().get("path")
                    except ValueError, AssertionError:
                        continue
                    if isinstance(path, str) and path:
                        calls[part.tool_call_id] = path
            elif isinstance(part, ToolReturnPart) and part.outcome == "success":
                if path := calls.pop(part.tool_call_id, None):
                    files.pop(path, None)
                    files[path] = None
    return list(files)


def _note(facts: Facts, files: list[str]) -> str:
    lines = ["[pcode] Facts recorded when this conversation was compacted:"]
    if files:
        left = len(files) - MAX_FILES
        more = f" (and {left} earlier)" if left > 0 else ""
        lines.append(f"Files changed with the file tools{more}: {', '.join(files[-MAX_FILES:])}")
    if facts.plan:
        lines += ["Open plan steps:", *(f"- {step}" for step in facts.plan)]
    if facts.running:
        lines += ["Running then:", *(f"- {item}" for item in facts.running)]
    lines.append(
        "If you need a detail the summary leaves out, do not guess: "
        + (
            "search this session with search_sessions(scope='session') and read_session (load "
            "the ext.session_history capability first if you don't see them), "
            if facts.searchable
            else ""
        )
        + "read the file or run the command again. Results stored with a handle can still be "
        "read with read_tool_result."
    )
    return "\n".join(lines)


def kept_tail(before, after) -> int:
    """How many of `before`'s last messages `after` ends with, unchanged."""
    count = 0
    while (
        count < min(len(before), len(after)) and before[-count - 1].parts == after[-count - 1].parts
    ):
        count += 1
    return count


def with_recent_steps(before, after, keep: int):
    """`after`, whose summary covers all of `before` but its last step, with about `keep` tokens
    of the steps before that one word for word too.

    The summary covers them as well: asking for a shorter one would mean sending a
    history the provider hasn't cached.
    """
    tail = kept_tail(before, after)
    end = len(before) - tail
    # The first message can hold the standing system prompt, which `after` opens with.
    first = 1 + max(
        (i for i, m in enumerate(before) if any(p.part_kind == "compaction" for p in m.parts)),
        default=0,
    )
    start = safe_cutoff_from(before, max(first, find_token_cutoff(before, keep)))
    # The cut reaches back to a whole step, which can be far bigger than `keep`.
    while start < end and estimate_token_count(before[start:end]) > 2 * keep:
        start = safe_cutoff_from(before, start + 1)
    if start >= end:
        return after
    return [*after[: len(after) - tail], *before[start:]]


def carry_over(before, after, at: int, facts: Facts, budget: int = USER_CHARS):
    """`after`, a compaction of `before` with its summary at `at`, with the carried request."""
    tail = kept_tail(before, after[at + 1 :])
    replaced = before[: len(before) - tail]
    # An earlier carried request the tail reaches back to is folded into the new one.
    rest = []
    for message in after[at + 1 :]:
        if isinstance(message, ModelRequest) and any(_carried(p) for p in message.parts):
            if message not in replaced:
                replaced = [*replaced, ModelRequest([p for p in message.parts if _carried(p)])]
            parts = [part for part in message.parts if not _carried(part)]
            if not parts:
                continue
            message = replace(message, parts=parts)
        rest.append(message)
    texts = user_messages(replaced)
    kept = _within(texts, min(USER_CHARS, budget))
    files = changed_files(replaced)
    content = []
    if kept:
        left = len(texts) - len(kept)
        header = HEADER.format(left_out=f" ({left} left out to save space)" if left else "")
        content = [
            TextContent(header, metadata={KIND: "header"}),
            *(
                TextContent(f"<user-message>\n{text}\n</user-message>", metadata={KIND: "user"})
                for text in kept
            ),
        ]
    note = TextContent(_note(facts, files), metadata={KIND: "note", "files": files[-MAX_FILES:]})
    return [
        *after[: at + 1],
        ModelRequest(parts=[UserPromptPart(content=[*content, note])]),
        *rest,
    ]
