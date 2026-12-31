"""`claude:` provider over a scripted stand-in for the Agent SDK client.

`FakeCLI` plays the CLI's side of what pcode relies on (verified against the
bundled CLI 2.1.283): raw stream events, one assistant message per content
block, tool calls made through pcode's real in-process MCP server with the
tool_use id in `_meta`, input written mid-turn joining the next request, and
forks through `resume`. Nothing starts a process or bills a request.
"""

import asyncio
import itertools
import json
import time
import weakref
from contextlib import suppress
from dataclasses import dataclass, field
from pathlib import Path

import anyio
import pytest
from claude_agent_sdk.types import (
    AssistantMessage,
    RateLimitEvent,
    RateLimitInfo,
    ResultMessage,
    StreamEvent,
    SystemMessage,
    TextBlock,
    ToolResultBlock,
    ToolUseBlock,
    UserMessage,
)
from mcp.client.session import ClientSession
from mcp.shared.memory import create_client_server_memory_streams
from pydantic_ai import Agent
from pydantic_ai.messages import (
    DataCapabilityPart,
    ModelRequest,
    ModelResponse,
    TextPart,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.models import ModelRequestParameters

import pcode.claude_sdk as claude
from pcode import claude_notices
from pcode.claude_sdk import resume as claude_resume
from pcode.claude_sdk import session as claude_session
from pcode.claude_sdk import session_pool as claude_pool
from pcode.diagnostics import transient
from pcode.reminders import append_reminder

MODEL = "claude-test-1"
# What the CLI's own web tools answer, in its format (verified with 2.1.285).
WEB_RESULTS = {
    "WebSearch": (
        'Web search results for query: "pcode"\n\n'
        'Links: [{"title":"pcode docs","url":"https://pcode.example/docs"}]\n\n'
        "pcode is a coding agent."
    ),
    "WebFetch": "The page says hello.",
}


@dataclass(kw_only=True)
class BackgroundReport(DataCapabilityPart[str], namespace="pcode_test", tag="report"):
    """A typed part Pydantic AI renders as text for each request, like a worker's report."""


@dataclass
class World:
    """What every fake process shares: the model's scripted replies, and a log."""

    replies: list = field(default_factory=list)
    clients: list = field(default_factory=list)
    missing: set = field(default_factory=set)
    # Status polls that find pcode's server not listed yet, like a real CLI
    # right after `connect`; then how it reports the server ("connected").
    unlisted_polls: int = 0
    server_status: str = "connected"
    ids: itertools.count = field(default_factory=lambda: itertools.count(1))
    # Transcript entries only, so tests can name them; stream events use `ids`.
    uuids: itertools.count = field(default_factory=lambda: itertools.count(1))
    # Plan usage changes the CLI reports at the start of each turn.
    rate_limits: list = field(default_factory=list)
    served: str | None = None  # the model that answers, when not the one asked for


class FakeCLI:
    def __init__(self, options, world: World) -> None:
        self.options = options
        self.world = world
        world.clients.append(self)
        self.session_id = f"session-{len(world.clients)}"
        self.out: asyncio.Queue = asyncio.Queue()
        self.requests: list[list[dict]] = []  # user content of each API request
        self.queued: list[dict] = []
        self.turn: asyncio.Task | None = None
        self.interrupted = False
        self.disconnected = False
        self.mcp: ClientSession | None = None
        self._stop = asyncio.Event()
        self._serving: asyncio.Task | None = None
        self.status_polls = 0
        self.polls_at_first_query: int | None = None

    async def get_mcp_status(self) -> dict:
        self.status_polls += 1
        if self.status_polls <= self.world.unlisted_polls:
            return {"mcpServers": []}
        listed = await self.mcp.list_tools()
        tools = [{"name": tool.name} for tool in listed.tools]
        server = {"name": claude.SERVER, "status": self.world.server_status, "tools": tools}
        return {"mcpServers": [server]}

    async def connect(self) -> None:
        if self.options.resume in self.world.missing:
            raise RuntimeError(f"No conversation found with session ID: {self.options.resume}")
        prompt = Path(self.options.system_prompt["path"])
        assert prompt.stat().st_mode & 0o777 == 0o600
        self.prompt_file, self.system_prompt = prompt, prompt.read_text()
        ready = asyncio.Event()
        self._serving = asyncio.create_task(self._serve(ready))
        await ready.wait()

    async def _serve(self, ready: asyncio.Event) -> None:
        server = self.options.mcp_servers[claude.SERVER]["instance"]
        async with create_client_server_memory_streams() as (client, served):
            async with anyio.create_task_group() as group:
                group.start_soon(
                    server.run, served[0], served[1], server.create_initialization_options()
                )
                async with ClientSession(client[0], client[1]) as session:
                    await session.initialize()
                    self.mcp = session
                    ready.set()
                    await self._stop.wait()
                group.cancel_scope.cancel()

    async def query(self, prompt) -> None:
        if self.polls_at_first_query is None:
            self.polls_at_first_query = self.status_polls
        async for message in prompt:
            content = list(message["message"]["content"])
            if self.turn is not None and not self.turn.done():
                self.queued.extend(content)  # the CLI's queue: joins the next request
            else:
                self.turn = asyncio.create_task(self._run(content))

    async def receive_messages(self):
        while (message := await self.out.get()) is not None:
            yield message

    async def interrupt(self) -> None:
        self.interrupted = True
        if self.turn is not None and not self.turn.done():
            self.turn.cancel()
            with suppress(BaseException):
                await self.turn
            self.out.put_nowait(
                ResultMessage("error_during_execution", 1, 1, True, 1, self.session_id)
            )

    async def disconnect(self) -> None:
        self.disconnected = True
        if self.turn is not None and not self.turn.done():
            self.turn.cancel()
        self._stop.set()
        if self._serving is not None:
            with suppress(BaseException):
                await self._serving
        self.out.put_nowait(None)

    # The model's side

    def _uuid(self) -> str:
        return f"uuid-{next(self.world.uuids)}"

    def _event(self, event: dict) -> None:
        uuid = f"event-{next(self.world.ids)}"
        self.out.put_nowait(StreamEvent(uuid, self.session_id, event))

    async def _run(self, content: list[dict]) -> None:
        self.out.put_nowait(SystemMessage("init", {"session_id": self.session_id}))
        for info in self.world.rate_limits:
            self.out.put_nowait(RateLimitEvent(info, self._uuid(), self.session_id))
        while True:
            self.requests.append(content)
            reply = self.world.replies.pop(0)
            if reply[0] == "die":
                self.out.put_nowait(None)
                return
            if reply[0] == "then":
                # A final message, then a request the CLI makes of its own
                # (a nudge after a thinking-only reply, output-limit recovery).
                await self._stream(reply[1])
                await asyncio.sleep(reply[3] if len(reply) > 3 else 0)
                await self._stream(reply[2], pause=5)  # still generating when retired
                self.out.put_nowait(ResultMessage("success", 1, 1, False, 2, self.session_id))
                return
            if reply[0] == "hang":
                await asyncio.Event().wait()
            if reply[0] == "serial":
                # Calls made one at a time; a refused one is answered by the CLI
                # itself, after pcode has sent every result.
                _, _, tools = await self._stream(reply[1], start_calls=False)
                results = []
                for kind, tool_id, name, arguments in tools:
                    if kind == "refused":
                        block = ToolResultBlock(tool_id, "Invalid input", True)
                        self.out.put_nowait(UserMessage([block], uuid=self._uuid()))
                        results.append((tool_id, "Invalid input", True))
                    else:
                        results.append(await self._call(tool_id, name, arguments))
                content = [
                    {"type": "tool_result", "tool_use_id": i, "content": c, "is_error": e}
                    for i, c, e in results
                ]
                continue
            if reply[0] == "error":
                # As the CLI reports an API error (verified): an assistant
                # message naming its kind, then a "success" result flagged
                # is_error, with the HTTP status only when one came back.
                _, kind, status, *text = reply
                text = text[0] if text else "API Error"
                self.out.put_nowait(
                    AssistantMessage([TextBlock(text)], MODEL, error=kind, uuid=self._uuid())
                )
                self.out.put_nowait(
                    ResultMessage(
                        "success",
                        1,
                        1,
                        True,
                        1,
                        self.session_id,
                        api_error_status=status,
                    )
                )
                return
            calls, refused, tools = await self._stream(reply)
            # The CLI runs its own web tools as soon as the message ends.
            web = [
                (tool_id, WEB_RESULTS[name], False)
                for kind, tool_id, name, _ in tools
                if kind == "web"
            ]
            for tool_id, text, error in web:
                block = ToolResultBlock(tool_id, text, error)
                self.out.put_nowait(UserMessage([block], uuid=self._uuid()))
            if web and not calls:
                content = [
                    {"type": "tool_result", "tool_use_id": i, "content": c, "is_error": e}
                    for i, c, e in web
                ]
                continue
            if refused == ["malformed"]:
                # An unparseable tool_use: no handler call, just a retried request.
                await asyncio.sleep(0.05)
                content = [{"type": "text", "text": "[malformed tool use]"}]
                continue
            if refused:
                # The CLI answering a call itself (a refused input) and going on.
                blocks = [ToolResultBlock(i, "Invalid input", True) for i in refused]
                self.out.put_nowait(UserMessage(blocks, uuid=self._uuid()))
                content = [
                    {"type": "tool_result", "tool_use_id": i, "content": "Invalid input"}
                    for i in refused
                ]
                continue
            if not calls:
                self.out.put_nowait(
                    ResultMessage(
                        "success", 1, 1, False, 1, self.session_id, stop_reason="end_turn"
                    )
                )
                return
            results = await asyncio.gather(*calls)
            self.out.put_nowait(
                UserMessage([ToolResultBlock(i, c, e) for i, c, e in results], uuid=self._uuid())
            )
            content = [
                {"type": "tool_result", "tool_use_id": i, "content": c, "is_error": e}
                for i, c, e in web + list(results)
            ] + self.queued
            self.queued = []

    async def _stream(self, reply, pause: float = 0, start_calls: bool = True):
        self._event(
            {
                "type": "message_start",
                "message": {
                    "id": f"msg_{next(self.world.ids)}",
                    "type": "message",
                    "role": "assistant",
                    "model": self.world.served or MODEL,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": {
                        "input_tokens": 10,
                        "output_tokens": 1,
                        "cache_read_input_tokens": 900,
                        "cache_creation_input_tokens": 20,
                    },
                },
            }
        )
        await asyncio.sleep(pause)
        calls, refused, tools = [], [], []
        for index, block in enumerate(reply):
            if block[0] == "text":
                self._event(
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {"type": "text", "text": ""},
                    }
                )
                self._event(
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {"type": "text_delta", "text": block[1]},
                    }
                )
                self.out.put_nowait(
                    AssistantMessage([TextBlock(block[1])], MODEL, uuid=self._uuid())
                )
            else:
                kind, name, arguments = block
                tool_id = f"toolu_{next(self.world.ids)}"
                # A stray call names the tool without the CLI's prefix, as does
                # a call to one of the CLI's own (web) tools.
                wire = name if kind in ("stray", "web") else f"{claude.TOOL_PREFIX}{name}"
                self._event(
                    {
                        "type": "content_block_start",
                        "index": index,
                        "content_block": {
                            "type": "tool_use",
                            "id": tool_id,
                            "name": wire,
                            "input": {},
                        },
                    }
                )
                self._event(
                    {
                        "type": "content_block_delta",
                        "index": index,
                        "delta": {
                            "type": "input_json_delta",
                            "partial_json": json.dumps(arguments),
                        },
                    }
                )
                self.out.put_nowait(
                    AssistantMessage(
                        [ToolUseBlock(tool_id, wire, arguments)], MODEL, uuid=self._uuid()
                    )
                )
                tools.append((kind, tool_id, name, arguments))
                if not start_calls or kind == "web":
                    pass
                elif kind == "malformed":
                    refused = ["malformed"]
                elif kind in ("refused", "stray"):
                    refused.append(tool_id)
                else:
                    # Like the CLI: the handler is called when the block ends,
                    # before the message does.
                    calls.append(asyncio.create_task(self._call(tool_id, name, arguments)))
                    await asyncio.sleep(0)
            self._event({"type": "content_block_stop", "index": index})
        stop = "tool_use" if tools else "end_turn"
        self._event(
            {
                "type": "message_delta",
                "delta": {"stop_reason": stop, "stop_sequence": None},
                "usage": {"output_tokens": 5},
            }
        )
        self._event({"type": "message_stop"})
        return calls, refused, tools

    async def _call(self, tool_id: str, name: str, arguments: dict):
        result = await self.mcp.call_tool(name, arguments, meta={claude.TOOL_USE_ID: tool_id})
        content = [item.model_dump(mode="json", exclude_none=True) for item in result.content]
        return tool_id, content, bool(result.is_error)


