"""Tests for Pcode.app's Browser assistant backend (`pcode --browser-assistant`)."""

import asyncio
import base64
import json
from types import SimpleNamespace

import pytest
from pydantic_ai import ToolReturn
from pydantic_ai.models.function import AgentInfo, DeltaToolCall, FunctionModel

from pcode.browser_assistant import BrowserAssistant, TabScope, scoped_browser_capability, serve

pytestmark = pytest.mark.anyio

EXPECTED_TOOLS = {
    "browser_tabs",
    "browser_navigate",
    "browser_snapshot",
    "browser_find",
    "browser_screenshot",
    "browser_click",
    "browser_type",
    "browser_press",
    "browser_select",
    "browser_check",
    "browser_hover",
    "browser_drag",
    "browser_scroll_to",
    "browser_fill_form",
    "browser_click_at",
    "browser_history",
    "browser_wait_for",
    "browser_scroll",
    "browser_console_logs",
    "browser_network",
    "browser_timeline",
    "browser_request_human",
}


def _tools(capability) -> dict:
    return {tool.__name__: tool for tool in capability.tools}


def _recorder(reply=None):
    calls: list[tuple[str, dict]] = []

    async def request(action, params):
        calls.append((action, params))
        return reply(action, params) if reply else {"ok": True, "tab_id": params.get("tab_id")}

    return calls, request


def test_capability_is_browser_only_and_every_page_tool_needs_a_tab():
    _, request = _recorder()
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    assert set(tools) == EXPECTED_TOOLS
    import inspect

    for name, tool in tools.items():
        parameters = inspect.signature(tool).parameters
        if name == "browser_tabs":
            assert not parameters
        else:
            first = next(iter(parameters.values()))
            assert first.name == "tab_id" and first.default is inspect.Parameter.empty


async def test_out_of_scope_tab_is_refused_without_asking_the_app():
    calls, request = _recorder()
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1", "tab-2"])))
    result = await tools["browser_click"]("tab-9", "@e1")
    assert result.startswith("Error: tab 'tab-9' is not one of the tabs")
    assert "tab-1, tab-2" in result
    assert calls == []


async def test_scoped_tab_is_sent_explicitly_in_canonical_form():
    calls, request = _recorder()
    tools = _tools(scoped_browser_capability(request, TabScope(["Tab-1"])))
    assert await tools["browser_click"](" tab-1 ", "@e3") == "Clicked @e3."
    assert calls == [("click", {"ref": "@e3", "tab_id": "Tab-1"})]


async def test_reply_for_another_tab_is_an_error_not_a_fallthrough():
    _, request = _recorder(lambda action, params: {"ok": True, "tab_id": "tab-other"})
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    result = await tools["browser_snapshot"]("tab-1")
    assert result.startswith("Error: the browser answered for tab 'tab-other'")


async def test_tabs_lists_only_shared_tabs_and_marks_closed_ones():
    reply = {
        "ok": True,
        "tabs": [
            {"id": "tab-1", "title": "Mail", "url": "https://mail.example", "active": True},
            {"id": "tab-secret", "title": "Bank", "url": "https://bank.example"},
        ],
    }
    calls, request = _recorder(lambda action, params: reply)
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1", "tab-2"])))
    listing = await tools["browser_tabs"]()
    assert "Mail" in listing and "tab-2: (closed)" in listing
    assert "Bank" not in listing and "tab-secret" not in listing
    assert calls == [("tabs", {"tab_ids": ["tab-1", "tab-2"]})]


async def test_screenshot_returns_image_for_scoped_tab():
    png = base64.b64encode(b"\x89PNG fake").decode()
    _, request = _recorder(lambda a, p: {"ok": True, "tab_id": p["tab_id"], "png_base64": png})
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    result = await tools["browser_screenshot"]("tab-1")
    assert isinstance(result, ToolReturn)
    assert result.content[0].data == b"\x89PNG fake"


def _text(text):
    return text


def _tool(name, args, call_id="x1"):
    return {0: DeltaToolCall(name=name, json_args=json.dumps(args), tool_call_id=call_id)}


def _script(*responses):
    """A streaming FunctionModel replaying `responses` (`_text` or `_tool`) in order."""
    queue = list(responses)
    seen: list = []

    async def stream(messages, info: AgentInfo):
        seen.append((messages, info))
        yield queue.pop(0)

    return FunctionModel(stream_function=stream), seen


class _Harness:
    """Feeds protocol lines to `serve` and records what it emits."""

    def __init__(self, model, browser=None):
        self.reader = asyncio.StreamReader()
        self.out: list[dict] = []
        self.browser = browser or (
            lambda action, params: {"ok": True, "tab_id": params.get("tab_id")}
        )
        self.model = model

    def send(self, message: dict) -> None:
        self.reader.feed_data((json.dumps(message) + "\n").encode())

    def emit(self, message: dict) -> None:
        json.dumps(message)  # Everything emitted must be JSON.
        self.out.append(message)
        if message["type"] == "browser_action" and self.browser is not None:
            result = self.browser(message["action"], message["params"])
            if result is not None:
                self.send(
                    {"type": "browser_result", "call_id": message["call_id"], "result": result}
                )
        if message["type"] in {"done", "error"} and message.get("turn_id"):
            self.send({"type": "shutdown"})

    async def run(self):
        def resolve(name):
            return SimpleNamespace(model=self.model, settings=None)

        await asyncio.wait_for(serve(self.reader, self.emit, "test:model", resolve), 5)

    def of(self, kind):
        return [m for m in self.out if m["type"] == kind]


