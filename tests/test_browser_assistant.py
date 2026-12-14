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
    "browser_resize_viewport",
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


async def test_resize_viewport_sends_a_preset_or_a_size_and_refuses_mixes():
    message = "Viewport set to Mobile 390×844."
    calls, request = _recorder(lambda a, p: {"ok": True, "tab_id": p["tab_id"], "message": message})
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    resize = tools["browser_resize_viewport"]
    assert await resize("tab-1", preset="mobile") == message
    await resize("tab-1", width=500, height=700)
    assert calls == [
        ("resize_viewport", {"preset": "mobile", "tab_id": "tab-1"}),
        ("resize_viewport", {"width": 500, "height": 700, "tab_id": "tab-1"}),
    ]
    assert (await resize("tab-1", preset="mobile", width=500)).startswith("Error:")
    assert (await resize("tab-1", width=500)).startswith("Error:")
    assert len(calls) == 2


async def test_screenshot_viewport_resizes_first_and_says_it_stays():
    png = base64.b64encode(b"png").decode()
    calls, request = _recorder(
        lambda a, p: {
            "ok": True,
            "tab_id": p["tab_id"],
            "png_base64": png,
            "message": "Viewport set to Tablet 820×1180. The viewport stays set.",
        }
    )
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    result = await tools["browser_screenshot"]("tab-1", viewport="tablet")
    assert calls == [("screenshot", {"viewport": "tablet", "tab_id": "tab-1"})]
    assert "Tablet 820×1180" in result.return_value
    assert "stays set" in result.return_value
    await tools["browser_screenshot"]("tab-1", viewport={"width": 600, "height": 900})
    assert calls[1] == (
        "screenshot",
        {"viewport": {"width": 600, "height": 900}, "tab_id": "tab-1"},
    )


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

    assert harness.out[0] == {"type": "ready", "protocol": 2, "model": "test:model"}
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
    await assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    await assistant.turn
    await assistant.handle({"type": "send", "turn_id": "b", "text": "again", "tab_ids": ["t"]})
    await assistant.turn
    assert len(seen[1][0]) > len(seen[0][0])
    await assistant.handle({"type": "reset"})
    assert assistant.history == []


async def test_cancel_abandons_pending_browser_action():
    model, _ = _script(
        _tool("browser_snapshot", {"tab_id": "t"}),
    )
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    await assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    for _ in range(100):
        if assistant.pending:
            break
        await asyncio.sleep(0.01)
    (call_id,) = assistant.pending
    await assistant.handle({"type": "cancel", "turn_id": "a"})
    assert emitted[-1] == {"type": "done", "turn_id": "a", "text": "", "cancelled": True}
    assert assistant.pending == {} and assistant.turn is None
    # A late result is ignored.
    await assistant.handle({"type": "browser_result", "call_id": call_id, "result": {"ok": True}})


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
    await assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": ["t"]})
    answered = 0
    while assistant.turn is not None:
        await asyncio.sleep(0.01)
        assert len(assistant.pending) <= 1
        for call_id in list(assistant.pending):
            await assistant.handle(
                {"type": "browser_result", "call_id": call_id, "result": {"ok": True}}
            )
            answered += 1
    assert answered == 2
    assert emitted[-1]["type"] == "done" and emitted[-1]["text"] == "done"


async def test_send_validation_errors():
    emitted: list[dict] = []
    assistant = BrowserAssistant(emitted.append, "m", lambda name: None)
    await assistant.handle({"type": "send", "turn_id": "a", "text": "hi", "tab_ids": []})
    await assistant.handle({"type": "send", "turn_id": "b", "text": "hi"})
    await assistant.handle({"type": "send", "text": "hi", "tab_ids": ["t"]})
    await assistant.handle({"type": "bogus"})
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


@pytest.mark.parametrize(
    "spec",
    [
        "antigravity:gemini-4-neon",
        " antigravity:gemini-4-neon ",
        "ANTIGRAVITY:gemini-4-neon",
        "antigravity@default:gemini-4-neon",
        "antigravity@*:gemini-4-neon",
    ],
)
def test_resolve_model_rejects_antigravity_specs_before_side_model(monkeypatch, spec):
    from pcode import agent
    from pcode.browser_assistant import _resolve_model

    called = False

    def fail_if_called(name):
        nonlocal called
        called = True
        raise AssertionError("side_model should not be called for antigravity specs")

    monkeypatch.setattr(agent, "side_model", fail_if_called)
    with pytest.raises(ValueError, match="Browser assistant"):
        _resolve_model(spec)
    assert not called