@pytest.fixture(autouse=True)
def plenty_of_memory(monkeypatch):
    """A busy machine must not evict the processes these tests expect to reuse."""
    monkeypatch.setattr(claude_pool, "memory_low", lambda: False)


@pytest.fixture
def world(monkeypatch):
    world = World()
    monkeypatch.setattr(claude_session, "_client_factory", lambda options: FakeCLI(options, world))
    monkeypatch.setattr(claude_pool, "_pools", weakref.WeakKeyDictionary())
    monkeypatch.setattr(claude_pool, "_index", None)
    return world


def make_agent(**kwargs) -> tuple[Agent, list[str]]:
    agent = Agent(claude.claude_model(f"claude:{MODEL}"), instructions="Be terse.", **kwargs)
    calls: list[str] = []

    @agent.tool_plain
    def lookup(key: str) -> str:
        """Look up a value."""
        calls.append(key)
        return f"value-{key}"

    return agent, calls


def restart() -> None:
    """A new pcode process: no live sessions, the index reloaded from disk."""
    claude_pool._index = None


def texts(content: list[dict]) -> list[str]:
    return [block["text"] for block in content if block.get("type") == "text"]


def run(coroutine_function):
    async def main():
        try:
            return await coroutine_function()
        finally:
            await claude.pool().aclose()

    return asyncio.run(main())


def test_tool_rounds_and_turns_share_one_process(world):
    agent, calls = make_agent()
    world.replies = [
        [("text", "Checking."), ("tool", "lookup", {"key": "a"})],
        [("text", "a is value-a")],
        [("text", "still value-a")],
    ]

    async def main():
        first = await agent.run("look up a")
        second = await agent.run("again?", message_history=first.all_messages())
        return first, second

    first, second = run(main)
    assert (first.output, second.output) == ("a is value-a", "still value-a")
    assert calls == ["a"]
    [cli] = world.clients
    # Each request carries only what the process has not seen.
    assert [texts(r) for r in cli.requests] == [["look up a"], [], ["again?"]]
    assert cli.requests[1][0]["type"] == "tool_result"
    assert cli.requests[1][0]["content"] == [{"type": "text", "text": "value-a"}]
    # pcode's own tool names, not the CLI's MCP names.
    call = next(p for p in first.all_messages()[1].parts if isinstance(p, ToolCallPart))
    assert call.tool_name == "lookup"
    assert first.usage.cache_read_tokens == 1800


def test_rate_limit_changes_reach_the_notifier_without_breaking_the_turn(world):
    seen: list[str] = []
    claude_notices.set_notifier(seen.append)
    agent, _ = make_agent()
    world.rate_limits = [
        RateLimitInfo(status="allowed_warning", rate_limit_type="five_hour", utilization=0.9)
    ]
    world.replies = [[("text", "ok")]]
    assert run(lambda: agent.run("hi")).output == "ok"
    assert seen == ["Claude: 90% of 5-hour limit used."]


def test_another_model_answering_is_reported_once(world):
    """An organization that restricts a model gets its default instead, in silence."""
    seen: list[str] = []
    claude_notices.set_model_notifier(seen.append)
    agent, _ = make_agent()
    world.replies = [[("text", "ok")] for _ in range(3)]

    async def main():
        await agent.run("hi")
        world.served = "claude-haiku-5-5"
        await agent.run("hi")
        await agent.run("hi")

    run(main)
    assert len(seen) == 1
    assert f"claude-haiku-5-5, not {MODEL}" in seen[0]


def test_process_runs_pcode_prompt_and_tools_only(world, monkeypatch):
    monkeypatch.delenv("PCODE_CLAUDE_AUTH", raising=False)
    agent, _ = make_agent()
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("hi"))
    options = world.clients[0].options
    assert options.tools == [] and options.setting_sources == []
    assert options.strict_mcp_config and options.allowed_tools == ["mcp__pcode"]
    # Never "auto": managed org hooks can block every prompt in that mode.
    assert options.permission_mode == "default"
    # Passed as a private file, removed with the process, never on argv.
    assert "Be terse." in world.clients[0].system_prompt
    assert not world.clients[0].prompt_file.exists()
    assert options.model == MODEL and options.include_partial_messages
    assert options.extra_args == {"thinking-display": "summarized"}
    # A tool result carrying a screenshot is a single stdout line over 1 MiB.
    assert options.max_buffer_size >= 32 * 1024 * 1024
    # pcode's Anthropic credentials and endpoint never reach the CLI.
    for name in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL"):
        assert options.env[name] == ""
    assert options.env["CLAUDE_CODE_MAX_RETRIES"] == "0"
    # Five-minute cache writes, not the subscription's default hour.
    assert options.env["CLAUDE_CODE_PROMPT_CACHE_TTL"] == "5m"
    # No output ceiling from pcode leaves the CLI's own default.
    assert "CLAUDE_CODE_MAX_OUTPUT_TOKENS" not in options.env
    assert options.stderr is not None  # never onto pcode's terminal


def test_cli_auth_needs_no_config_or_standalone_cli(tmp_path, monkeypatch):
    from pcode.models import claude_code_configured

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("PATH", str(tmp_path))
    monkeypatch.delenv("CLAUDE_CONFIG_DIR", raising=False)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "synthetic-key")
    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "typo")
    assert not claude_code_configured()
    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "cli")
    assert claude_code_configured()


def test_cli_auth_inherits_routes_without_enabling_cli_tools_or_reusing_process(world, monkeypatch):
    from pcode.claude_sdk import LOGIN_ENV

    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "cli")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "synthetic-key")
    monkeypatch.setenv("CLAUDE_CODE_USE_VERTEX", "1")
    agent, _ = make_agent()
    world.replies = [[("text", "ok")], [("text", "ok")]]

    async def main():
        result = await agent.run("hi")
        monkeypatch.delenv("PCODE_CLAUDE_AUTH")
        await agent.run("again", message_history=result.all_messages())

    run(main)
    first, second = world.clients
    # The SDK overlays options.env on os.environ. No secrets in options.
    assert not LOGIN_ENV.keys() & first.options.env.keys()
    assert first.options.env["CLAUDE_CODE_MAX_RETRIES"] == "0"
    assert first.options.setting_sources == [] and first.options.tools == []
    assert first.options.strict_mcp_config
    assert LOGIN_ENV.items() <= second.options.env.items()


def test_output_ceiling_reaches_the_cli(world):
    agent, _ = make_agent()
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("hi", model_settings={"max_tokens": 64_000}))
    assert world.clients[0].options.env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "64000"


def test_missing_extra_hides_the_provider_and_names_the_fix(monkeypatch):
    from pcode import models

    monkeypatch.setattr(models, "claude_code_configured", lambda: True)
    assert "claude" in models.active_providers(None)
    monkeypatch.setattr(models, "claude_sdk_installed", lambda: False)
    assert "claude" not in models.active_providers(None)
    with pytest.raises(ValueError, match=r"optional `claude` extra") as raised:
        claude.claude_model(f"claude:{MODEL}")
    # Failure messages are never echoed, so the hint is matched by type.
    assert claude.failure_hint(RuntimeError("startup failed")) is None
    wrapped = RuntimeError("startup failed")
    wrapped.__cause__ = raised.value
    assert claude.failure_hint(wrapped) == claude.MISSING_SDK


def test_restart_forks_the_transcript_at_the_last_answer(world):
    agent, _ = make_agent()
    world.replies = [[("tool", "lookup", {"key": "a"})], [("text", "done")], [("text", "again")]]
    first = run(lambda: agent.run("look up a"))
    restart()
    run(lambda: agent.run("and now?", message_history=first.all_messages()))
    old, new = world.clients
    assert new.options.resume == old.session_id and new.options.fork_session
    # Entries: tool_use, tool result, final answer. Fork after the answer.
    assert new.options.resume_session_at == "uuid-3"
    assert new.requests == [[{"type": "text", "text": "and now?"}]]


def test_fork_mid_round_sends_results_structured(world):
    agent, calls = make_agent()
    world.replies = [[("tool", "lookup", {"key": "a"})], [("text", "done")], [("text", "resumed")]]
    first = run(lambda: agent.run("look up a"))
    restart()
    # Resume a history that stops after the tool ran, before the model answered.
    history = first.all_messages()[:3]
    assert isinstance(history[-1].parts[0], ToolReturnPart)
    result = run(lambda: agent.run(message_history=history))
    assert result.output == "resumed"
    new = world.clients[1]
    assert new.options.resume_session_at == "uuid-1"  # the tool_use entry
    [content] = new.requests
    assert [block["type"] for block in content] == ["tool_result"]
    assert calls == ["a"]


def test_foreign_history_is_replayed_as_text(world):
    agent, _ = make_agent()
    history = [
        ModelRequest(parts=[UserPromptPart("look up a")]),
        ModelResponse(parts=[ToolCallPart("lookup", {"key": "a"}, tool_call_id="call_1")]),
        ModelRequest(parts=[ToolReturnPart("lookup", "value-a", tool_call_id="call_1")]),
        ModelResponse(parts=[TextPart("a is value-a")]),
    ]
    world.replies = [[("text", "replayed")]]
    result = run(lambda: agent.run("what was a?", message_history=history))
    assert result.output == "replayed"
    [cli] = world.clients
    assert cli.options.resume is None
    [[block]] = cli.requests
    assert block["text"].startswith(claude.REPLAY_INTRO)
    assert '[Called tool mcp__pcode__lookup (id call_1) with {"key": "a"}]' in block["text"]
    assert "[Result of tool call call_1]\nvalue-a" in block["text"]
    assert block["text"].endswith("[User]\nwhat was a?\n</conversation>")
    # System prompt also names the MCP prefix so fresh sessions don't emit bare names.
    assert claude.TOOL_PREFIX in cli.system_prompt


def test_missing_transcript_falls_back_to_replay(world):
    agent, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "two")]]
    first = run(lambda: agent.run("hi"))
    restart()
    world.missing.add(world.clients[0].session_id)
    result = run(lambda: agent.run("again", message_history=first.all_messages()))
    assert result.output == "two"
    # The fork is tried, refused, and replaced by a replay.
    assert [c.options.resume for c in world.clients] == [None, "session-1", None]
    assert world.clients[1].requests == []
    assert texts(world.clients[2].requests[0])[0].startswith(claude.REPLAY_INTRO)


def test_input_written_while_parked_joins_the_tool_results(world):
    from pydantic_ai.capabilities import AbstractCapability

    class Reminder(AbstractCapability):
        """Appends a message beside the tool results, as reminders and steering do."""

        async def before_model_request(self, ctx, request_context):
            last = request_context.messages[-1]
            if any(isinstance(p, ToolReturnPart) for p in last.parts):
                append_reminder(ctx, request_context, "<steer>", "<steer> say hi")
            return request_context

    agent, _ = make_agent(capabilities=[Reminder()])
    world.replies = [[("tool", "lookup", {"key": "a"})], [("text", "hi")]]
    run(lambda: agent.run("look up a"))
    [cli] = world.clients
    assert [block["type"] for block in cli.requests[1]] == ["tool_result", "text"]
    assert texts(cli.requests[1]) == ["<steer> say hi"]


