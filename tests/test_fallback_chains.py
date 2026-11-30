"""Tests for model fallback chains (`chain:NAME`), cycle protection, failover, and `/chain`."""

from __future__ import annotations

import asyncio
from io import StringIO

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from pydantic_ai import Agent
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ModelAPIError, ModelHTTPError, UsageLimitExceeded
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode.agent import SideModel, resolve_model, side_model
from pcode.app import PreviewApp
from pcode.aside import SideTarget, prompt_target
from pcode.commands import SlashCompleter
from pcode.fallback_chains import (
    ChainCycleError,
    FailoverModel,
    chains_path,
    expand_failover_plan,
    get_chain,
    list_chains,
    remove_chain,
    save_chain,
)
from pcode.live import AgentRuntime
from pcode.runtime import Message, TextDelta


def _make_app(model: str | None = "openai:gpt-5"):
    buffer = StringIO()
    app = PreviewApp(model=model, console=Console(file=buffer, color_system=None))
    return app, buffer


def _complete(app: PreviewApp, text: str) -> list[str]:
    completer = SlashCompleter(app.registry)
    return [c.text for c in completer.get_completions(Document(text), CompleteEvent())]


# --- CRUD & storage ---


def test_chain_crud_and_config_dir_precedence(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    assert chains_path() == tmp_path / "cfg" / "chains.json"
    assert list_chains() == {}
    assert get_chain("work") is None

    saved = save_chain("work", ["openai-codex:gpt-5.6-luna", "anthropic:claude-sonnet-5"])
    assert saved == ["openai-codex:gpt-5.6-luna", "anthropic:claude-sonnet-5"]
    assert get_chain("work") == ["openai-codex:gpt-5.6-luna", "anthropic:claude-sonnet-5"]
    assert list_chains() == {"work": ["openai-codex:gpt-5.6-luna", "anthropic:claude-sonnet-5"]}

    # Update existing chain.
    save_chain("work", ["anthropic:claude-sonnet-5", "openai:gpt-5"])
    assert get_chain("work") == ["anthropic:claude-sonnet-5", "openai:gpt-5"]

    assert remove_chain("work") is True
    assert remove_chain("work") is False
    assert list_chains() == {}


@pytest.mark.parametrize("bad_name", ["", " ", "bad name", "a/b", "../x", "@work", "a:b"])
def test_chain_rejects_invalid_names(tmp_path, monkeypatch, bad_name):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    with pytest.raises(ValueError):
        save_chain(bad_name, ["openai:gpt-5"])


@pytest.mark.parametrize("bad_models", [[], ["not-a-model"], ["unknownprovider:m"], ["openai:"]])
def test_chain_rejects_invalid_model_entries(tmp_path, monkeypatch, bad_models):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    with pytest.raises(ValueError):
        save_chain("work", bad_models)


# --- Cycle protection ---


def test_direct_and_indirect_cycle_detection_on_save(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))

    # Direct self-reference.
    with pytest.raises(ChainCycleError, match="Cycle detected"):
        save_chain("selfloop", ["openai:gpt-5", "chain:selfloop"])
    assert get_chain("selfloop") is None

    # Indirect cycle: a -> b -> c -> a.
    save_chain("a", ["openai:gpt-5"])
    save_chain("b", ["chain:a", "anthropic:claude-sonnet-5"])
    save_chain("c", ["chain:b"])
    with pytest.raises(ChainCycleError, match="chain:a -> chain:c -> chain:b -> chain:a"):
        save_chain("a", ["chain:c"])
    # Existing valid definition must remain intact.
    assert get_chain("a") == ["openai:gpt-5"]


