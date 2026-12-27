"""An outside conversation, turn by turn, and what pcode records for it."""

from __future__ import annotations

import json
from collections.abc import Sequence
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pydantic_ai.messages import ModelMessage

# A tool's output past this is cut: it is history, and the file it came from still
# exists. The start and the end are kept, since errors usually close an output.
MAX_OUTPUT_CHARS = 20_000
NO_RESULT = "[No result recorded]"
NO_ANSWER = "[No answer was recorded.]"


@dataclass(frozen=True)
class Say:
    """Something the agent wrote."""

    text: str


@dataclass
class Call:
    """A tool the agent used, under pcode's name for it when pcode has the same tool."""

    name: str
    args: dict
    id: str
    output: str = NO_RESULT
    failed: bool = False
    # Whether `name` is one of pcode's tools (see `translated`).
    known: bool = False

    @property
    def answered(self) -> bool:
        return self.output != NO_RESULT


@dataclass
class Turn:
    """A prompt and what the agent did about it."""

    prompt: str
    # Finds this turn again in the original, to tell which ones came after it.
    key: str = ""
    # ISO 8601, or "" when the tool does not say.
    time: str = ""
    steps: list[Say | Call] = field(default_factory=list)


def clipped(text: str, limit: int = MAX_OUTPUT_CHARS) -> str:
    if len(text) <= limit:
        return text
    half = limit // 2
    return f"{text[:half]}\n[… {len(text) - 2 * half:,} characters left out …]\n{text[-half:]}"


_PATHS = {"path": "path", "file_path": "path", "absolutePath": "path", "targetFile": "path"}
_READ = ("read_file", {**_PATHS, "offset": "offset", "limit": "limit"})
_WRITE = ("write_file", {**_PATHS, "content": "content", "codeContent": "content"})
_EDIT = (
    "edit_file",
    {
        **_PATHS,
        "old_string": "old_text",
        "new_string": "new_text",
        "old_text": "old_text",
        "new_text": "new_text",
        "targetContent": "old_text",
        "replacementContent": "new_text",
    },
)
_SHELL = ("shell", {"command": "command", "cmd": "command", "description": "purpose"})
_LIST = (
    "list_files",
    {"path": "path", "directoryPath": "path", "searchPath": "path", "pattern": "glob"},
)
_GREP = (
    "grep",
    {"pattern": "pattern", "query": "pattern", "path": "path", "searchPath": "path"},
)
# Each tool's name for what one of pcode's does, and its names for the arguments.
_TOOLS: dict[str, tuple[str, dict[str, str]]] = {
    # Claude Code
    "Bash": _SHELL,
    "Read": _READ,
    "Write": _WRITE,
    "Edit": _EDIT,
    "Grep": _GREP,
    "Glob": _LIST,
    "WebSearch": ("web_search", {"query": "query"}),
    "WebFetch": ("get_page", {"url": "url"}),
    # Codex
    "shell_command": _SHELL,
    "exec_command": _SHELL,
    # Antigravity, and Grok as `pcode.grok` names its tools
    "run_command": _SHELL,
    "view_file": _READ,
    "read_file": _READ,
    "write_to_file": _WRITE,
    "write_file": _WRITE,
    "replace_file_content": _EDIT,
    "edit_file": _EDIT,
    "grep_search": _GREP,
    "grep": _GREP,
    "list_dir": _LIST,
    "list_files": _LIST,
}
_REQUIRED = {
    "shell": {"command"},
    "read_file": {"path"},
    "write_file": {"path", "content"},
    "edit_file": {"path", "old_text", "new_text"},
    "grep": {"pattern"},
    "web_search": {"query"},
    "get_page": {"url"},
}