def test_parallel_calls_are_answered_by_one_request(world):
    agent, calls = make_agent()
    world.replies = [
        [("tool", "lookup", {"key": "a"}), ("tool", "lookup", {"key": "b"})],
        [("text", "both")],
    ]
    result = run(lambda: agent.run("look up a and b"))
    assert result.output == "both"
    assert sorted(calls) == ["a", "b"]
    [cli] = world.clients
    assert [b["type"] for b in cli.requests[1]] == ["tool_result", "tool_result"]


def test_settings_change_moves_to_a_resumed_process(world):
    agent, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "two")]]
    first = run(lambda: agent.run("hi"))

    async def again():
        # Same loop and pool, so only the changed effort can force the new process.
        return await agent.run(
            "again",
            message_history=first.all_messages(),
            model_settings={"anthropic_effort": "high"},
        )

    run(again)
    assert world.clients[1].options.effort == "high"
    assert world.clients[1].options.resume == world.clients[0].session_id


def test_a_changed_prompt_forks_with_the_new_prompt_superseding_the_record(world):
    agent, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "two")]]
    first = run(lambda: agent.run("hi"))
    changed = Agent(claude.claude_model(f"claude:{MODEL}"), instructions="Be verbose.")

    run(lambda: changed.run("again", message_history=first.all_messages()))
    fork = world.clients[1]
    assert fork.options.resume == world.clients[0].session_id
    assert "Be verbose." in fork.system_prompt
    # Without it the CLI keeps the transcript's first system prompt ("Be terse.").
    assert fork.options.env["CLAUDE_CODE_HOST_PROMPT_SUPERSEDES_RECORD"] == "1"


def test_a_mid_conversation_system_message_keeps_the_system_prompt(world):
    """Pydantic AI explains such messages in the system prompt, where a late addition
    would make the provider write the whole conversation to its cache again."""
    from pydantic_ai.messages import SystemPromptPart

    agent, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "two")]]

    async def main():
        first = await agent.run("hi")
        note = ModelRequest(parts=[SystemPromptPart("The plan changed.")])
        await agent.run("again", message_history=[*first.all_messages(), note])

    run(main)
    [client] = world.clients
    assert "The plan changed." in str(client.requests[1])


def test_a_side_question_during_a_turn_forks_past_a_background_result(world):
    """Its history is the running turn's: rendered copies of typed parts wouldn't match
    the transcript, and everything after the first would be sent again as text."""
    from types import SimpleNamespace

    from pydantic_ai.messages import OperatorSource

    from pcode.compaction import ContextTracking
    from pcode.turn import TurnContext

    state = TurnContext()
    agent, _ = make_agent(capabilities=[ContextTracking(SimpleNamespace(), state)])
    side, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "two")], [("text", "aside")]]

    async def main():
        first = await agent.run("hi")
        report = ModelRequest(parts=[BackgroundReport(content="done", source=OperatorSource())])
        await agent.run("again", message_history=[*first.all_messages(), report])
        assert "BackgroundReport" in str(state.context_history)
        await side.run("btw?", message_history=state.context_history)

    run(main)
    last = world.clients[-1].requests[-1]
    assert "btw?" in str(last) and "<conversation>" not in str(last)


def test_a_one_off_request_leaves_the_conversations_process_warm(world):
    """A session title asked on the side must not evict the turn's process (idle cap 1)."""
    from pydantic_ai.direct import model_request_stream
    from pydantic_ai.messages import ModelRequest, UserPromptPart

    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    agent, _ = make_agent()
    world.replies = [[("text", "one")], [("text", "A title")], [("text", "two")]]
    one_off = [ModelRequest(parts=[UserPromptPart("name it")], instructions="Title only.")]

    async def main():
        first = await agent.run("hi")
        async with model_request_stream(
            claude.claude_model(f"claude:{MODEL}"),
            one_off,
            model_settings={KEEP_WARM_SETTING: False},
        ) as stream:
            async for _ in stream:
                pass
        title = stream.get()
        await asyncio.sleep(0.05)  # The dropped process closes in a task of its own.
        kept = list(claude.pool().sessions)
        second = await agent.run("again", message_history=first.all_messages())
        return title, kept, second

    title, kept, second = run(main)
    assert title.parts[0].content == "A title" and second.output == "two"
    conversation, side = world.clients
    assert side.disconnected
    assert [session.cli_session_id for session in kept] == [conversation.session_id]
    # The next turn continued the live process: no third process was started.
    assert texts(conversation.requests[-1]) == ["again"]


def test_cancelled_stream_interrupts_before_closing(world):
    model = claude.claude_model(f"claude:{MODEL}")
    world.replies = [[("tool", "lookup", {"key": "a"})]]
    messages = [ModelRequest(parts=[UserPromptPart("hi")])]
    parameters = ModelRequestParameters(function_tools=[lookup_definition()])

    async def main():
        async with model.request_stream(messages, None, parameters) as stream:
            async for _ in stream:
                break  # the user pressed Ctrl+C mid-message
        await asyncio.sleep(0.05)
        return list(claude.pool().sessions)  # run() then closes the pool

    assert run(main) == []
    [cli] = world.clients
    assert cli.interrupted and cli.disconnected


def lookup_definition():
    from pydantic_ai.tools import ToolDefinition

    return ToolDefinition(
        name="lookup",
        description="Look up a value.",
        parameters_json_schema={"type": "object", "properties": {"key": {"type": "string"}}},
    )


def test_api_error_is_an_http_error_with_a_login_hint(world, monkeypatch):
    agent, _ = make_agent()
    world.replies = [("error", "authentication_failed", 401)]
    with pytest.raises(claude.ClaudeHTTPError) as caught:
        run(lambda: agent.run("hi"))
    assert caught.value.status_code == 401
    assert "/login claude" in claude.failure_hint(caught.value)
    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "cli")
    assert "cloud permissions" in claude.failure_hint(caught.value)
    assert not transient(caught.value)


def test_dropped_connection_is_transient_and_the_retry_forks(world):
    agent, _ = make_agent()
    drop = ("error", "server_error", None, "API Error: Connection dropped (ECONNRESET)")
    world.replies = [[("text", "one")], drop, [("text", "three")]]
    first = run(lambda: agent.run("hi"))

    async def twice():
        history = first.all_messages()
        with pytest.raises(claude.ClaudeConnectionError) as caught:
            await agent.run("again", message_history=history)
        assert transient(caught.value)
        assert "no response from Anthropic" in claude.failure_hint(caught.value)
        return await agent.run("again", message_history=history)

    assert run(twice).output == "three"
    # The failed request may sit in that transcript, so the retry forks before it.
    assert world.clients[1].options.resume == world.clients[0].session_id


def test_a_server_error_with_a_status_is_not_retried(world):
    agent, _ = make_agent()
    world.replies = [("error", "server_error", 529, "API Error: 529 Overloaded")]
    with pytest.raises(claude.ClaudeHTTPError) as caught:
        run(lambda: agent.run("hi"))
    # The provider answered: no transport retry, as on pcode's other routes.
    assert caught.value.status_code == 529 and not transient(caught.value)


def test_process_exit_is_transient_and_the_retry_forks(world):
    agent, _ = make_agent()
    world.replies = [[("text", "one")], ("die",), [("text", "three")]]
    first = run(lambda: agent.run("hi"))

    async def twice():
        history = first.all_messages()
        with pytest.raises(claude.ClaudeProcessError) as caught:
            await agent.run("again", message_history=history)
        assert transient(caught.value)
        return await agent.run("again", message_history=history)

    assert run(twice).output == "three"
    # The same (dead) session never serves the retry.
    assert world.clients[2].options.resume == world.clients[0].session_id


def test_cli_answering_a_call_itself_retires_the_session(world):
    agent, calls = make_agent()
    world.replies = [
        [("refused", "lookup", {"key": "a"})],
        [("text", "the stale process carries on")],
        [("text", "after fork")],
    ]
    result = run(lambda: agent.run("look up a"))
    assert result.output == "after fork" and calls == ["a"]
    old, new = world.clients
    # pcode's own result, structured, on a fork at the tool call.
    assert new.options.resume == old.session_id
    assert new.options.resume_session_at == "uuid-1"
    assert new.requests[0][0]["content"] == [{"type": "text", "text": "value-a"}]


def test_the_first_request_waits_for_the_cli_to_list_pcodes_tools(world):
    agent, _ = make_agent()
    world.unlisted_polls = 3
    world.replies = [[("text", "ok")]]
    assert run(lambda: agent.run("hi")).output == "ok"
    [cli] = world.clients
    assert cli.polls_at_first_query == 4


def test_tools_the_cli_never_loads_fail_the_request_for_a_retry(world):
    agent, _ = make_agent()
    world.server_status = "failed"
    with pytest.raises(claude.ClaudeProcessError, match=r"did not load pcode's tools \(failed\)"):
        run(lambda: agent.run("hi"))
    [cli] = world.clients
    assert cli.disconnected and cli.polls_at_first_query is None


def test_a_stray_call_poisons_no_fork_point_even_after_restart(world):
    """A call by pcode's bare name is refused by the CLI, and a transcript holding one
    teaches the model to repeat it: that history is replayed, never resumed."""
    agent, calls = make_agent()
    world.replies = [
        [("text", "hello")],
        [("stray", "lookup", {"key": "a"})],
        [("text", "the stale process carries on")],
        [("text", "after replay")],
        [("text", "healthy fork")],
    ]
    first = run(lambda: agent.run("hi"))

    async def stray():
        return await agent.run("look up a", message_history=first.all_messages())

    second = run(stray)
    assert second.output == "after replay" and calls == ["a"]
    original, stale, replayed = world.clients
    assert stale.options.resume == original.session_id  # the stray was not foreseeable
    assert replayed.options.resume is None  # but nothing before it is forked again
    replayed_text = texts(replayed.requests[0])[0]
    assert replayed_text.startswith(claude.REPLAY_INTRO)
    # Replayed tool calls use the CLI's prefixed name so a stray call never
    # reinforces bare names into a repeat-replay loop.
    assert "[Called tool mcp__pcode__lookup (id " in replayed_text
    assert "[Called tool lookup (id " not in replayed_text

    restart()  # the drop is persisted: no process forks the stray history
    result = run(lambda: agent.run("again", message_history=second.all_messages()))
    assert result.output == "healthy fork"
    assert world.clients[-1].options.resume == replayed.session_id


def test_idle_processes_expire(world, monkeypatch):
    monkeypatch.setattr(claude_pool, "IDLE_SECONDS", 0.05)
    agent, _ = make_agent()
    world.replies = [[("text", "ok")]]

    async def main():
        await agent.run("hi")
        assert len(claude.pool().sessions) == 1
        await asyncio.sleep(0.2)
        return list(claude.pool().sessions)  # run() then closes the pool

    assert run(main) == []
    assert world.clients[0].disconnected


def test_memory_pressure_stops_idle_processes_between_turns(world, monkeypatch):
    monkeypatch.setattr(claude_pool, "PRESSURE_CHECK_SECONDS", 0.05)
    low = False
    monkeypatch.setattr(claude_pool, "memory_low", lambda: low)
    agent, _ = make_agent()
    world.replies = [[("text", "ok")]]

    async def main():
        nonlocal low
        await agent.run("hi")
        await asyncio.sleep(0.15)
        kept = len(claude.pool().sessions)
        low = True
        # Found by the periodic check: no turn ends to trigger a release.
        await asyncio.sleep(0.15)
        return kept, list(claude.pool().sessions)  # run() then closes the pool

    assert run(main) == (1, [])
    assert world.clients[0].disconnected


def test_memory_pressure_releases_parked_processes_too(monkeypatch):
    monkeypatch.setattr(claude_pool, "memory_low", lambda: True)

    async def main():
        pool = claude.SessionPool(claude.ResumeIndex())
        now = time.monotonic()
        sessions = [StubSession(True, now), StubSession(False, now), StubSession(False, now)]
        sessions[2].busy = True  # mid-request: never touched
        pool.sessions = list(sessions)
        pool.release(sessions[1], ok=True)
        await asyncio.gather(*pool._closing)
        return pool.sessions, sessions

    kept, sessions = asyncio.run(main())
    assert kept == [sessions[2]] and sessions[0].closed and sessions[1].closed