def test_cycle_detection_on_expand_if_file_edited_manually(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    chains_path().write_text('{"version": 1, "chains": {"x": ["chain:y"], "y": ["chain:x"]}}\n')
    with pytest.raises(ChainCycleError, match="Cycle detected"):
        expand_failover_plan("chain:x")


def test_nested_chain_expands_and_deduplicates(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_chain("backup", ["anthropic:claude-sonnet-5", "openai:gpt-5"])
    save_chain("primary", ["openai:gpt-5", "chain:backup", "google:gemini-3.5-flash"])

    plan = expand_failover_plan("chain:primary")
    assert [c.spec for c in plan] == [
        "openai:gpt-5",
        "anthropic:claude-sonnet-5",
        "google:gemini-3.5-flash",
    ]


def test_unknown_chain_raises_clear_error(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    with pytest.raises(ValueError, match="Unknown fallback chain: chain:missing"):
        expand_failover_plan("chain:missing")


# --- Streaming failover in AgentRuntime.stream ---


class _SettingsRecorder(AbstractCapability):
    def __init__(self, seen: list[dict]):
        self.seen = seen

    async def before_model_request(self, ctx, request_context):
        self.seen.append(
            {
                "model": request_context.model.model_name,
                "settings": dict(request_context.model_settings or {}),
            }
        )
        return request_context


@pytest.mark.parametrize(
    "make_error",
    [
        lambda: ModelHTTPError(
            status_code=429,
            model_name="primary",
            body={"error": {"type": "rate_limit_error", "message": "Too many requests"}},
        ),
        lambda: ModelHTTPError(
            status_code=503,
            model_name="primary",
            body={"error": {"message": "Service temporarily unavailable"}},
        ),
        lambda: ModelAPIError(model_name="primary", message="Provider unavailable"),
    ],
)
def test_streaming_failover_advances_on_rate_limit_and_api_errors(make_error):
    calls: list[str] = []
    notices: list[str] = []
    seen_settings: list[dict] = []

    async def primary_stream(messages, info):
        calls.append("primary")
        raise make_error()
        yield "never"

    async def fallback_stream(messages, info):
        calls.append("fallback")
        yield "answered by fallback"

    m1 = FunctionModel(stream_function=primary_stream, model_name="primary")
    m2 = FunctionModel(stream_function=fallback_stream, model_name="fallback")
    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai-codex:gpt-5.6-luna", m1, {"openai_reasoning_summary": "detailed"}),
            ("anthropic:claude-sonnet-5", m2, {"anthropic_cache": "5m"}),
        ],
    )
    runtime = AgentRuntime(Agent(fm, capabilities=[_SettingsRecorder(seen_settings)]))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        return [event async for event in runtime.stream("hello")]

    events = asyncio.run(run())
    assert calls == ["primary", "fallback"]
    assert any(
        isinstance(e, (TextDelta, Message))
        and "answered by fallback" in getattr(e, "text", getattr(e, "markdown", ""))
        for e in events
    )
    # Clear failover notice naming both models.
    assert len(notices) == 1
    assert "openai-codex:gpt-5.6-luna" in notices[0]
    assert "anthropic:claude-sonnet-5" in notices[0]
    assert "Falling back to" in notices[0]
    # Each model received its own per-model settings.
    assert seen_settings[0]["settings"] == {"openai_reasoning_summary": "detailed"}
    assert seen_settings[1]["settings"] == {"anthropic_cache": "5m"}


def test_streaming_failover_does_not_swallow_when_all_models_fail():
    calls: list[str] = []
    notices: list[str] = []

    async def fail_1(messages, info):
        calls.append("m1")
        raise ModelHTTPError(
            status_code=429,
            model_name="m1",
            body={"error": {"type": "rate_limit_error", "message": "m1 rate limited"}},
        )
        yield "never"

    async def fail_2(messages, info):
        calls.append("m2")
        raise ModelHTTPError(
            status_code=503,
            model_name="m2",
            body={"error": {"message": "m2 down"}},
        )
        yield "never"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=fail_1, model_name="m1")),
            ("anthropic:claude-sonnet-5", FunctionModel(stream_function=fail_2, model_name="m2")),
        ],
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        with pytest.raises(ModelHTTPError) as exc_info:
            async for _ in runtime.stream("hello"):
                pass
        return exc_info.value

    caught = asyncio.run(run())
    assert calls == ["m1", "m2"]
    assert caught.status_code == 503
    assert len(notices) == 1
    assert "Falling back to anthropic:claude-sonnet-5" in notices[0]