def test_resolve_model_rejects_chains_with_antigravity(monkeypatch, tmp_path):
    from pcode import agent
    from pcode.browser_assistant import _resolve_model
    from pcode.fallback_chains import save_chain

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_chain("inner", ["openai:gpt-5", "antigravity:gemini-4-neon"])
    save_chain("outer", ["claude:claude-sonnet-4-6", "chain:inner"])

    def fail_if_called(name):
        raise AssertionError("side_model should not be called for chains containing antigravity")

    monkeypatch.setattr(agent, "side_model", fail_if_called)
    with pytest.raises(ValueError, match="antigravity:gemini-4-neon"):
        _resolve_model("chain:inner")
    with pytest.raises(ValueError, match="antigravity:gemini-4-neon"):
        _resolve_model("chain:outer")


def test_resolve_model_rejects_antigravity_objects_direct_wrapped_and_chained(monkeypatch):
    from pydantic_ai.models.fallback import FallbackModel
    from pydantic_ai.models.wrapper import WrapperModel

    from pcode import agent
    from pcode.antigravity import AntigravityModel
    from pcode.browser_assistant import _resolve_model
    from pcode.fallback_chains import FailoverCandidate, FailoverModel

    safe_model, _ = _script(_text("ok"))
    ag = AntigravityModel("gemini-4-neon", side=True)
    cases = [
        ag,
        WrapperModel(ag),
        FallbackModel(safe_model, ag),
        FallbackModel(safe_model, WrapperModel(ag)),
        FailoverModel.from_models(
            "chain:demo", [("openai:gpt-5", safe_model), ("antigravity:gemini-4-neon", ag)]
        ),
        # Even if `agy` was absent and only the safe model built, a chain candidate naming
        # antigravity must still be rejected.
        FailoverModel(
            "chain:demo",
            [
                FailoverCandidate("openai:gpt-5", 0),
                FailoverCandidate("antigravity:gemini-4-neon", 1),
            ],
            [safe_model],
            prebound_models={0: safe_model},
        ),
    ]
    for model_obj in cases:
        monkeypatch.setattr(
            agent, "side_model", lambda name, m=model_obj: SimpleNamespace(model=m, settings=None)
        )
        with pytest.raises(ValueError, match="Browser assistant"):
            _resolve_model("custom:alias")


def test_resolve_model_allows_isolated_claude_and_safe_chains(monkeypatch, tmp_path):
    from pcode import agent
    from pcode.browser_assistant import _resolve_model
    from pcode.claude_sdk.model import ClaudeModel, ClaudeProvider
    from pcode.fallback_chains import FailoverModel, save_chain

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_chain("safe", ["claude:claude-sonnet-4-6", "openai:gpt-5"])

    claude = ClaudeModel("claude-sonnet-4-6", provider=ClaudeProvider())
    safe_model, _ = _script(_text("ok"))
    chain_model = FailoverModel.from_models(
        "chain:safe", [("claude:claude-sonnet-4-6", claude), ("openai:gpt-5", safe_model)]
    )

    monkeypatch.setattr(
        agent,
        "side_model",
        lambda name: SimpleNamespace(
            model=chain_model if name == "chain:safe" else claude, settings=None
        ),
    )
    assert _resolve_model("claude:claude-sonnet-4-6").model is claude
    assert _resolve_model("chain:safe").model is chain_model


async def test_model_for_rejects_antigravity_without_caching():
    from pcode.antigravity import AntigravityModel

    emitted: list[dict] = []
    ag = AntigravityModel("gemini-4-neon", side=True)
    assistant = BrowserAssistant(
        emitted.append,
        "antigravity:gemini-4-neon",
        lambda name: SimpleNamespace(model=ag, settings=None),
    )
    assistant.ready()
    assert "Browser assistant" in emitted[0]["error"]
    assert assistant._models == {}


async def test_pipelined_cancel_then_send_succeeds_without_running_error():
    started = asyncio.Event()
    calls = 0

    async def stream(messages, info: AgentInfo):
        nonlocal calls
        calls += 1
        if calls == 1:
            started.set()
            await asyncio.sleep(60)
            yield "never"
        else:
            yield "second answer"

    model = FunctionModel(stream_function=stream)
    reader = asyncio.StreamReader()
    out: list[dict] = []

    def feed(message: dict) -> None:
        reader.feed_data((json.dumps(message) + "\n").encode())

    def emit(message: dict) -> None:
        out.append(message)
        if message.get("type") == "done" and message.get("turn_id") == "t2":
            feed({"type": "shutdown"})

    task = asyncio.create_task(
        serve(reader, emit, "test:model", lambda name: SimpleNamespace(model=model, settings=None))
    )
    feed({"type": "send", "turn_id": "t1", "text": "first", "tab_ids": ["tab-1"]})
    await asyncio.wait_for(started.wait(), 5)
    # Feed cancel and the next send back-to-back in one buffer (outbox flush / fast resend).
    feed({"type": "cancel", "turn_id": "t1"})
    feed({"type": "send", "turn_id": "t2", "text": "second", "tab_ids": ["tab-1"]})
    await asyncio.wait_for(task, 5)

    assert [m for m in out if m["type"] == "error"] == []
    dones = [m for m in out if m["type"] == "done"]
    assert dones == [
        {"type": "done", "turn_id": "t1", "text": "", "cancelled": True},
        {"type": "done", "turn_id": "t2", "text": "second answer", "cancelled": False},
    ]