def test_idle_minutes_preference_sets_the_expiry(monkeypatch):
    from pcode.preferences import save_preferences

    assert claude_pool._idle_seconds() == claude_pool.IDLE_SECONDS
    save_preferences(claude_idle_minutes="3")
    assert claude_pool._idle_seconds() == 180


def test_a_message_the_cli_starts_itself_never_answers_pcode(world):
    agent, _ = make_agent()
    world.replies = [
        ("then", [("text", "first")], [("text", "unasked")]),
        [("text", "second")],
    ]

    async def main():
        first = await agent.run("one")
        await asyncio.sleep(0.05)  # the CLI's own request lands meanwhile
        second = await agent.run("two", message_history=first.all_messages())
        return first, second

    first, second = run(main)
    assert (first.output, second.output) == ("first", "second")
    old, new = world.clients
    assert old.interrupted  # stopped rather than left generating
    assert new.options.resume == old.session_id
    assert new.requests == [[{"type": "text", "text": "two"}]]


def test_a_call_the_cli_never_parks_forks_with_pcodes_result(world):
    agent, calls = make_agent()
    world.replies = [
        [("malformed", "lookup", {"key": "a"})],
        [("text", "the retried request, unasked")],
        [("text", "after fork")],
    ]
    result = run(lambda: agent.run("look up a"))
    assert result.output == "after fork" and calls == ["a"]
    old, new = world.clients
    assert new.options.resume == old.session_id
    assert new.requests[0][0]["type"] == "tool_result"


def test_a_request_the_cli_starts_while_pcode_waits_is_cut_short(world):
    agent, _ = make_agent()
    # The CLI's own request starts only after pcode has taken the process again.
    world.replies = [
        ("then", [("text", "first")], [("text", "unasked")], 0.3),
        [("text", "second")],
    ]

    async def main():
        first = await agent.run("one")
        started = time.monotonic()
        second = await agent.run("two", message_history=first.all_messages())
        return second, time.monotonic() - started

    second, elapsed = run(main)
    assert second.output == "second"
    assert elapsed < 3  # not the 5 s the unasked message would have taken
    old, new = world.clients
    assert old.interrupted and new.options.resume == old.session_id


def test_a_later_call_the_cli_refuses_fails_the_request_for_a_retry(world):
    agent, calls = make_agent()
    world.replies = [
        ("serial", [("tool", "lookup", {"key": "a"}), ("refused", "lookup", {"key": "b"})]),
        [("text", "the CLI's own history")],
    ]
    with pytest.raises(claude.ClaudeProcessError) as caught:
        run(lambda: agent.run("look up a and b"))
    # Transient, so the runtime retries, and the retry forks.
    assert transient(caught.value)
    assert sorted(calls) == ["a", "b"]
    # Retired; the fake's own continuation has already ended, so no interrupt.
    assert world.clients[0].disconnected


def test_unknown_tool_beside_a_real_call_forks_without_diverging(world):
    """A prefixed call to a tool pcode never offered retires the live process
    immediately, so the next request forks with pcode's own error result instead
    of colliding with the CLI answering the unknown call itself."""
    agent, calls = make_agent()
    world.replies = [
        ("serial", [("tool", "lookup", {"key": "a"}), ("refused", "no_such_tool", {"x": 1})]),
        [("text", "recovered")],
    ]
    result = run(lambda: agent.run("look up a"))
    assert result.output == "recovered" and calls == ["a"]
    old, new = world.clients
    assert old.disconnected
    assert new.options.resume == old.session_id
    # Both results reach the forked CLI as structured tool_result blocks.
    results = {b["tool_use_id"]: b for b in new.requests[0] if b.get("type") == "tool_result"}
    assert len(results) == 2
    assert any("Unknown tool name" in str(b["content"]) for b in results.values())


def test_shutdown_fails_a_waiting_request(world):
    model = claude.claude_model(f"claude:{MODEL}")
    world.replies = [("hang",)]
    messages = [ModelRequest(parts=[UserPromptPart("hi")])]

    async def main():
        async def request():
            async with model.request_stream(messages, None, ModelRequestParameters()) as stream:
                async for _ in stream:
                    pass

        task = asyncio.create_task(request())
        await asyncio.sleep(0.1)
        await claude.shutdown()
        with pytest.raises(claude.ClaudeProcessError, match="stopped"):
            await asyncio.wait_for(task, 2)

    asyncio.run(main())
    assert world.clients[0].disconnected


class StubSession:
    """Just what the pool's bookkeeping reads."""

    def __init__(self, parked: bool, last_used: float, *, keep_warm: bool = True) -> None:
        self.busy = self.dead = False
        self.open_tool_ids = ("t",) if parked else ()
        self.last_used = last_used
        self.keep_warm = keep_warm
        self.closed = False

    async def close(self) -> None:
        self.closed = True


@pytest.mark.parametrize(("saved", "kept_finished"), [(None, 1), ("0", 0), ("3", 3)])
def test_parked_sessions_are_kept_and_finished_ones_capped(saved, kept_finished):
    from pcode.preferences import save_preferences

    if saved is not None:
        save_preferences(claude_idle_processes=saved)

    async def main():
        pool = claude.SessionPool(claude.ResumeIndex())
        now = time.monotonic()
        parked = [StubSession(True, now - age) for age in (6, 5, 4)]
        finished = [StubSession(False, now - age) for age in (4, 3, 2, 1)]
        pool.sessions = [*parked, *finished]
        pool.release(finished[-1], ok=True)
        await asyncio.gather(*pool._closing)
        return pool.sessions, parked, finished

    kept, parked, finished = asyncio.run(main())
    # Delegations cannot evict the parent waiting on them.
    assert all(s in kept for s in parked)
    # The oldest finished ones go first.
    closed = len(finished) - kept_finished
    assert all(s.closed for s in finished[:closed])
    assert finished[closed:] == [s for s in kept if not s.open_tool_ids]


def test_finished_sessions_are_capped_across_the_machine(monkeypatch):
    """Another host's newer idle processes push this pool's oldest out; its parked one stays."""
    import os

    from pcode.claude_sdk import idle_ledger
    from pcode.preferences import save_preferences

    save_preferences(claude_idle_processes="3", claude_idle_total="3")
    other = os.getppid()  # a live pid that is not ours: another host
    directory = idle_ledger._directory()
    directory.mkdir(parents=True)
    for name in ("a", "b"):
        path = directory / f"{other}-{name}"
        path.touch()
        os.utime(path, (time.time() - 1, time.time() - 1))
    dead = directory / "999999999-gone"  # a host that exited without cleaning up
    dead.touch()

    async def main():
        pool = claude.SessionPool(claude.ResumeIndex())
        now = time.monotonic()
        parked = StubSession(True, now - 100)
        finished = [StubSession(False, now - age) for age in (30, 20, 0.5)]
        pool.sessions = [parked, *finished]
        pool.release(finished[-1], ok=True)
        await asyncio.gather(*pool._closing)
        return pool, parked, finished

    pool, parked, finished = asyncio.run(main())
    # Only the newest of ours fits beside the other host's two.
    assert [s.closed for s in finished] == [True, True, False]
    assert parked in pool.sessions
    assert not dead.exists()
    ours = {p.name for p in directory.iterdir() if p.name.startswith(f"{os.getpid()}-")}
    assert ours == {f"{os.getpid()}-{claude_pool._key(finished[-1])}"}

    # One that exits while idle gives its place up at the next check.
    async def died():
        finished[-1].dead = True
        pool._expire()
        await asyncio.gather(*pool._closing)

    asyncio.run(died())
    assert finished[-1].closed and finished[-1] not in pool.sessions
    assert not any(p.name.startswith(f"{os.getpid()}-") for p in directory.iterdir())

    # Stopping a process takes it off the ledger.
    pool.sessions.append(finished[-1])
    claude_pool.idle_ledger.mark(claude_pool._key(finished[-1]), time.time())
    asyncio.run(pool.aclose())
    assert not any(p.name.startswith(f"{os.getpid()}-") for p in directory.iterdir())


def test_shutdown_interrupts_a_parked_turn(world):
    model = claude.claude_model(f"claude:{MODEL}")
    world.replies = [[("tool", "lookup", {"key": "a"})]]
    messages = [ModelRequest(parts=[UserPromptPart("hi")])]
    parameters = ModelRequestParameters(function_tools=[lookup_definition()])

    async def main():
        async with model.request_stream(messages, None, parameters) as stream:
            async for _ in stream:
                pass
        assert len(claude.pool().sessions) == 1  # parked, kept for the result
        await claude.shutdown()

    asyncio.run(main())
    [cli] = world.clients
    assert cli.interrupted and cli.disconnected


def test_history_ending_on_an_answer_is_replayed(world):
    model = claude.claude_model(f"claude:{MODEL}")
    world.replies = [[("text", "continued")]]
    messages = [
        ModelRequest(parts=[UserPromptPart("hi")]),
        ModelResponse(parts=[TextPart("partial")]),
    ]

    async def main():
        async with model.request_stream(messages, None, ModelRequestParameters()) as stream:
            async for _ in stream:
                pass

    run(main)
    [[block]] = world.clients[0].requests
    assert block["text"].endswith("[Assistant]\npartial\n</conversation>")


def test_fallback_workspace_yields_to_the_workers_own(tmp_path):
    from pydantic_ai.models import ModelRequestContext

    model = claude.claude_model(f"claude:{MODEL}")
    parent = claude.ClaudeWorkspace(tmp_path / "parent", fallback=True)
    child = claude.ClaudeWorkspace(tmp_path / "child")

    async def apply(order):
        context = ModelRequestContext(
            model=model, messages=[], model_settings=None, model_request_parameters=None
        )
        for capability in order:
            context = await capability.before_model_request(None, context)
        return context.model_settings[claude.CWD_SETTING]

    child_path = str(tmp_path / "child")
    assert asyncio.run(apply([parent, child])) == child_path
    assert asyncio.run(apply([child, parent])) == child_path
    assert asyncio.run(apply([parent])) == str(tmp_path / "parent")


def test_start_failure_names_the_cli(world, monkeypatch):
    def refuse(options):
        client = FakeCLI(options, world)

        async def connect():
            raise RuntimeError("spawn failed")

        client.connect = connect
        return client

    monkeypatch.setattr(claude_session, "_client_factory", refuse)
    agent, _ = make_agent()
    with pytest.raises(claude.ClaudeStartError, match="could not start: spawn failed"):
        run(lambda: agent.run("hi"))


def test_workspace_capability_sets_the_cli_directory(world, tmp_path):
    agent, _ = make_agent(capabilities=[claude.ClaudeWorkspace(tmp_path)])
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("hi"))
    assert world.clients[0].options.cwd == str(tmp_path)


def test_diagnostics_reuse_only_the_answering_streams_prepared_tools(world, monkeypatch):
    from pydantic_ai.capabilities import AbstractCapability

    from pcode.cache_diagnostics import fingerprint

    observed = []

    class Monitor(AbstractCapability):
        async def after_model_request(self, ctx, *, request_context, response):
            model = request_context.model
            with monkeypatch.context() as patch:
                patch.setattr(model, "prepare_request", lambda *args: pytest.fail("prepared twice"))
                observed.append(fingerprint(request_context, response, 1).tool_names)
            return response

    agent, _ = make_agent(capabilities=[Monitor()])
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("hi"))
    assert observed == [("lookup",)]