def test_streaming_failover_does_not_switch_after_partial_output():
    calls: list[str] = []
    notices: list[str] = []

    async def partial_then_fail(messages, info):
        calls.append("m1")
        yield "partial answer "
        raise ModelAPIError(model_name="m1", message="connection reset mid-stream")

    async def fallback(messages, info):
        calls.append("m2")
        yield "should not run"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=partial_then_fail, model_name="m1")),
            ("anthropic:claude-sonnet-5", FunctionModel(stream_function=fallback, model_name="m2")),
        ],
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        with pytest.raises(ModelAPIError, match="connection reset mid-stream"):
            async for _ in runtime.stream("hello"):
                pass

    asyncio.run(run())
    assert calls == ["m1"]
    assert notices == []


def test_streaming_failover_after_completed_tool_does_not_replay_tool():
    tool_runs: list[str] = []
    calls: list[str] = []
    notices: list[str] = []

    async def primary_stream(messages, info):
        calls.append("m1")
        if len(calls) == 1:
            yield {0: DeltaToolCall(name="ping", json_args="{}")}
        else:
            # Second request (after tool completed) fails on stream start with 429.
            raise ModelHTTPError(
                status_code=429,
                model_name="m1",
                body={"error": {"type": "rate_limit_error", "message": "rate limit"}},
            )
            yield "never"

    async def fallback_stream(messages, info):
        calls.append("m2")
        yield "finished with tool result"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=primary_stream, model_name="m1")),
            (
                "anthropic:claude-sonnet-5",
                FunctionModel(stream_function=fallback_stream, model_name="m2"),
            ),
        ],
    )
    agent = Agent(fm)

    @agent.tool_plain
    def ping() -> str:
        tool_runs.append("ping")
        return "pong"

    runtime = AgentRuntime(agent)
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        return [e async for e in runtime.stream("run ping")]

    events = asyncio.run(run())
    # Tool executed exactly once; fallback resumed from checkpoint with the tool result.
    assert tool_runs == ["ping"]
    assert calls == ["m1", "m1", "m2"]
    assert len(notices) == 1
    assert "Falling back to anthropic:claude-sonnet-5" in notices[0]
    assert any(
        isinstance(e, (TextDelta, Message))
        and "finished with tool result" in getattr(e, "text", getattr(e, "markdown", ""))
        for e in events
    )


def test_local_usage_limit_error_does_not_fail_over():
    calls: list[str] = []

    async def limit_fail(messages, info):
        calls.append("m1")
        raise UsageLimitExceeded("request limit reached")
        yield "never"

    async def fallback(messages, info):
        calls.append("m2")
        yield "should not run"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=limit_fail, model_name="m1")),
            ("anthropic:claude-sonnet-5", FunctionModel(stream_function=fallback, model_name="m2")),
        ],
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0

    async def run():
        with pytest.raises(UsageLimitExceeded):
            async for _ in runtime.stream("hello"):
                pass

    asyncio.run(run())
    assert calls == ["m1"]


def test_inline_dollar_chain_parsing_and_stream_override():
    target, rest = prompt_target("$chain:work fix the bug")
    assert target == SideTarget("chain:work", "")
    assert rest == "fix the bug"

    calls: list[str] = []
    notices: list[str] = []

    async def main_stream(messages, info):
        calls.append("main")
        yield "main reply"

    async def c1_stream(messages, info):
        calls.append("c1")
        raise ModelHTTPError(status_code=429, model_name="c1", body={"error": {"message": "429"}})
        yield "never"

    async def c2_stream(messages, info):
        calls.append("c2")
        yield "c2 reply"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=c1_stream, model_name="c1")),
            (
                "anthropic:claude-sonnet-5",
                FunctionModel(stream_function=c2_stream, model_name="c2"),
            ),
        ],
    )
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=main_stream, model_name="main")))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        [e async for e in runtime.stream("on chain", model=SideModel("chain:work", fm, None))]
        [e async for e in runtime.stream("back to main")]

    asyncio.run(run())
    assert calls == ["c1", "c2", "main"]
    assert len(notices) == 1
    assert "Falling back to anthropic:claude-sonnet-5" in notices[0]


