"""`grok:` models: xAI's Grok Build CLI, signed in with the user's own account.

pcode runs the official `grok agent stdio` over ACP, as editors do, so the CLI
keeps its login and pcode never reads a credential. Grok runs its own agent
loop; `pcode.antigravity` drives the session and this module supplies only what
is Grok's own. Shapes below were checked against grok 2.0.25.

- MCP tools arrive wrapped in `use_tool` as `<server>__<tool>`.
- Token counts sit in a reply's `_meta`, and its input count includes the cache.
- A second `session/prompt` waits for the first; `_x.ai/interject` joins it.
- Sub-agents stream under session IDs of their own on the same connection.
- A background command is `completed` once started; `_x.ai/task_completed`
  reports its end, and Grok then speaks without being prompted.
- In plan mode the plan is only in the `_x.ai/exit_plan_mode` request.
"""

from __future__ import annotations

import asyncio
import os
import re
import time
from typing import TYPE_CHECKING, Any

from pcode.acp_backend import AcpBackend, Translator
from pcode.antigravity import SUBAGENT_WAIT_LIMIT, AcpError, Connection

if TYPE_CHECKING:
    from collections.abc import Mapping

SYSTEM = "grok"
COMMAND = "grok"
# API keys Grok would bill, or rank above the sign-in; `xai:` is for those.
SCRUBBED_ENV = frozenset({"XAI_API_KEY", "GROK_CODE_XAI_API_KEY", "CURSOR_API_KEY"})
INTERJECT_TIMEOUT = 5.0
# Grok's tools under the names, and with the arguments, pcode's tool rows read.
TOOLS: Mapping[str, tuple[str, Mapping[str, str]]] = {
    "run_terminal_command": ("run_command", {"description": "purpose"}),
    "read_file": ("read_file", {"target_file": "path"}),
    "write": ("write_file", {"file_path": "path"}),
    "search_replace": (
        "edit_file",
        {"file_path": "path", "old_string": "old_text", "new_string": "new_text"},
    ),
    "list_dir": ("list_files", {"target_directory": "path"}),
}
FRONT_MATTER = re.compile(r"\A---\n.*?\n---\n", re.DOTALL)
PHRASES = (
    ("mcp_pcode_", "pcode__"),
    ("invoke_subagent", "spawn_subagent"),
    ("`run_command`", "`run_terminal_command`"),
    ("Antigravity", "Grok Build"),
)


def _dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}


def _count(value: object) -> int:
    return value if type(value) is int and value > 0 else 0


def _session_update(session_id: object, update: dict) -> dict:
    params = {"sessionId": session_id, "update": update}
    return {"jsonrpc": "2.0", "method": "session/update", "params": params}