@pytest.mark.parametrize("failover", [False, True])
def test_runtime_reset_releases_only_its_own_claude_request_cache(world, failover):
    from pcode.fallback_chains import FailoverModel
    from pcode.live import AgentRuntime

    agent, _ = make_agent()
    model = agent.model
    other = claude.claude_model(f"claude:{MODEL}")
    other._lineage.prepare([{"role": "user", "content": "unrelated"}])
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("first conversation"))
    assert model._lineage._last[0] and model._pcode_prepared_tools
    if failover:
        # The retired conversation may have used a now-inactive fallback.
        primary = claude.claude_model("claude:primary")
        agent = Agent(
            FailoverModel.from_models(
                "chain:test", [("claude:primary", primary), (f"claude:{MODEL}", model)]
            )
        )
    runtime = AgentRuntime(agent)
    try:
        runtime.reset()  # Both /new and /delete keep the agent and reset the runtime.
        assert model._lineage._last == ([], [])
        assert getattr(model, "_pcode_prepared_tools", None) is None
        assert other._lineage._last[0]
    finally:
        runtime.close()


def test_pending_request_cannot_repopulate_reset_lineage(world, monkeypatch):
    agent, _ = make_agent()
    model = agent.model
    original = model._map_message

    async def reset_during_mapping(*args):
        monkeypatch.setattr(model, "_map_message", original)
        mapped = await original(*args)
        model.reset()
        return mapped

    monkeypatch.setattr(model, "_map_message", reset_during_mapping)
    world.replies = [[("text", "ok")]]
    run(lambda: agent.run("earlier conversation"))
    assert model._lineage._last == ([], [])
    assert getattr(model, "_pcode_prepared_tools", None) is None


def test_cached_lineage_matches_cold_replay_across_edits_and_forks(monkeypatch):
    from pcode.claude_sdk import messages

    cache = messages.Lineage()
    args = {"n": 1}
    mapped = [
        {"role": "user", "content": "hi"},
        {"role": "assistant", "content": [{"type": "tool_use", "input": args}]},
    ]
    _, original = cache.prepare(mapped)
    digest = messages._digest
    calls = []

    def count(previous, message):
        calls.append(previous)
        return digest(previous, message)

    monkeypatch.setattr(messages, "_digest", count)
    mapped.append({"role": "user", "content": "later"})
    _, appended = cache.prepare(mapped)
    assert appended[:-1] == original and calls == [original[-1]]
    mapped.append({"role": "user", "content": "reminder"})
    _, merged = cache.prepare(mapped)
    assert merged[:-1] == original and calls == [original[-1]] * 2
    args["n"] = True
    _, changed = cache.prepare(mapped)
    assert changed[1] != original[1] and len(calls) == 4
    for branch in (mapped, mapped[:1], mapped[1:], mapped, []):
        normalized = claude.normalize(branch)
        assert cache.prepare(branch) == (normalized, claude.lineage(normalized))


def test_normalize_merges_turns_and_drops_cache_markers():
    messages = [
        {"role": "user", "content": [{"type": "text", "text": "a", "cache_control": {"x": 1}}]},
        {"role": "user", "content": "b"},
        {"role": "assistant", "content": [{"type": "text", "text": "c"}]},
    ]
    assert claude.normalize(messages) == [
        {"role": "user", "content": [{"type": "text", "text": "a"}, {"type": "text", "text": "b"}]},
        {"role": "assistant", "content": [{"type": "text", "text": "c"}]},
    ]
    chain = claude.lineage(claude.normalize(messages))
    assert len(chain) == 2 and chain != claude.lineage(claude.normalize(messages[1:]))


def test_normalize_encodes_binary_sources_as_stable_base64():
    import io

    def messages():
        # Pydantic AI before 2.82 mapped image bytes to an io.BytesIO the CLI's
        # JSON cannot carry; histories it mapped can still hold one.
        image = {
            "type": "image",
            "source": {"data": io.BytesIO(b"png"), "media_type": "image/png", "type": "base64"},
        }
        return [{"role": "user", "content": [{"type": "text", "text": "look"}, image]}]

    normalized = claude.normalize(messages())
    assert normalized[0]["content"][1]["source"] == {
        "data": "cG5n",
        "media_type": "image/png",
        "type": "base64",
    }
    json.dumps(normalized)
    assert claude.lineage(normalized) == claude.lineage(claude.normalize(messages()))


def test_an_image_a_tool_returned_reaches_claude_code_as_an_image():
    import base64

    from pydantic_ai.messages import (
        BinaryContent,
        ModelRequest,
        ModelResponse,
        ToolCallPart,
        ToolReturnPart,
        UserPromptPart,
    )
    from pydantic_ai.models.anthropic import AnthropicModel
    from pydantic_ai.providers.anthropic import AnthropicProvider

    from pcode.claude_sdk.messages import _mcp_content

    picture = BinaryContent(data=b"\x89PNG\r\n\x1a\n\x00\x01", media_type="image/png")
    history = [
        ModelRequest([UserPromptPart("look at shot.png")]),
        ModelResponse([ToolCallPart("read_file", {"path": "shot.png"}, tool_call_id="t1")]),
        ModelRequest(
            [ToolReturnPart("read_file", ["[shot.png | image/png]\n", picture], tool_call_id="t1")]
        ),
    ]
    # What the CLI receives is what Pydantic AI's own Anthropic mapping builds.
    model = AnthropicModel("claude-test", provider=AnthropicProvider(api_key="synthetic"))
    _, mapped = asyncio.run(model._map_message(history, ModelRequestParameters(), {}))
    [result] = [b for b in claude.normalize(mapped)[-1]["content"] if b["type"] == "tool_result"]
    assert _mcp_content(result) == [
        {"type": "text", "text": "[shot.png | image/png]\n"},
        {
            "type": "image",
            "data": base64.b64encode(picture.data).decode(),
            "mimeType": "image/png",
        },
    ]


def test_replay_keeps_open_results_structured_and_answers_missing_ones():
    delta = [
        {
            "role": "user",
            "content": [
                {"type": "tool_result", "tool_use_id": "t1", "content": "one"},
                {"type": "text", "text": "note"},
            ],
        },
        {"role": "assistant", "content": [{"type": "text", "text": "reply"}]},
        {
            "role": "user",
            "content": [
                {"type": "text", "text": "next"},
                {
                    "type": "image",
                    "source": {"type": "base64", "media_type": "image/png", "data": "x"},
                },
            ],
        },
    ]
    content = claude.replay(delta, ("t1", "t2"))
    assert content[0] == {"type": "tool_result", "tool_use_id": "t1", "content": "one"}
    assert content[1]["tool_use_id"] == "t2" and content[1]["is_error"]
    assert "[User]\nnote" in content[2]["text"] and "[Assistant]\nreply" in content[2]["text"]
    assert content[3]["type"] == "image"


def test_replay_prefixes_only_unprefixed_non_excluded_tools_and_toolless_omits_note():
    from pcode.claude_sdk.model import TOOL_PREFIX_NOTE, ClaudeModel
    from pcode.claude_sdk.web import CLI_WEB_TOOLS

    delta = [
        {
            "role": "assistant",
            "content": [
                {"type": "tool_use", "id": "t1", "name": "shell", "input": {"command": "ls"}},
                {
                    "type": "tool_use",
                    "id": "t2",
                    "name": "mcp__pcode__read_file",
                    "input": {"path": "a"},
                },
                {"type": "tool_use", "id": "t3", "name": "WebSearch", "input": {"query": "q"}},
            ],
        },
        {"role": "user", "content": [{"type": "text", "text": "go"}]},
    ]
    [block] = claude.replay(delta, tool_prefix=claude.TOOL_PREFIX, excluded_tools=CLI_WEB_TOOLS)
    assert "[Called tool mcp__pcode__shell (id t1)" in block["text"]
    assert "[Called tool mcp__pcode__read_file (id t2)" in block["text"]
    assert "mcp__pcode__mcp__pcode__" not in block["text"]
    assert "[Called tool WebSearch (id t3)" in block["text"]

    model = ClaudeModel("claude-opus-5-5", provider=claude.ClaudeProvider())
    toolless = model.session_config("Be brief.", [], {})
    with_tools = model.session_config(
        "Be brief.", [{"name": "shell", "description": "Run", "input_schema": {}}], {}
    )
    assert TOOL_PREFIX_NOTE not in toolless.system_prompt
    assert TOOL_PREFIX_NOTE in with_tools.system_prompt


def test_resume_index_persists_and_prunes(tmp_path, monkeypatch):
    path = tmp_path / "index.jsonl"
    index = claude.ResumeIndex(path)
    point = claude.ForkPoint("s", "u", "/w")
    index.add("k", point)
    index.add("k", point)  # unchanged entries are not rewritten
    assert len(path.read_text().splitlines()) == 1
    reloaded = claude.ResumeIndex(path)
    assert reloaded.get("k") == point
    monkeypatch.setattr(claude_resume, "INDEX_LIMIT", 4)
    for number in range(6):
        index.add(f"k{number}", point)
    pruned = claude.ResumeIndex(path)
    assert pruned.get("k5") == point and pruned.get("k0") is None
    assert len(path.read_text().splitlines()) == 2


def web_agent() -> tuple[Agent, list[str]]:
    from pydantic_ai.capabilities import WebFetch, WebSearch

    return make_agent(capabilities=[WebSearch(local=False), WebFetch(local=False)])


def test_cli_web_tools_fold_into_one_response(world):
    from pydantic_ai.messages import NativeToolCallPart, NativeToolReturnPart

    agent, calls = web_agent()
    world.replies = [
        [
            ("text", "Searching."),
            ("web", "WebSearch", {"query": "pcode"}),
            ("web", "WebFetch", {"url": "https://pcode.example/docs", "prompt": "gist?"}),
        ],
        [("text", "pcode is a coding agent.")],
        [("text", "still a coding agent")],
    ]

    async def main():
        first = await agent.run("what is pcode?")
        second = await agent.run("sure?", message_history=first.all_messages())
        return first, second

    first, second = run(main)
    assert second.output == "still a coding agent"
    [cli] = world.clients  # the CLI's own follow-up never retired the process
    assert cli.options.tools == ["WebFetch", "WebSearch"]
    assert cli.options.allowed_tools == [f"mcp__{claude.SERVER}", "WebFetch", "WebSearch"]
    responses = [m for m in first.all_messages() if isinstance(m, ModelResponse)]
    [response] = responses  # one pcode response for both CLI messages
    kinds = [type(part).__name__ for part in response.parts]
    assert kinds == [
        "TextPart",
        "NativeToolCallPart",
        "NativeToolCallPart",
        "NativeToolReturnPart",
        "NativeToolReturnPart",
        "TextPart",
    ]
    search, fetch = (p for p in response.parts if isinstance(p, NativeToolCallPart))
    assert (search.tool_name, search.args_as_dict()) == ("web_search", {"query": "pcode"})
    assert fetch.tool_name == "web_fetch" and search.provider_name == "claude"
    results = {p.tool_name: p for p in response.parts if isinstance(p, NativeToolReturnPart)}
    [hit] = results["web_search"].content
    assert (hit["title"], hit["url"]) == ("pcode docs", "https://pcode.example/docs")
    assert hit["summary"] == "pcode is a coding agent."
    page = results["web_fetch"].content
    assert page["url"] == "https://pcode.example/docs"
    assert page["content"]["source"]["data"] == "The page says hello."
    # Both requests' usage, counted once each.
    assert response.usage.input_tokens == 2 * (10 + 900 + 20)
    assert response.usage.output_tokens == 10
    assert response.finish_reason == "stop"
    assert calls == []
    # The next turn continued the same process with just the new prompt.
    assert texts(cli.requests[-1]) == ["sure?"]


def test_cli_web_results_beside_a_pcode_call_open_the_next_response(world):
    from pydantic_ai.messages import NativeToolCallPart, NativeToolReturnPart

    agent, calls = web_agent()
    world.replies = [
        [("web", "WebSearch", {"query": "pcode"}), ("tool", "lookup", {"key": "a"})],
        [("text", "found it")],
    ]

    first = run(lambda: agent.run("both"))
    assert first.output == "found it" and calls == ["a"]
    [cli] = world.clients
    [call, answer] = [m for m in first.all_messages() if isinstance(m, ModelResponse)]
    assert not any(isinstance(p, NativeToolReturnPart) for p in call.parts)
    [result] = [p for p in answer.parts if isinstance(p, NativeToolReturnPart)]
    assert result.tool_call_id == next(
        p.tool_call_id for p in call.parts if isinstance(p, NativeToolCallPart)
    )
    # pcode's result and the CLI's own reached the model in one request.
    assert {b["tool_use_id"] for b in cli.requests[-1]} == {
        result.tool_call_id,
        next(p.tool_call_id for p in call.parts if isinstance(p, ToolCallPart)),
    }