def test_failover_model_works_directly_in_subagent_stream():
    """Verify `FailoverModel` works with `Agent.run_stream_events` (used by workers)."""
    calls: list[str] = []

    async def fail_1(messages, info):
        calls.append("m1")
        raise ModelHTTPError(status_code=429, model_name="m1", body={"error": {"message": "429"}})
        yield "never"

    async def ok_2(messages, info):
        calls.append("m2")
        yield "worker ok"

    fm = FailoverModel.from_models(
        "chain:work",
        [
            ("openai:gpt-5", FunctionModel(stream_function=fail_1, model_name="m1")),
            ("anthropic:claude-sonnet-5", FunctionModel(stream_function=ok_2, model_name="m2")),
        ],
    )

    async def run():
        agent = Agent(fm)
        events = []
        async with agent.run_stream_events("delegate task") as stream:
            async for event in stream:
                events.append(event)
        return events

    events = asyncio.run(run())
    assert calls == ["m1", "m2"]
    assert events[-1].result.output == "worker ok"


def test_resolve_model_and_side_model_for_chain(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test-openai-key")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-test-anthropic-key")
    save_chain("work", ["openai:gpt-5", "anthropic:claude-sonnet-5"])

    resolved = resolve_model("chain:work")
    assert isinstance(resolved, FailoverModel)
    assert [c.spec for c in resolved.candidates] == [
        "openai:gpt-5",
        "anthropic:claude-sonnet-5",
    ]
    side = side_model("chain:work")
    assert isinstance(side.model, FailoverModel)
    assert side.name == "chain:work"


# --- /chain command & /model completion ---


def test_chain_slash_command_dispatch_and_completions(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    app, buffer = _make_app()

    # Empty list.
    app.handle("/chain")
    assert "No fallback chains configured" in buffer.getvalue()

    # Add a chain.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain add work openai:gpt-5 anthropic:claude-sonnet-5")
    assert "Saved fallback chain chain:work" in buffer.getvalue()
    assert get_chain("work") == ["openai:gpt-5", "anthropic:claude-sonnet-5"]

    # List chains.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain list")
    assert "chain:work: openai:gpt-5 -> anthropic:claude-sonnet-5" in buffer.getvalue()

    # Show chain.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain show work")
    assert "chain:work: openai:gpt-5 -> anthropic:claude-sonnet-5" in buffer.getvalue()

    # Cycle rejected with user error.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain add loop openai:gpt-5 chain:loop")
    assert "Cycle detected" in buffer.getvalue()

    # Tab completion for /chain and /model chain:NAME and $chain:NAME.
    assert set(_complete(app, "/chain ")) >= {"list", "add", "show", "remove"}
    assert "work" in _complete(app, "/chain show ")
    assert "work" in _complete(app, "/chain remove ")
    assert "chain:work" in _complete(app, "/model ch")
    assert "$chain:work" in _complete(app, "$ch")

    # Remove chain.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain remove work")
    assert "Removed fallback chain chain:work" in buffer.getvalue()
    assert get_chain("work") is None


def test_model_command_switches_directly_to_chain(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    app, _ = _make_app()
    switched: list[str] = []

    async def fake_switch(model: str) -> None:
        switched.append(model)

    monkeypatch.setattr(app.controller, "switch_model", fake_switch)
    asyncio.run(app.controller.run_command("/model chain:work"))
    assert switched == ["chain:work"]