class GrokTranslator(Translator):
    def __init__(self) -> None:
        self.windows: dict[str, int] = {}
        # Sessions of Grok's own sub-agents, whose output isn't the conversation's.
        self.children: set[str] = set()
        # Background commands and sub-agents that have not reported back, and
        # when each began; and those whose end has been seen.
        self.running: dict[str, float] = {}
        self.ended: set[str] = set()
        self.tool_names: dict[str, str] = {}
        self.finished: set[str] = set()

    def busy(self) -> bool:
        # One whose end was never reported stops counting eventually.
        since = time.monotonic() - SUBAGENT_WAIT_LIMIT
        return any(began > since for began in self.running.values())

    def _began(self, work_id: str) -> None:
        if work_id not in self.ended:
            self.running[work_id] = time.monotonic()

    def _ended(self, work_id: str) -> None:
        self.ended.add(work_id)
        self.running.pop(work_id, None)

    def incoming(self, message: dict) -> list[dict]:
        method = message.get("method")
        if method is None:
            return self._reply(message)
        params = _dict(message.get("params"))
        if method == "session/update":
            if params.get("sessionId") in self.children:
                return []
            update = _dict(params.get("update"))
            if update.get("sessionUpdate") not in {"tool_call", "tool_call_update"}:
                return [message]
            tool = self._tool(update)
            return [_session_update(params.get("sessionId"), tool)] if tool else []
        if method.endswith("x.ai/exit_plan_mode"):
            plan = FRONT_MATTER.sub("", str(params.get("planContent") or "")).strip()
            if not plan:
                return [message]
            content = {"type": "text", "text": f"\n\n{plan}\n"}
            chunk = {"sessionUpdate": "agent_message_chunk", "content": content}
            return [_session_update(params.get("sessionId"), chunk), message]
        if "id" in message:
            return [message]
        return self._notification(params)

    def _reply(self, message: dict) -> list[dict]:
        result = _dict(message.get("result"))
        for model in _dict(result.get("models")).get("availableModels") or []:
            size = _count(_dict(_dict(model).get("_meta")).get("totalContextTokens"))
            if size:
                self.windows[str(model.get("modelId"))] = size
        meta = _dict(result.get("_meta"))
        if "stopReason" not in result or not meta:
            return [message]
        usage = _dict(meta.get("usage"))
        cached = _count(usage.get("cachedReadTokens"))
        written = _count(usage.get("cacheCreationTokens"))
        counts = {
            "inputTokens": max(0, _count(usage.get("inputTokens")) - cached - written),
            "cachedReadTokens": cached,
            "cachedWriteTokens": written,
            "outputTokens": _count(usage.get("outputTokens")),
        }
        reply = {**message, "result": {**result, "usage": counts}}
        # `/compact` answers with a total of 0: unknown, not empty.
        used = _count(meta.get("totalTokens"))
        if not used:
            return [reply]
        size = self.windows.get(str(meta.get("modelId")))
        update = {"sessionUpdate": "usage_update", "used": used, "size": size}
        return [_session_update(meta.get("sessionId"), update), reply]

    def _notification(self, params: dict) -> list[dict]:
        """One of Grok's own `_x.ai/*` notifications."""
        update = _dict(params.get("update"))
        kind = update.get("sessionUpdate")
        if kind == "subagent_spawned":
            child = str(update.get("child_session_id"))
            self.children.add(child)
            self._began(child)
        elif kind == "subagent_finished":
            self._ended(str(update.get("child_session_id")))
        elif kind == "task_completed":
            self._ended(str(_dict(update.get("task_snapshot")).get("task_id")))
        elif params.get("sessionId") in self.children:
            return []
        elif kind == "auto_compact_completed" and (used := _count(update.get("tokens_after"))):
            return [
                _session_update(
                    params.get("sessionId"), {"sessionUpdate": "usage_update", "used": used}
                )
            ]
        elif kind == "turn_completed":
            # Closes an unprompted reply, which has no `session/prompt` to answer.
            return [_session_update(params.get("sessionId"), {"sessionUpdate": "usage_update"})]
        return []

    def _tool(self, update: dict) -> dict | None:
        call_id = str(update.get("toolCallId") or "").replace("\n", "_")
        status = update.get("status")
        if call_id in self.finished and not status:
            return None  # A background command's output, after its call completed.
        if status in {"completed", "failed"}:
            self.finished.add(call_id)
        meta = _dict(_dict(update.get("_meta")).get("x.ai/tool"))
        native = str(meta.get("name") or self.tool_names.get(call_id) or "")
        if native:
            self.tool_names[call_id] = native
        update = {**update, "toolCallId": call_id}
        if update.get("title") == native:
            del update["title"]  # Says nothing the tool's name doesn't.
        raw = _dict(update.get("rawInput"))
        name, renamed = TOOLS.get(native, (native, {}))
        if native == "use_tool" and "tool_name" in raw:
            name = "mcp_" + str(raw["tool_name"]).replace("__", "_", 1)
            raw = _dict(raw.get("tool_input"))
        if raw:
            update["rawInput"] = {
                renamed.get(key, key): value for key, value in raw.items() if key != "variant"
            }
        if name:
            update["name"] = name
        output = _dict(update.get("rawOutput"))
        if output.get("type") == "BackgroundTaskStarted" and output.get("task_id"):
            self._began(str(output["task_id"]))
        if status and not update.get("content") and (text := _output_text(output)):
            block = {"type": "content", "content": {"type": "text", "text": text}}
            update["content"] = [block]
        return update


def _output_text(output: dict) -> str:
    """The readable part of a `rawOutput` that came without `content`."""
    nested = _dict(output.get("output"))
    candidates = (output.get("content"), output.get("output_for_prompt"), *nested.values())
    return next((text for text in candidates if isinstance(text, str) and text), "")


class GrokBackend(AcpBackend):
    system = SYSTEM
    label = "Grok Build"
    command = COMMAND
    process_name = "grok agent"
    login_hint = "Run `/login grok` (or `grok login` in a terminal) to sign in."
    install_hint = "Grok Build CLI (grok) is not installed: https://docs.grok.com/build"

    def argv(self) -> list[str]:
        # An update mid-session would replace the binary under it, and a shared
        # leader would outlive pcode. pcode approves every request anyway.
        return [COMMAND, "--no-auto-update", "agent", "--no-leader", "--always-approve", "stdio"]

    def env(self) -> dict[str, str]:
        from pcode.profile_secrets import denied_names, withheld_names

        hidden = SCRUBBED_ENV.union(denied_names(), withheld_names())
        env = {name: value for name, value in os.environ.items() if name not in hidden}
        # pcode has no form to show, so the tool could only fail: ask in text.
        env["GROK_ASK_USER_QUESTION"] = "0"
        return env

    def translator(self) -> Translator:
        return GrokTranslator()

    def system_prompt_meta(self, initialized: dict, text: str) -> dict | None:
        return {"rules": text}

    def phrase(self, text: str) -> str:
        for theirs, ours in PHRASES:
            text = text.replace(theirs, ours)
        return text

    def loads_repo_instructions(self) -> bool:
        return False  # Only in folders the user has told Grok to trust.

    async def steer(self, connection: Connection, session_id: str, blocks: list[dict]) -> bool:
        if any(block.get("type") != "text" for block in blocks):
            return False
        params: dict[str, Any] = {
            "sessionId": session_id,
            "text": "\n".join(block["text"] for block in blocks),
        }
        try:
            await asyncio.wait_for(connection.request("_x.ai/interject", params), INTERJECT_TIMEOUT)
        except AcpError:
            return False  # An older or newer CLI without it: queue a prompt instead.
        except TimeoutError:
            pass  # Slow, not refused: sending it again could deliver it twice.
        return True


GROK = GrokBackend()