@pytest.mark.parametrize(
    "fetch,cli_tools",
    [(None, ["WebSearch"]), ("native", ["WebFetch", "WebSearch"]), ("local", ["WebSearch"])],
)
def test_bundled_web_tools_keep_the_summarizing_fetch_opt_in(
    world, tmp_path, monkeypatch, fetch, cli_tools
):
    from pcode.ext import load_extensions
    from pcode.preferences import save_preferences

    monkeypatch.delenv("EXA_API_KEY", raising=False)
    if fetch:
        save_preferences(web_fetch=fetch)
    agent, _ = make_agent(capabilities=load_extensions(tmp_path).capabilities)
    world.replies = [[("text", "hi")]]
    run(lambda: agent.run("hello"))
    [cli] = world.clients
    assert cli.options.tools == cli_tools
    assert cli.options.allowed_tools == [f"mcp__{claude.SERVER}", *cli_tools]


def test_cli_web_tools_are_off_without_native_tools(world):
    agent, _ = make_agent()
    world.replies = [[("text", "hi")]]
    run(lambda: agent.run("hello"))
    [cli] = world.clients
    assert cli.options.tools == []
    assert cli.options.allowed_tools == [f"mcp__{claude.SERVER}"]


def test_replay_renders_cli_web_blocks():
    delta = [
        {"role": "user", "content": [{"type": "text", "text": "look"}]},
        {
            "role": "assistant",
            "content": [
                {"type": "server_tool_use", "id": "s1", "name": "web_search", "input": {"q": 1}},
                {
                    "type": "web_search_tool_result",
                    "tool_use_id": "s1",
                    "content": [
                        {"type": "web_search_result", "title": "T", "url": "https://u"},
                        {"type": "web_search_result", "url": "", "summary": "About u."},
                    ],
                },
                {
                    "type": "web_fetch_tool_result",
                    "tool_use_id": "s2",
                    "content": {
                        "type": "web_fetch_result",
                        "content": {"type": "document", "source": {"data": "page text"}},
                    },
                },
                {
                    "type": "web_fetch_tool_result",
                    "tool_use_id": "s3",
                    "content": {
                        "type": "web_fetch_tool_result_error",
                        "error_code": "unavailable",
                        "message": "Fetch failed: 503",
                    },
                },
            ],
        },
        {"role": "user", "content": [{"type": "text", "text": "next"}]},
    ]
    [block] = claude.replay(delta)
    assert '[Ran web_search (id s1) with {"q": 1}]' in block["text"]
    assert "T: https://u" in block["text"] and "page text" in block["text"]
    assert "T: https://u\n\nAbout u." in block["text"]
    assert "(error: Fetch failed: 503)" in block["text"]


def test_cli_thinking_is_not_replayed_signed_to_the_api():
    """Binding models (Fable 5.x, the 5.5 family) reject thinking signed under
    the CLI's prompt, so a `/model` switch failed its first request."""
    from pydantic_ai.messages import ModelResponse, ThinkingPart
    from pydantic_ai.models.anthropic import AnthropicModel
    from pydantic_ai.providers.anthropic import AnthropicProvider

    from pcode.claude_sdk.model import ClaudeModel, ClaudeProvider, restamp

    cli = ClaudeModel(MODEL, provider=ClaudeProvider())
    api = AnthropicModel(MODEL, provider=AnthropicProvider(api_key="t"))

    def signed(provider: str, stamp: str | None) -> tuple[ModelResponse, ThinkingPart]:
        part = ThinkingPart("why", signature="sig", provider_name=provider)
        return ModelResponse(parts=[part], provider_name=provider, canonical_system=stamp), part

    fresh = signed("claude", cli._canonical_system_stamp)
    assert not api.accepts_stateless_artifacts(*fresh)
    assert cli.accepts_stateless_artifacts(*fresh)
    # What the CLI took before still goes to it signed: a history saved while
    # this provider claimed Anthropic's system, and the API's own thinking.
    assert cli.accepts_stateless_artifacts(*signed("claude", "anthropic"))
    assert cli.accepts_stateless_artifacts(*signed("anthropic", None))
    assert api.accepts_stateless_artifacts(*signed("anthropic", None))

    # A saved response's own stamp outranks the provider; cleared, it no
    # longer reaches the API signed, and the CLI still takes it.
    saved = signed("claude", "anthropic")
    direct = signed("anthropic", "anthropic")
    restamp([saved[0], direct[0]])
    assert not api.accepts_stateless_artifacts(*saved)
    assert cli.accepts_stateless_artifacts(*saved)
    assert direct[0].canonical_system == "anthropic"


def test_rejected_rate_limit_event_sets_retry_after_on_429(world, monkeypatch):
    from pcode.delegation import rate_limit_wait

    now = 1_700_000_000.0
    monkeypatch.setattr(claude_session.time, "time", lambda: now)
    agent, _ = make_agent()
    world.rate_limits = [
        RateLimitInfo(status="rejected", rate_limit_type="five_hour", resets_at=int(now + 3600))
    ]
    world.replies = [("error", "rate_limit", 429, "Too many requests")]
    with pytest.raises(claude.ClaudeHTTPError) as caught:
        run(lambda: agent.run("hi"))
    assert caught.value.status_code == 429
    assert caught.value.retry_after == 3600.0
    assert rate_limit_wait(caught.value, 0) is None


def test_rejected_rate_limit_event_clamps_past_reset_and_ignores_allowed(world, monkeypatch):
    now = 1_700_000_000.0
    monkeypatch.setattr(claude_session.time, "time", lambda: now)
    agent, _ = make_agent()

    # A reset timestamp already in the past clamps retry_after to 0.0.
    world.rate_limits = [
        RateLimitInfo(status="rejected", rate_limit_type="five_hour", resets_at=int(now - 30))
    ]
    world.replies = [("error", "rate_limit", 429, "Too many requests")]
    with pytest.raises(claude.ClaudeHTTPError) as caught:
        run(lambda: agent.run("hi"))
    assert caught.value.retry_after == 0.0

    # Non-rejected events and rejected windows using allowed overage do not set retry_after.
    for info in (
        RateLimitInfo(status="allowed_warning", resets_at=int(now + 3600)),
        RateLimitInfo(status="rejected", resets_at=int(now + 3600), overage_status="allowed"),
    ):
        world.rate_limits = [info]
        world.replies = [("error", "rate_limit", 429, "Too many requests")]
        with pytest.raises(claude.ClaudeHTTPError) as caught:
            run(lambda: agent.run("hi"))
        assert caught.value.retry_after is None


def test_rejected_rate_limit_resets_at_does_not_leak_past_a_successful_message(world, monkeypatch):
    now = 1_700_000_000.0
    monkeypatch.setattr(claude_session.time, "time", lambda: now)
    agent, _ = make_agent()
    world.rate_limits = [
        RateLimitInfo(status="rejected", rate_limit_type="five_hour", resets_at=int(now + 3600))
    ]
    world.replies = [
        [("tool", "lookup", {"key": "a"})],
        ("error", "rate_limit", 429, "Too many requests"),
    ]
    with pytest.raises(claude.ClaudeHTTPError) as caught:
        run(lambda: agent.run("look up a"))
    assert caught.value.status_code == 429
    assert caught.value.retry_after is None


def test_result_error_clears_captured_resets_at_after_use(monkeypatch):
    now = 1_700_000_000.0
    monkeypatch.setattr(claude_session.time, "time", lambda: now)
    config = claude_session.SessionConfig(MODEL, ".", "Be terse.", "[]")
    session = claude_session.ClaudeSession(config)
    session._rate_limit_resets_at = int(now + 120)
    result = ResultMessage("success", 1, 1, True, 1, "s1", api_error_status=429)

    first = session._result_error(result)
    assert isinstance(first, claude.ClaudeHTTPError) and first.retry_after == 120.0
    assert session._rate_limit_resets_at is None

    second = session._result_error(result)
    assert isinstance(second, claude.ClaudeHTTPError) and second.retry_after is None


def test_keep_warm_false_reuses_process_across_tool_rounds_then_drops_on_finish(world):
    """A worker or /btw with KEEP_WARM_SETTING=False keeps its live process while tools
    run, drops it on the final answer, leaves the main warm process intact, and still
    indexes a fork point for any later follow-up."""
    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    main_agent, _ = make_agent()
    worker_agent, worker_calls = make_agent()
    world.replies = [
        [("text", "main one")],
        [("tool", "lookup", {"key": "a"})],
        [("text", "worker done")],
        [("text", "main two")],
        [("text", "worker follow-up")],
    ]

    async def main():
        first = await main_agent.run("hi")
        worker = await worker_agent.run("check a", model_settings={KEEP_WARM_SETTING: False})
        await asyncio.sleep(0.05)
        kept = list(claude.pool().sessions)
        second = await main_agent.run("again", message_history=first.all_messages())
        follow = await worker_agent.run(
            "more?",
            message_history=worker.all_messages(),
            model_settings={KEEP_WARM_SETTING: False},
        )
        return worker, kept, second, follow

    worker, kept, second, follow = run(main)
    assert worker.output == "worker done" and worker_calls == ["a"]
    assert second.output == "main two" and follow.output == "worker follow-up"
    # Three processes total: main, worker (1 process across both rounds), worker follow-up fork.
    main_cli, worker_cli, follow_cli = world.clients
    assert worker_cli.disconnected
    assert [texts(r) for r in worker_cli.requests] == [["check a"], []]
    assert worker_cli.requests[1][0]["type"] == "tool_result"
    assert [session.cli_session_id for session in kept] == [main_cli.session_id]
    assert texts(main_cli.requests[-1]) == ["again"]
    assert follow_cli.options.resume == worker_cli.session_id and follow_cli.disconnected


def test_cancelled_run_reaps_parked_session_without_touching_parent(world, tmp_path):
    """Ending a run mid-tool drops its own parked CLI process at once without evicting
    an enclosing parent waiting on a delegation."""
    child_cancelled = asyncio.Event()
    parent_agent = Agent(
        claude.claude_model(f"claude:{MODEL}"),
        instructions="Parent.",
        capabilities=[claude.ClaudeWorkspace(tmp_path)],
    )
    child_agent = Agent(
        claude.claude_model(f"claude:{MODEL}"),
        instructions="Child.",
        capabilities=[claude.ClaudeWorkspace(tmp_path, fallback=True, keep_warm=False)],
    )

    @child_agent.tool_plain
    async def block() -> str:
        """Wait until cancelled."""
        await asyncio.Event().wait()
        return "never"

    @parent_agent.tool_plain
    async def run_child() -> str:
        """Delegate to a child that cancels mid-tool."""
        task = asyncio.create_task(child_agent.run("start child"))
        await asyncio.sleep(0.05)
        task.cancel()
        with suppress(asyncio.CancelledError):
            await task
        await asyncio.sleep(0.05)
        child_cancelled.set()
        return "child stopped"

    world.replies = [
        [("tool", "run_child", {})],
        [("tool", "block", {})],
        [("text", "parent done")],
    ]

    async def main():
        result = await parent_agent.run("delegate")
        return result

    result = run(main)
    assert result.output == "parent done" and child_cancelled.is_set()
    parent_cli, child_cli = world.clients
    assert child_cli.interrupted and child_cli.disconnected
    # Parent reused its live parked process after the child was reaped.
    assert len(parent_cli.requests) == 2
    assert parent_cli.requests[1][0]["type"] == "tool_result"