async def test_turn_runs_browser_tool_on_scoped_tab_and_streams_answer():
    model, seen = _script(
        _tool("browser_snapshot", {"tab_id": "tab-3"}),
        _text("The page says hi."),
    )
    harness = _Harness(
        model,
        lambda a, p: {"ok": True, "tab_id": p["tab_id"], "url": "https://x", "text": "hi"},
    )
    harness.send({"type": "send", "turn_id": "t1", "text": "Read it", "tab_ids": ["tab-3"]})
    await harness.run()

    assert harness.out[0] == {"type": "ready", "protocol": 1, "model": "test:model"}
    (action,) = harness.of("browser_action")
    assert action["turn_id"] == "t1" and action["action"] == "snapshot"
    assert action["params"] == {"tab_id": "tab-3"}
    (call,) = harness.of("tool_call")
    assert call["name"] == "browser_snapshot" and call["args"] == {"tab_id": "tab-3"}
    (result,) = harness.of("tool_result")
    assert result["ok"] and "URL: https://x" in result["summary"]
    assert harness.of("done") == [
        {"type": "done", "turn_id": "t1", "text": "The page says hi.", "cancelled": False}
    ]
    assert "".join(d["text"] for d in harness.of("text_delta")) == "The page says hi."
    # The model saw only browser tools, and the shared tab ids in its instructions.
    _, info = seen[0]
    assert {tool.name for tool in info.function_tools} == EXPECTED_TOOLS
    assert "`tab-3`" in (info.instructions or "")


async def test_model_naming_unscoped_tab_never_reaches_the_app():
    model, _ = _script(
        _tool("browser_navigate", {"tab_id": "tab-x", "url": "https://e"}),
        _text("Can't."),
    )
    harness = _Harness(model)
    harness.send({"type": "send", "turn_id": "t1", "text": "Go", "tab_ids": ["tab-3"]})
    await harness.run()
    assert harness.of("browser_action") == []
    (result,) = harness.of("tool_result")
    assert not result["ok"] and "not one of the tabs" in result["summary"]


async def test_history_carries_across_turns_and_reset_clears_it():
    model, seen = _script(
        _text("one"),
        _text("two"),
    )
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    await assistant.turn
    assistant.handle({"type": "send", "turn_id": "b", "text": "again", "tab_ids": ["t"]})
    await assistant.turn
    assert len(seen[1][0]) > len(seen[0][0])
    assistant.handle({"type": "reset"})
    assert assistant.history == []


async def test_cancel_abandons_pending_browser_action():
    model, _ = _script(
        _tool("browser_snapshot", {"tab_id": "t"}),
    )
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    for _ in range(100):
        if assistant.pending:
            break
        await asyncio.sleep(0.01)
    (call_id,) = assistant.pending
    assistant.handle({"type": "cancel", "turn_id": "a"})
    await asyncio.gather(assistant.turn, return_exceptions=True)
    assert emitted[-1] == {"type": "done", "turn_id": "a", "text": "", "cancelled": True}
    assert assistant.pending == {} and assistant.turn is None
    # A late result is ignored.
    assistant.handle({"type": "browser_result", "call_id": call_id, "result": {"ok": True}})


async def test_parallel_tool_calls_reach_the_app_one_at_a_time():
    model, _ = _script(
        {
            0: DeltaToolCall("browser_snapshot", json.dumps({"tab_id": "t"}), tool_call_id="a"),
            1: DeltaToolCall("browser_tabs", "{}", tool_call_id="b"),
        },
        _text("done"),
    )
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    answered = 0
    while assistant.turn is not None:
        await asyncio.sleep(0.01)
        assert len(assistant.pending) <= 1
        for call_id in list(assistant.pending):
            assistant.handle({"type": "browser_result", "call_id": call_id, "result": {"ok": True}})
            answered += 1
    assert answered == 2
    assert emitted[-1]["type"] == "done" and emitted[-1]["text"] == "done"


async def test_send_validation_errors():
    emitted: list[dict] = []
    assistant = BrowserAssistant(emitted.append, "m", lambda name: None)
    assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": []})
    assistant.handle({"type": "send", "turn_id": "b", "text": "hi"})
    assistant.handle({"type": "send", "text": "hi", "tab_ids": ["t"]})
    assistant.handle({"type": "bogus"})
    assert [m["type"] for m in emitted] == ["error"] * 4
    assert assistant.turn is None


async def test_ready_reports_unusable_model():
    emitted: list[dict] = []

    def broken(name):
        raise ValueError("Cannot use x: no login")

    BrowserAssistant(emitted.append, "x", broken).ready()
    BrowserAssistant(emitted.append, None, broken).ready()
    assert emitted[0]["error"] == "Cannot use x: no login"
    assert emitted[1]["model"] is None and "error" in emitted[1]


async def test_serve_handles_large_lines_and_bad_json():
    from pcode.browser_assistant import MAX_LINE_BYTES

    reader = asyncio.StreamReader(limit=MAX_LINE_BYTES)
    big = "A" * (5 * 1024 * 1024)
    reader.feed_data(b"not json\n")
    reader.feed_data(
        (
            json.dumps({"type": "browser_result", "call_id": "z", "result": {"png_base64": big}})
            + "\n"
        ).encode()
    )
    reader.feed_eof()
    emitted: list[dict] = []
    await asyncio.wait_for(serve(reader, emitted.append, None), 5)
    assert [m["type"] for m in emitted] == ["ready", "error"]
    assert emitted[1]["message"] == "Invalid JSON."