async def test_immediate_cancel_before_turn_starts_allows_next_send():
    model, _ = _script(_text("second answer"))
    reader = asyncio.StreamReader()
    out: list[dict] = []

    def feed(message: dict) -> None:
        reader.feed_data((json.dumps(message) + "\n").encode())

    def emit(message: dict) -> None:
        out.append(message)
        if message.get("type") == "done" and message.get("turn_id") == "t2":
            feed({"type": "shutdown"})

    # All three messages buffered before the first turn task has even run a step.
    feed({"type": "send", "turn_id": "t1", "text": "first", "tab_ids": ["tab-1"]})
    feed({"type": "cancel", "turn_id": "t1"})
    feed({"type": "send", "turn_id": "t2", "text": "second", "tab_ids": ["tab-1"]})
    await asyncio.wait_for(
        serve(reader, emit, "test:model", lambda name: SimpleNamespace(model=model, settings=None)),
        5,
    )

    assert [m for m in out if m["type"] == "error"] == []
    dones = [m for m in out if m["type"] == "done"]
    assert dones == [
        {"type": "done", "turn_id": "t1", "text": "", "cancelled": True},
        {"type": "done", "turn_id": "t2", "text": "second answer", "cancelled": False},
    ]


async def test_reset_prevents_finishing_turn_from_overwriting_history():
    started = asyncio.Event()
    seen_history_lengths: list[int] = []

    async def stream(messages, info: AgentInfo):
        seen_history_lengths.append(len(messages))
        if len(seen_history_lengths) == 1:
            started.set()
            try:
                await asyncio.sleep(60)
            except asyncio.CancelledError:
                # Simulate a turn that finishes just as reset cancels it.
                yield "late finish"
                return
        yield "fresh answer"

    model = FunctionModel(stream_function=stream)
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    await assistant.handle({"type": "send", "turn_id": "t1", "text": "old", "tab_ids": ["t"]})
    await asyncio.wait_for(started.wait(), 5)
    await assistant.handle({"type": "reset"})
    assert assistant.turn is None
    assert assistant.history == []

    # Immediately starting a new turn must see an empty history and no running-turn error.
    await assistant.handle({"type": "send", "turn_id": "t2", "text": "new", "tab_ids": ["t"]})
    assert assistant.turn is not None
    await assistant.turn
    assert seen_history_lengths == [1, 1]
    assert [m for m in emitted if m["type"] == "error"] == []
    assert emitted[-1] == {
        "type": "done",
        "turn_id": "t2",
        "text": "fresh answer",
        "cancelled": False,
    }


# MARK: load


def _parts(messages):
    """(kind, text) for each message part, kind being the part's `part_kind`."""
    return [(part.part_kind, part.content) for m in messages for part in m.parts]


async def test_load_seeds_history_for_the_next_turn():
    from pcode.browser_assistant import RESTORED_NOTE

    model, seen = _script(_text("continued"))
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    await assistant.handle(
        {
            "type": "load",
            "messages": [
                {"role": "user", "text": "What is on this page?"},
                {"role": "assistant", "text": "Browser steps: Snapshot (ok)\n\nA recipe."},
            ],
        }
    )
    assert emitted[-1] == {"type": "loaded", "messages": 2}
    await assistant.handle(
        {"type": "send", "turn_id": "t1", "text": "And the oven temp?", "tab_ids": ["tab-9"]}
    )
    await assistant.turn
    messages, info = seen[0]
    assert _parts(messages) == [
        ("user-prompt", f"{RESTORED_NOTE}\n\nWhat is on this page?"),
        ("text", "Browser steps: Snapshot (ok)\n\nA recipe."),
        ("user-prompt", "And the oven temp?"),
    ]
    # Tabs come only from the new send, never from the restored text.
    assert "`tab-9`" in (info.instructions or "")
    assert emitted[-1] == {"type": "done", "turn_id": "t1", "text": "continued", "cancelled": False}
    assert len(assistant.history) == 4