def test_parent_cancelled_while_parked_reaps_its_own_session(world, tmp_path):
    agent = Agent(
        claude.claude_model(f"claude:{MODEL}"),
        instructions="Be terse.",
        capabilities=[claude.ClaudeWorkspace(tmp_path)],
    )
    entered = asyncio.Event()

    @agent.tool_plain
    async def stall() -> str:
        """Hang until cancelled."""
        entered.set()
        await asyncio.Event().wait()
        return "never"

    world.replies = [[("tool", "stall", {})]]

    async def main():
        task = asyncio.create_task(agent.run("wait"))
        await entered.wait()
        assert len(claude.pool().sessions) == 1
        task.cancel()
        with suppress(asyncio.CancelledError):
            await task
        await asyncio.sleep(0.05)
        return list(claude.pool().sessions)

    assert run(main) == []
    [cli] = world.clients
    assert cli.interrupted and cli.disconnected


def test_superseded_parked_sessions_are_dropped_on_fork_and_rewind(world):
    """Forking at a parked tip or rewinding a warm conversation past a parked tool call
    drops the orphaned parked process, while a keep_warm=False side branch does not."""
    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    model = claude.claude_model(f"claude:{MODEL}")
    params = ModelRequestParameters(function_tools=[lookup_definition()])

    async def step(messages, *, settings=None):
        async with model.request_stream(messages, settings, params) as stream:
            async for _ in stream:
                pass
        return stream.get()

    world.replies = [
        [("text", "turn one")],
        [("tool", "lookup", {"key": "a"})],
        [("text", "side answer")],
        [("text", "forked at tip")],
        [("tool", "lookup", {"key": "b"})],
        [("text", "rewound answer")],
    ]

    async def main():
        m0 = [ModelRequest(parts=[UserPromptPart("hi")])]
        r1 = await step(m0)
        settled = [*m0, r1]
        m1 = [*settled, ModelRequest(parts=[UserPromptPart("look up a")])]
        r2 = await step(m1)
        call_a = next(p for p in r2.parts if isinstance(p, ToolCallPart))
        parked_a = claude.pool().sessions[0]

        # A keep_warm=False side branch (/btw on settled_context) must not drop parked_a.
        await step(
            [*settled, ModelRequest(parts=[UserPromptPart("[Side question] why?")])],
            settings={KEEP_WARM_SETTING: False},
        )
        await asyncio.sleep(0.05)
        assert parked_a in claude.pool().sessions and not parked_a.dead

        # Forking at parked_a's tip (changed effort) drops parked_a immediately.
        m2 = [
            *m1,
            r2,
            ModelRequest(
                parts=[ToolReturnPart("lookup", "value-a", tool_call_id=call_a.tool_call_id)]
            ),
        ]
        r3 = await step(m2, settings={"anthropic_effort": "high"})
        await asyncio.sleep(0.05)
        assert parked_a not in claude.pool().sessions

        # Now park on a new tool call, then rewind with a warm turn from `settled`.
        m3 = [*m2, r3, ModelRequest(parts=[UserPromptPart("look up b")])]
        await step(m3, settings={"anthropic_effort": "high"})
        parked_b = next(s for s in claude.pool().sessions if s.open_tool_ids)
        await step([*settled, ModelRequest(parts=[UserPromptPart("actually do something else")])])
        await asyncio.sleep(0.05)
        assert parked_b not in claude.pool().sessions
        return parked_a, parked_b

    run(main)
    main_cli, side_cli, tip_fork_cli, rewind_cli = world.clients
    assert main_cli.interrupted and main_cli.disconnected
    assert side_cli.disconnected
    assert tip_fork_cli.interrupted and tip_fork_cli.disconnected
    assert rewind_cli.requests


def test_parked_sessions_are_capped_at_max_parked_sessions():
    async def main():
        pool = claude.SessionPool(claude.ResumeIndex())
        now = time.monotonic()
        total_parked = claude_pool.MAX_PARKED_SESSIONS + 2
        parked = [StubSession(True, now - (total_parked - i)) for i in range(total_parked)]
        finished = [StubSession(False, now - 2), StubSession(False, now - 1)]
        pool.sessions = [*parked, *finished]
        pool.release(finished[-1], ok=True)
        await asyncio.gather(*pool._closing)
        return pool.sessions, parked, finished

    kept, parked, finished = asyncio.run(main())
    # Oldest parked sessions beyond MAX_PARKED_SESSIONS are dropped; newest stay.
    assert [s.closed for s in parked] == [True, True, False, False, False, False]
    assert parked[2:] == [s for s in kept if s.open_tool_ids]
    # Finished cap still applies independently.
    assert [s.closed for s in finished] == [True, False]


def test_parked_eviction_drops_keep_warm_false_workers_before_older_parent():
    async def main():
        pool = claude.SessionPool(claude.ResumeIndex())
        now = time.monotonic()
        # Parent parked first (oldest last_used), followed by MAX_PARKED_SESSIONS + 1 workers.
        parent = StubSession(True, now - 100, keep_warm=True)
        workers = [
            StubSession(True, now - (10 - i), keep_warm=False)
            for i in range(claude_pool.MAX_PARKED_SESSIONS + 1)
        ]
        finished = StubSession(False, now)
        pool.sessions = [parent, *workers, finished]
        pool.release(finished, ok=True)
        await asyncio.gather(*pool._closing)
        return parent, workers

    parent, workers = asyncio.run(main())
    # Two sessions must be evicted; both come from the oldest keep_warm=False workers,
    # never the older keep_warm=True parent.
    assert parent.closed is False
    assert [w.closed for w in workers] == [
        True,
        True,
        *([False] * (claude_pool.MAX_PARKED_SESSIONS - 1)),
    ]


def test_workspace_keep_warm_false_binds_context_without_leaking_settings(tmp_path):
    from types import SimpleNamespace

    from pydantic_ai.models import ModelRequestContext

    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    claude_m = claude.claude_model(f"claude:{MODEL}")
    other_m = SimpleNamespace(system="antigravity")
    parent = claude.ClaudeWorkspace(tmp_path / "parent", fallback=True, keep_warm=False)
    child = claude.ClaudeWorkspace(tmp_path / "child")

    async def apply(model, order):
        context = ModelRequestContext(
            model=model, messages=[], model_settings=None, model_request_parameters=None
        )
        for capability in order:
            context = await capability.before_model_request(None, context)
        return context.model_settings or {}

    async def check_wrap(order):
        seen: list[tuple[str | None, bool]] = []
        run_ctx = SimpleNamespace(run_id="worker-run-1")
        req_ctx = ModelRequestContext(
            model=claude_m, messages=[], model_settings=None, model_request_parameters=None
        )

        async def leaf(_rc):
            seen.append((claude_pool.current_run_id(), claude_pool.current_keep_warm()))
            return "ok"

        handler = leaf
        for cap in reversed(order):
            prev = handler

            async def wrapped(rc, _cap=cap, _prev=prev):
                return await _cap.wrap_model_request(run_ctx, request_context=rc, handler=_prev)

            handler = wrapped

        assert await handler(req_ctx) == "ok"
        assert claude_pool.current_run_id() is None
        assert claude_pool.current_keep_warm() is True
        return seen

    for order in ([parent, child], [child, parent]):
        claude_settings = asyncio.run(apply(claude_m, order))
        assert claude_settings[claude.CWD_SETTING] == str(tmp_path / "child")
        assert KEEP_WARM_SETTING not in claude_settings

        other_settings = asyncio.run(apply(other_m, order))
        assert other_settings[claude.CWD_SETTING] == str(tmp_path / "child")
        assert KEEP_WARM_SETTING not in other_settings

        assert asyncio.run(check_wrap(order)) == [("worker-run-1", False)]
        # Applying get_wrapper_model in either order wraps once for keep_warm=False.
        wrapped_model = claude_m
        for cap in order:
            wrapped_model = cap.get_wrapper_model(wrapped_model) or wrapped_model
        assert wrapped_model is not claude_m


def test_delegation_wires_keep_warm_false_for_workers(tmp_path):
    from pcode.agent import create_coder, create_conductor_capabilities
    from pcode.isolated_delegation import WorkspaceSubAgents

    for factory in (create_coder, create_conductor_capabilities):
        combined = factory(tmp_path)
        sub_agents = next(c for c in combined.capabilities if isinstance(c, WorkspaceSubAgents))
        shared_ws = [
            c for c in sub_agents.shared_capabilities if isinstance(c, claude.ClaudeWorkspace)
        ]
        assert len(shared_ws) == 1
        assert shared_ws[0].fallback is True and shared_ws[0].keep_warm is False
        main_ws = [c for c in combined.capabilities if isinstance(c, claude.ClaudeWorkspace)]
        assert len(main_ws) == 1 and main_ws[0].keep_warm is True

    # Workflow / non-delegating worker coders explicitly opt out of keep_warm.
    workflow_coder = create_coder(tmp_path, delegation=False, keep_warm=False)
    workflow_ws = [c for c in workflow_coder.capabilities if isinstance(c, claude.ClaudeWorkspace)]
    assert len(workflow_ws) == 1 and workflow_ws[0].keep_warm is False


def test_same_run_fresh_checkout_drops_previous_parked_session(world):
    """Mid-run compaction opens a fresh session with no shared hashes; the run's old
    parked session is still dropped immediately instead of lingering."""
    from types import SimpleNamespace

    model = claude.claude_model(f"claude:{MODEL}")
    params = ModelRequestParameters(function_tools=[lookup_definition()])
    run_ctx = SimpleNamespace(run_id="run-compact-1")
    world.replies = [[("tool", "lookup", {"key": "a"})], [("text", "compacted answer")]]

    async def main():
        async with model.request_stream(
            [ModelRequest(parts=[UserPromptPart("before compaction")])],
            None,
            params,
            run_context=run_ctx,
        ) as stream:
            async for _ in stream:
                pass
        [parked] = claude.pool().sessions
        assert parked.open_tool_ids

        # Fresh compacted history in the same run: no shared hashes, different session.
        async with model.request_stream(
            [ModelRequest(parts=[UserPromptPart("compacted summary")])],
            None,
            params,
            run_context=run_ctx,
        ) as stream:
            async for _ in stream:
                pass
        await asyncio.sleep(0.05)
        return parked, list(claude.pool().sessions)

    parked, remaining = run(main)
    assert parked not in remaining
    old_cli, new_cli = world.clients
    assert old_cli.interrupted and old_cli.disconnected
    assert new_cli.options.resume is None


@pytest.mark.parametrize("streamed", [False, True])
def test_nested_advisor_model_call_in_tool_does_not_drop_parent_parked_cli(
    world, tmp_path, streamed
):
    """A nested `Agent(claude_model).run(...)` (like the local advisor) inside a parent
    tool call must not inherit the parent's run_id or drop the parent's parked CLI."""
    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    parent_agent = Agent(
        claude.claude_model(f"claude:{MODEL}"),
        instructions="Parent.",
        capabilities=[claude.ClaudeWorkspace(tmp_path)],
    )
    advisor_agent = Agent(
        claude.claude_model(f"claude:{MODEL}"),
        instructions="Advisor.",
    )
    observed_in_tool: list[tuple[str | None, bool]] = []

    @parent_agent.tool_plain
    async def consult_advisor() -> str:
        """Run a nested claude model request without ClaudeWorkspace."""
        observed_in_tool.append((claude_pool.current_run_id(), claude_pool.current_keep_warm()))
        advice = await advisor_agent.run(
            "check approach", model_settings={KEEP_WARM_SETTING: False}
        )
        return advice.output

    world.replies = [
        [("tool", "consult_advisor", {})],
        [("text", "looks good")],
        [("text", "parent finished")],
    ]

    async def main():
        if streamed:
            output = None
            async with parent_agent.run_stream_events("start") as events:
                async for event in events:
                    if getattr(event, "event_kind", None) == "agent_run_result":
                        output = event.result.output
        else:
            output = (await parent_agent.run("start")).output
        await asyncio.sleep(0.05)
        parent_cli, advisor_cli = world.clients
        return (
            output,
            parent_cli.interrupted,
            parent_cli.disconnected,
            advisor_cli.disconnected,
            list(claude.pool().sessions),
        )

    output, parent_interrupted, parent_disconnected, advisor_disconnected, remaining = run(main)
    assert output == "parent finished"
    assert observed_in_tool == [(None, True)]
    # Two CLIs total: parent reused its parked process across the advisor call and stayed warm.
    parent_cli, _advisor_cli = world.clients
    assert not parent_interrupted and not parent_disconnected
    assert advisor_disconnected
    assert [s.cli_session_id for s in remaining] == [parent_cli.session_id]
    assert len(parent_cli.requests) == 2
    assert parent_cli.requests[1][0]["type"] == "tool_result"