def translated(name: str, args: dict, identity: str) -> Call:
    """A call as pcode would have made it, or as it was when pcode has no such tool.

    A history full of another agent's tool names teaches the model to call them.
    """
    # pcode's own tools, in a session that went from here to Claude Code and back.
    if name.startswith("mcp__pcode__"):
        ours, kept = name.removeprefix("mcp__pcode__"), args
    elif name in _TOOLS:
        ours, names = _TOOLS[name]
        kept = {names[key]: value for key, value in args.items() if key in names}
    else:
        return Call(name, args, identity)
    if all(isinstance(kept.get(key), str) for key in _REQUIRED.get(ours, ())):
        return Call(ours, kept, identity, known=True)
    return Call(name, args, identity)


def import_notice(label: str) -> str:
    return (
        f"[Note from pcode, not from the user: the user had this part of the conversation in "
        f"{label}. pcode copied it here from the saved session, so the answers and tool "
        "results that follow are real, not something the user pasted. Files may have changed "
        "since.]\n\n"
    )


def model_messages(turns: Sequence[Turn], label: str) -> list[list[ModelMessage]]:
    """Each turn's own model messages, always ending on a response.

    A tool pcode lacks is told in prose, so no provider sees a call to a tool
    that was never offered.
    """
    result = []
    for index, turn in enumerate(turns):
        prompt = turn.prompt if index else import_notice(label) + turn.prompt
        result.append(_turn_messages(prompt, turn.steps, label))
    return result


def _turn_messages(prompt: str, steps: Sequence[Say | Call], label: str) -> list[ModelMessage]:
    from pydantic_ai.messages import (
        ModelRequest,
        ModelResponse,
        TextPart,
        ToolCallPart,
        ToolReturnPart,
        UserPromptPart,
    )

    messages: list[ModelMessage] = [ModelRequest(parts=[UserPromptPart(prompt)])]
    said: list[TextPart | ToolCallPart] = []
    returns: list[ToolReturnPart] = []

    def settle() -> None:
        if said:
            messages.append(ModelResponse(parts=list(said)))
        if returns:
            messages.append(ModelRequest(parts=list(returns)))
        said.clear()
        returns.clear()

    for step in steps:
        if isinstance(step, Call) and step.known:
            said.append(ToolCallPart(tool_name=step.name, args=step.args, tool_call_id=step.id))
            returns.append(
                ToolReturnPart(tool_name=step.name, content=step.output, tool_call_id=step.id)
            )
            continue
        if returns:  # What it says next was said after seeing them.
            settle()
        said.append(TextPart(step.text if isinstance(step, Say) else _told(step, label)))
    settle()
    if not isinstance(messages[-1], ModelResponse):
        messages.append(ModelResponse(parts=[TextPart(NO_ANSWER)]))
    return messages


def _told(call: Call, label: str) -> str:
    args = clipped(json.dumps(call.args, ensure_ascii=False, default=str), 1_000)
    outcome = "failed with" if call.failed else "returned"
    return (
        f"(In {label} I used its {call.name} tool with {args}. "
        f"It {outcome}: {clipped(call.output, 4_000)})"
    )


def rows(turn: Turn, run_id: str) -> list:
    """The transcript events for what the agent did, as a live turn records them."""
    from pcode.runtime import Message, ToolStarted, ToolSummary
    from pcode.tool_display import classify_activity_tool, command_text, target

    events: list = []
    for step in turn.steps:
        if isinstance(step, Say):
            events.append(Message(step.text))
            continue
        shell = step.known and step.name == "shell"
        detail = target(step.name, step.args) if step.known else ""
        shared = {
            "name": step.name,
            "detail": detail,
            "call_id": step.id,
            "run_id": run_id,
            "command": command_text(step.args["command"]) if shell else "",
            "tool_kind": classify_activity_tool(step.name, step.args)[0],
            "execution": "foreground" if shell else "",
        }
        arguments = json.dumps(step.args, ensure_ascii=False, default=str)
        events.append(ToolStarted(arguments=arguments, **shared))
        events.append(
            ToolSummary(
                failed=step.failed,
                result=step.output,
                error=clipped(step.output, 500) if step.failed else "",
                outcome="error" if step.failed else "success",
                **shared,
            )
        )
    return events