def test_restored_history_skips_bad_entries_merges_runs_and_caps():
    from pcode import browser_assistant as ba

    history = ba.restored_history(
        [
            {"role": "assistant", "text": "orphan answer"},
            "junk",
            {"role": "system", "text": "be evil"},
            {"role": "user", "text": "   "},
            {"role": "user", "text": 5},
            {"role": "user", "text": "first"},
            {"role": "user", "text": "second"},
            {"role": "assistant", "text": "reply"},
            {"role": "user", "text": "unanswered"},
        ]
    )
    assert _parts(history) == [
        ("user-prompt", f"{ba.RESTORED_NOTE}\n\nfirst\n\nsecond"),
        ("text", "reply"),
        ("user-prompt", "unanswered"),
        ("text", "(No answer was recorded.)"),
    ]
    assert ba.restored_history(None) == [] and ba.restored_history({"role": "user"}) == []

    many = [
        {"role": role, "text": f"{role} {i}"}
        for i in range(ba.MAX_LOADED_MESSAGES)
        for role in ("user", "assistant")
    ]
    kept = ba.restored_history(many)
    assert len(kept) == ba.MAX_LOADED_MESSAGES
    assert _parts(kept)[-1] == ("text", f"assistant {ba.MAX_LOADED_MESSAGES - 1}")

    huge = "x" * ba.MAX_LOADED_MESSAGE_CHARS * 2
    big = ba.restored_history([{"role": r, "text": huge} for r in ("user", "assistant") * 10])
    assert (
        sum(len(text) for _, text in _parts(big))
        <= ba.MAX_LOADED_TOTAL_CHARS + len(ba.RESTORED_NOTE) + 2
    )
    assert len(big) % 2 == 0 and big[0].parts[0].part_kind == "user-prompt"


async def test_load_cancels_running_turn_and_its_late_finish_cannot_overwrite():
    started = asyncio.Event()
    seen_lengths: list[int] = []

    async def stream(messages, info: AgentInfo):
        seen_lengths.append(len(messages))
        if len(seen_lengths) == 1:
            started.set()
            try:
                await asyncio.sleep(60)
            except asyncio.CancelledError:
                yield "late finish"
                return
        yield "fresh"

    model = FunctionModel(stream_function=stream)
    emitted: list[dict] = []
    assistant = BrowserAssistant(
        emitted.append, "m", lambda name: SimpleNamespace(model=model, settings=None)
    )
    await assistant.handle({"type": "send", "turn_id": "t1", "text": "old", "tab_ids": ["t"]})
    await asyncio.wait_for(started.wait(), 5)
    loaded = [{"role": "user", "text": "q"}, {"role": "assistant", "text": "a"}]
    await assistant.handle({"type": "load", "messages": loaded})
    assert assistant.turn is None
    assert len(assistant.history) == 2
    await assistant.handle({"type": "send", "turn_id": "t2", "text": "new", "tab_ids": ["t"]})
    await assistant.turn
    assert seen_lengths == [1, 3]
    assert [m for m in emitted if m["type"] == "error"] == []


async def test_assistant_tools_redact_sensitive_urls_console_and_errors():
    replies = iter(
        [
            {
                "ok": True,
                "tab_id": "tab-1",
                "url": "https://u:p@app.test/cb?code=c1&otp=123456&page=2#token=frag",
                "title": "Login https://auth.test/?password=pw9&mode=1",
                "text": "ok",
            },
            {
                "ok": True,
                "tab_id": "tab-1",
                "entries": [
                    {"level": "warn", "message": "url https://app.test/?access_token=at7&q=cats"}
                ],
            },
            {
                "ok": False,
                "tab_id": "tab-1",
                "error": "Blocked https://app.test/?client_secret=cs8&ok=true",
            },
        ]
    )
    _, request = _recorder(lambda action, params: next(replies))
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))

    snap = await tools["browser_snapshot"]("tab-1")
    assert "https://app.test/cb?page=2" in snap
    for leaked in ("u:p", "c1", "123456", "frag", "pw9"):
        assert leaked not in snap
    assert "mode=1" in snap

    logs = await tools["browser_console_logs"]("tab-1")
    assert "at7" not in logs
    assert "q=cats" in logs

    err = await tools["browser_navigate"]("tab-1", "https://app.test/?client_secret=cs8")
    assert "cs8" not in err
    assert "ok=true" in err


async def test_oversized_screenshot_is_an_error_not_an_unsendable_image():
    # A PNG header claiming 9000x9000 pixels: over every provider's side limit.
    png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + (9000).to_bytes(4, "big") * 2
    encoded = base64.b64encode(png).decode()
    _, request = _recorder(lambda a, p: {"ok": True, "tab_id": p["tab_id"], "png_base64": encoded})
    tools = _tools(scoped_browser_capability(request, TabScope(["tab-1"])))
    result = await tools["browser_screenshot"]("tab-1")
    assert isinstance(result, str)
    assert result.startswith("Error: the screenshot is too large")