def test_main_fork_does_not_drop_concurrent_aside_parked_on_tool(world):
    """A concurrent `/btw` aside parked on a tool call has its own `owner_run_id`, so a
    main-turn fork from their shared history prefix must not kill the aside's CLI."""
    from types import SimpleNamespace

    from pcode.claude_sdk.model import KEEP_WARM_SETTING

    model = claude.claude_model(f"claude:{MODEL}")
    params = ModelRequestParameters(function_tools=[lookup_definition()])

    async def step(messages, *, run_id: str, settings=None):
        run_ctx = SimpleNamespace(run_id=run_id)
        async with model.request_stream(messages, settings, params, run_context=run_ctx) as stream:
            async for _ in stream:
                pass
        return stream.get()

    world.replies = [
        [("text", "settled answer")],
        [("text", "later main answer")],
        [("tool", "lookup", {"key": "aside"})],
        [("text", "main forked answer")],
        [("text", "aside finished")],
    ]

    async def main():
        m0 = [ModelRequest(parts=[UserPromptPart("hi")])]
        r0 = await step(m0, run_id="main-1")
        settled = [*m0, r0]
        # Advance main's live CLI past `settled` so the aside forks onto its own CLI.
        await step(
            [*settled, ModelRequest(parts=[UserPromptPart("continue main")])], run_id="main-1"
        )

        # Concurrent /btw aside forks from `settled` and parks on a tool call.
        aside_m1 = [*settled, ModelRequest(parts=[UserPromptPart("[Side question] check?")])]
        aside_r1 = await step(aside_m1, run_id="aside-1", settings={KEEP_WARM_SETTING: False})
        aside_call = next(p for p in aside_r1.parts if isinstance(p, ToolCallPart))
        aside_parked = next(s for s in claude.pool().sessions if s.owner_run_id == "aside-1")

        # Main turn forks from `settled` (non-live route, keep_warm=True, shared prefix `settled`).
        await step(
            [*settled, ModelRequest(parts=[UserPromptPart("new main branch")])],
            run_id="main-2",
        )
        await asyncio.sleep(0.05)
        assert aside_parked in claude.pool().sessions and not aside_parked.dead

        # Aside continues cleanly on its own live parked CLI, then disconnects on finish.
        aside_m2 = [
            *aside_m1,
            aside_r1,
            ModelRequest(
                parts=[ToolReturnPart("lookup", "aside-val", tool_call_id=aside_call.tool_call_id)]
            ),
        ]
        aside_r2 = await step(aside_m2, run_id="aside-1", settings={KEEP_WARM_SETTING: False})
        await asyncio.sleep(0.05)
        _main1_cli, aside_cli, _main2_cli = world.clients
        return aside_r2, aside_cli.interrupted, aside_cli.disconnected

    aside_r2, aside_interrupted, aside_disconnected = run(main)
    assert any(isinstance(p, TextPart) and p.content == "aside finished" for p in aside_r2.parts)
    _main1_cli, aside_cli, _main2_cli = world.clients
    assert not aside_interrupted
    assert aside_disconnected
    assert len(aside_cli.requests) == 2
    assert aside_cli.requests[1][0]["type"] == "tool_result"


@pytest.mark.parametrize("capability", ["workspace", "aside"])
@pytest.mark.parametrize("streamed", [False, True])
@pytest.mark.parametrize("shape", ["mixed_failover", "wrapped_failover"])
def test_mixed_failover_and_wrapper_model_keep_warm_false_without_leaking_settings(
    world, tmp_path, capability, streamed, shape
):
    """Mixed `FailoverModel([failing_non_claude, claude])` and
    `WrapperModel(FailoverModel([claude]))` drop the `claude` CLI on finish under
    `ClaudeWorkspace(keep_warm=False)` and `AsideGuard`, in both `run()` and
    `run_stream_events()`, without leaking `KEEP_WARM_SETTING`."""
    from contextlib import asynccontextmanager

    from pydantic_ai.exceptions import ModelHTTPError
    from pydantic_ai.models import Model
    from pydantic_ai.models.wrapper import WrapperModel

    from pcode.aside_guard import AsideGuard
    from pcode.claude_sdk.workspace import KEEP_WARM_SETTING
    from pcode.fallback_chains import FailoverModel

    primary_settings: list[dict] = []

    class FailingNonClaudeModel(Model):
        @property
        def model_name(self) -> str:
            return "fake-primary"

        @property
        def system(self) -> str:
            return "openai"

        async def request(self, messages, model_settings, model_request_parameters):
            primary_settings.append(dict(model_settings or {}))
            raise ModelHTTPError(503, self.model_name, body={"error": "unavailable"})

        @asynccontextmanager
        async def request_stream(
            self, messages, model_settings, model_request_parameters, run_context=None
        ):
            primary_settings.append(dict(model_settings or {}))
            raise ModelHTTPError(503, self.model_name, body={"error": "unavailable"})
            yield  # pragma: no cover

    claude_m = claude.claude_model(f"claude:{MODEL}")
    if shape == "mixed_failover":
        model: Model = FailoverModel.from_models(
            "chain:mixed",
            [("openai:fake-primary", FailingNonClaudeModel()), (f"claude:{MODEL}", claude_m)],
        )
    else:
        inner = FailoverModel.from_models("chain:claude", [(f"claude:{MODEL}", claude_m)])
        model = WrapperModel(inner)

    caps = (
        [claude.ClaudeWorkspace(tmp_path, keep_warm=False)]
        if capability == "workspace"
        else [claude.ClaudeWorkspace(tmp_path), AsideGuard()]
    )
    agent = Agent(model, instructions="Be terse.", capabilities=caps)
    world.replies = [[("text", "fallback ok")]]

    async def main():
        if streamed:
            output = None
            async with agent.run_stream_events("hello") as events:
                async for event in events:
                    if getattr(event, "event_kind", None) == "agent_run_result":
                        output = event.result.output
        else:
            output = (await agent.run("hello")).output
        await asyncio.sleep(0.05)
        [cli] = world.clients
        return output, list(claude.pool().sessions), cli.disconnected

    output, remaining, cli_disconnected = run(main)
    assert output == "fallback ok"
    assert remaining == []
    assert cli_disconnected
    if shape == "mixed_failover":
        assert len(primary_settings) == 1
        assert KEEP_WARM_SETTING not in primary_settings[0]


def test_compaction_summarize_opts_out_of_keep_warm_and_parent_run_id(world):
    """`compaction.summarize()` must drop its `claude:` summary CLI on finish and not
    inherit an enclosing parent `run_id`."""
    from types import SimpleNamespace

    from pcode.compaction import summarize

    model = claude.claude_model(f"claude:{MODEL}")
    params = ModelRequestParameters(function_tools=[lookup_definition()])
    # Short first turn + bulky middle turns exceeding `keep` (`window // 8 = 1000` tokens).
    history = [
        ModelRequest(parts=[UserPromptPart("start")]),
        ModelResponse(parts=[TextPart("ok")]),
        ModelRequest(parts=[UserPromptPart("x" * 10_000)]),
        ModelResponse(parts=[TextPart("y" * 10_000)]),
        ModelRequest(parts=[UserPromptPart("next")]),
        ModelResponse(parts=[TextPart("done")]),
    ]
    world.replies = [
        [("tool", "lookup", {"key": "a"})],
        [("text", "## Goal and constraints\nCompact summary.")],
    ]

    async def main():
        # Park a parent CLI under parent-run-99 first.
        async with model.request_stream(
            [ModelRequest(parts=[UserPromptPart("parent turn")])],
            None,
            params,
            run_context=SimpleNamespace(run_id="parent-run-99"),
        ) as stream:
            async for _ in stream:
                pass
        [parent_parked] = claude.pool().sessions
        assert parent_parked.owner_run_id == "parent-run-99"

        token = claude_pool.bind_run("parent-run-99")
        try:
            result = await summarize(history, model=model, window=8_000)
        finally:
            claude_pool.unbind_run(token)
        await asyncio.sleep(0.05)
        parent_cli, summary_cli = world.clients
        return (
            result,
            parent_parked,
            list(claude.pool().sessions),
            parent_cli.interrupted,
            parent_cli.disconnected,
            summary_cli.disconnected,
        )

    (
        result,
        parent_parked,
        remaining,
        parent_interrupted,
        parent_disconnected,
        summary_disconnected,
    ) = run(main)
    assert result.changed is True
    assert remaining == [parent_parked]
    assert not parent_interrupted and not parent_disconnected
    assert summary_disconnected


RECORD = "<compaction><summary>The assistant looked up a.</summary></compaction>"


async def in_context_compaction(history):
    """Compact `history` as automatic compaction would on the conversation's `claude:` model."""
    from types import SimpleNamespace

    from pydantic_ai import RunContext
    from pydantic_ai.usage import RunUsage

    from pcode.compaction import compact_in_context

    model = claude.claude_model(f"claude:{MODEL}")
    request = SimpleNamespace(
        model=model,
        model_settings=None,
        model_request_parameters=ModelRequestParameters(function_tools=[lookup_definition()]),
    )
    ctx = RunContext(deps=None, model=model, usage=RunUsage())
    return await compact_in_context(ctx, request, history, usage=RunUsage())


def long_claude_history(world):
    """A turn whose newest step is a second tool call, after a long first result."""
    agent = Agent(claude.claude_model(f"claude:{MODEL}"), instructions="Be terse.")

    @agent.tool_plain
    def lookup(key: str) -> str:
        """Look up a value."""
        return f"value-{key} " * 4_000

    world.replies = [
        [("tool", "lookup", {"key": "a"})],
        [("tool", "lookup", {"key": "b"})],
        [("text", "done")],
    ]
    return run(lambda: agent.run("look up a, then b")).all_messages()[:5]


def test_in_context_compaction_forks_the_transcript(world):
    history = long_claude_history(world)
    restart()
    world.replies = [[("text", RECORD)]]
    result = run(lambda: in_context_compaction(history))
    assert result is not None and result.changed
    # Only the newest step stays word for word.
    assert "value-a" not in str(result.messages) and "value-b" in str(result.messages)
    old, fork = world.clients
    assert fork.options.resume == old.session_id and fork.options.fork_session
    # Results stay structured, with the instruction beside them: nothing is replayed.
    [content] = fork.requests
    assert [block["type"] for block in content] == ["tool_result", "text"]
    assert "<summary>" in content[1]["text"] and "<conversation>" not in content[1]["text"]
    assert fork.disconnected


@pytest.mark.parametrize("reason", ["never recorded", "transcript gone"])
def test_in_context_compaction_never_replays_a_history_it_cannot_fork(world, reason):
    history = long_claude_history(world)
    restart()
    if reason == "never recorded":
        claude_pool._index = claude_pool.ResumeIndex(Path("/nonexistent/index.jsonl"))
    else:
        world.missing = {world.clients[0].session_id}
    world.replies = [[("text", RECORD)]]
    assert run(lambda: in_context_compaction(history)) is None
    assert all(client.requests == [] for client in world.clients[1:])


@pytest.mark.parametrize("tool", ["tool", "stray"])
def test_a_compaction_fork_answering_with_a_tool_call_leaves_nothing_behind(world, tool):
    history = long_claude_history(world)
    restart()
    world.replies = [[(tool, "lookup", {"key": "c"})], [("text", "no record")]]

    async def compact():
        known = dict(claude.pool().index._entries)
        result = await in_context_compaction(history)
        # No process waits for the call, and the history can still be forked.
        return (
            result,
            list(claude.pool().sessions),
            known.items() <= claude.pool().index._entries.items(),
        )

    result, sessions, forkable = run(compact)
    assert result is None and sessions == [] and forkable
