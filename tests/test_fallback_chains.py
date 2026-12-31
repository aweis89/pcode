"""Tests for model fallback chains (`chain:NAME`), cycle protection, failover, and `/chain`."""

from __future__ import annotations

import asyncio
import json
from io import StringIO

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from pydantic_ai import Agent
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ModelAPIError, ModelHTTPError, UsageLimitExceeded
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode.agent import SideModel, build_failover_model, resolve_model, side_model
from pcode.app import PreviewApp
from pcode.aside import SideTarget, prompt_target
from pcode.commands import SlashCompleter
from pcode.fallback_chains import (
    ChainCycleError,
    FailoverCandidate,
    FailoverModel,
    chains_path,
    expand_failover_plan,
    expand_profile_fallbacks,
    get_chain,
    list_chains,
    remove_chain,
    save_chain,
)
from pcode.live import AgentRuntime
from pcode.runtime import Message, TextDelta


def test_chatgpt_account_pinned_across_nested_chains_and_backups():
    primary = "openai-codex@work:gpt-5"
    other = "openai-codex:gpt-5"
    same = "openai-codex@work:gpt-5-mini"
    api = "openai:gpt-5"
    chains = {
        "outer": [primary, "chain:inner"],
        "inner": ["openai-codex@*:gpt-5", other, api, same],
        "only": [primary],
    }
    plan = expand_failover_plan("chain:outer", chains=chains)
    assert [c.spec for c in plan] == [primary, api, same]
    for tried in ([primary], ["chain:only"]):
        backups = expand_profile_fallbacks(["chain:inner"], exclude_specs=tried, chains=chains)
        assert [c.spec for c in backups] == [api, same]
    backups = expand_profile_fallbacks(["chain:inner"], chains=chains)
    assert [c.spec for c in backups] == [other, api]
    backups = expand_profile_fallbacks(
        [primary, "openai-codex@default:gpt-5-mini"], exclude_specs=[other], chains=chains
    )
    assert [c.spec for c in backups] == ["openai-codex@default:gpt-5-mini"]


def test_chatgpt_wildcard_and_prebound_rotation_rejected(tmp_path):
    with pytest.raises(ValueError, match="ChatGPT"):
        expand_failover_plan("openai-codex@*:gpt-5", chains={})
    with pytest.raises(ValueError, match="ChatGPT"):
        save_chain("bad", ["openai-codex@*:gpt-5", "openai:gpt-5"], path=tmp_path / "chains.json")
    model = FunctionModel(lambda *_: None)
    with pytest.raises(ValueError, match="ChatGPT"):
        FailoverModel.from_models(
            "chain:bad", [("openai-codex:gpt-5", model), ("openai-codex@work:gpt-5", model)]
        )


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

    async def fake_switch(model: str, *, save: bool) -> None:
        switched.append((model, save))

    monkeypatch.setattr(app.controller.session_model, "switch", fake_switch)
    asyncio.run(app.controller.run_command("/model chain:work"))
    asyncio.run(app.controller.run_command("/model chain:work --save"))
    assert switched == [("chain:work", False), ("chain:work", True)]


# --- Regression tests for failover resolution, lifecycle, unwrapping & live refresh ---


def _ok_model(reply: str) -> FunctionModel:
    async def stream(_messages, _info):
        yield reply

    return FunctionModel(stream_function=stream)


def test_chain_failover_advances_past_unconfigured_or_import_error_candidates(
    tmp_path, monkeypatch
):
    from pcode.agent import resolve_candidate_model
    from pcode.auth import LoginError
    from pcode.fallback_chains import FailoverCandidate

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)

    # 1. Missing Anthropic credentials raise LoginError in resolve_candidate_model and
    #    stream() fails over to candidate 1 cleanly.
    with pytest.raises(LoginError, match="no Anthropic credentials"):
        resolve_candidate_model("anthropic:claude-sonnet-4-6")
    working = _ok_model("from backup")
    failover = FailoverModel(
        "chain:ant-fallback",
        [
            FailoverCandidate("anthropic:claude-sonnet-4-6", group=0),
            FailoverCandidate("openai:gpt-5", group=1),
        ],
        [working],
        prebound_models={1: working},
    )
    agent = Agent(failover)
    runtime = AgentRuntime(agent)
    notices: list[str] = []
    runtime.retry_notice = notices.append

    async def collect():
        return [event async for event in runtime.stream("hi")]

    events = asyncio.run(collect())
    assert any("from backup" in getattr(e, "text", getattr(e, "markdown", "")) for e in events)
    assert len(notices) == 1
    assert "Falling back to openai:gpt-5" in notices[0]

    # 2. Candidate 0 raising ValueError or ImportError during resolution also fails over.
    for exc in (ValueError("missing provider key"), ImportError("missing extra")):
        working2 = _ok_model("recovered")
        failover2 = FailoverModel(
            "chain:err-fallback",
            [
                FailoverCandidate("groq:llama", group=0),
                FailoverCandidate("openai:gpt-5", group=1),
            ],
            [working2],
            prebound_models={1: working2},
        )
        agent2 = Agent(failover2)
        runtime2 = AgentRuntime(agent2)
        notices2: list[str] = []
        runtime2.retry_notice = notices2.append

        def _fail_resolve(_spec, *, side=False, _exc=exc):
            raise _exc

        monkeypatch.setattr("pcode.agent.resolve_candidate_model", _fail_resolve)
        events2 = asyncio.run(collect_runtime(runtime2))
        assert any("recovered" in getattr(e, "text", getattr(e, "markdown", "")) for e in events2)
        assert len(notices2) == 1
        assert "Falling back to openai:gpt-5" in notices2[0]


async def collect_runtime(runtime: AgentRuntime):
    return [event async for event in runtime.stream("hi")]


def test_failover_model_retire_and_lazy_entry_and_aside_isolation(monkeypatch):
    from pcode.antigravity import AcpModel

    # 1. FailoverModel.retire() retires all unique inner models (models + prebound_models).
    retired: list[str] = []

    class RetirableModel(FunctionModel):
        def __init__(self, tag: str):
            super().__init__(stream_function=self._stream)
            self._tag = tag
            self.enter_count = 0

        async def _stream(self, _messages, _info):
            yield f"ok:{self._tag}"

        async def __aenter__(self):
            self.enter_count += 1
            return self

        def retire(self) -> None:
            retired.append(self._tag)

    m0 = RetirableModel("primary")
    m1 = RetirableModel("backup")
    failover = FailoverModel.from_models(
        "chain:lazy",
        [("openai:primary", m0), ("anthropic:backup", m1)],
    )

    # 2. Lazy model entry: when primary succeeds, backup's __aenter__ is NEVER called.
    runtime = AgentRuntime(Agent(failover))
    events = asyncio.run(collect_runtime(runtime))
    assert any("ok:primary" in getattr(e, "text", getattr(e, "markdown", "")) for e in events)
    assert m0.enter_count >= 1
    assert m1.enter_count == 0

    # Retiring on close/replace_agent retires both unique inner models once each.
    runtime.close()
    assert retired == ["primary", "backup"]

    # 3. AgentRuntime.aside isolates non-side AcpModel inside FailoverModel.
    main_ag = AcpModel("gemini-4-neon", side=False)
    backup_ok = _ok_model("fallback")
    ag_failover = FailoverModel.from_models(
        "chain:ag",
        [("antigravity:gemini-4-neon", main_ag), ("openai:gpt-5", backup_ok)],
    )
    assert ag_failover.has_non_side_antigravity() is True
    side_clone = ag_failover.side_copy()
    assert side_clone is not ag_failover
    assert isinstance(side_clone.models[0], AcpModel)
    assert side_clone.models[0] is not main_ag
    assert side_clone.models[0]._side is True
    assert side_clone.models[1] is backup_ok

    # Verify AgentRuntime.aside uses the side-safe clone rather than main_ag.
    from contextlib import asynccontextmanager

    seen_models: list = []

    @asynccontextmanager
    async def fake_side_stream(
        self, messages, model_settings, model_request_parameters, run_context=None
    ):
        seen_models.append(self)
        raise RuntimeError("stop-after-capture")
        yield  # pragma: no cover

    monkeypatch.setattr(AcpModel, "request_stream", fake_side_stream)
    ag_runtime = AgentRuntime(Agent(ag_failover))
    with pytest.raises(RuntimeError, match="stop-after-capture"):
        asyncio.run(ag_runtime.aside("quick question"))
    assert len(seen_models) == 1
    assert seen_models[0] is not main_ag
    assert seen_models[0]._side is True


def test_failover_model_unwrapped_for_metadata_cache_settings_and_images(tmp_path):
    from types import SimpleNamespace

    from pydantic_ai.models import ModelRequestContext, ModelRequestParameters

    from pcode import images, model_metadata
    from pcode.cache_settings import ANTHROPIC_CACHE_SETTINGS, ProviderCacheSettings
    from pcode.prompt_images import Attached

    class FakeAnthropicModel(FunctionModel):
        @property
        def model_name(self) -> str:
            return "claude-sonnet-4-6"

        @property
        def system(self) -> str:
            return "anthropic"

        @property
        def provider(self):
            return SimpleNamespace(name="anthropic", client=None)

    inner = FakeAnthropicModel(stream_function=_ok_model("ok").stream_function)
    failover = FailoverModel.from_models("chain:ant", [("anthropic:claude-sonnet-4-6", inner)])

    # 1. model_metadata unwraps FailoverModel to the active underlying model.
    cat = model_metadata.ContextCatalog(cache_path=tmp_path / "meta.json")
    cat.public["anthropic:claude-sonnet-4-6"] = model_metadata.ModelLimits(
        context=200_000, source="models.dev", inputs=("text", "image")
    )
    assert model_metadata.catalog_key(failover) == "anthropic:claude-sonnet-4-6"
    assert cat.window(failover) == 200_000
    assert cat.inputs(failover) == ("text", "image")

    # 2. ProviderCacheSettings attaches Anthropic cache settings when wrapped in FailoverModel.
    cap = ProviderCacheSettings()
    req_ctx = ModelRequestContext(
        model=failover,
        messages=[],
        model_settings={},
        model_request_parameters=ModelRequestParameters(),
    )
    updated = asyncio.run(cap.before_model_request(SimpleNamespace(), req_ctx))
    for key, value in ANTHROPIC_CACHE_SETTINGS.items():
        assert updated.model_settings[key] == value

    # 3. image_support and Attached.report unwrap FailoverModel.
    orig_public = model_metadata.catalog.public
    try:
        model_metadata.catalog.public = {
            **orig_public,
            "anthropic:claude-sonnet-4-6": model_metadata.ModelLimits(
                context=200_000, source="models.dev", inputs=("text", "image")
            ),
        }
        assert images.image_support(failover) is True
        _note, warnings = Attached("look", names=["shot.png"]).report(failover)
        assert warnings == []
    finally:
        model_metadata.catalog.public = orig_public


def test_live_failover_model_refreshes_after_accounts_and_login_logout(tmp_path, monkeypatch):
    from pcode.accounts import save_api_key_profile

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    save_api_key_profile("openai", "work", "sk-work-111111")
    save_api_key_profile("openai", "personal", "sk-pers-222222")

    app, _ = _make_app("openai@*:gpt-5")
    app.controller.runtime = AgentRuntime(Agent(build_failover_model("openai@*:gpt-5")))
    assert [c.spec for c in app.controller.runtime.agent.model.candidates] == [
        "openai@work:gpt-5",
        "openai@personal:gpt-5",
    ]

    # /accounts order refreshes live FailoverModel immediately.
    app.handle("/accounts order openai personal work")
    assert [c.spec for c in app.controller.runtime.agent.model.candidates] == [
        "openai@personal:gpt-5",
        "openai@work:gpt-5",
    ]

    # /accounts rename refreshes live FailoverModel immediately.
    app.handle("/accounts rename openai work backup")
    assert [c.spec for c in app.controller.runtime.agent.model.candidates] == [
        "openai@personal:gpt-5",
        "openai@backup:gpt-5",
    ]

    # /login API key profile refreshes live FailoverModel to include the new account.
    async def fake_read_secret(_title, _label, _detail):
        return "sk-third-333333"

    monkeypatch.setattr(app.controller.view, "read_secret", fake_read_secret)
    asyncio.run(app.controller.logins.login_api_key("openai", "third"))
    assert [c.spec for c in app.controller.runtime.agent.model.candidates] == [
        "openai@personal:gpt-5",
        "openai@backup:gpt-5",
        "openai@third:gpt-5",
    ]

    # /logout PROVIDER@PROFILE refreshes live FailoverModel to drop the removed account.
    app.controller.logins.logout_requested = "openai@third"
    asyncio.run(app.controller.logins.perform_logout())
    assert [c.spec for c in app.controller.runtime.agent.model.candidates] == [
        "openai@personal:gpt-5",
        "openai@backup:gpt-5",
    ]

    # /accounts remove refreshes live FailoverModel (down to single concrete model).
    app.handle("/accounts remove openai@backup")
    assert not isinstance(app.controller.runtime.agent.model, FailoverModel)


def test_expand_failover_plan_dedups_bare_provider_and_default_profile(tmp_path, monkeypatch):
    from pcode.accounts import save_api_key_profile

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("OPENAI_API_KEY", "sk-env-default")
    save_api_key_profile("openai", "work", "sk-work-111111")

    chains = {"combo": ["openai:gpt-5", "openai@*:gpt-5"]}
    plan = expand_failover_plan("chain:combo", chains=chains)
    assert [c.spec for c in plan] == ["openai:gpt-5", "openai@work:gpt-5"]

    chains_rev = {"rev": ["openai@*:gpt-5", "openai:gpt-5", "openai@default:gpt-5"]}
    plan_rev = expand_failover_plan("chain:rev", chains=chains_rev)
    assert [c.spec for c in plan_rev] == ["openai@default:gpt-5", "openai@work:gpt-5"]


# --- Per-profile rate-limit backups ---


def test_is_rate_limit_error_covers_claude_antigravity_and_codex():
    from pcode.antigravity import AcpError
    from pcode.claude_sdk.errors import ClaudeHTTPError
    from pcode.fallback_chains import is_rate_limit_error

    # Claude Code
    assert is_rate_limit_error(
        ClaudeHTTPError(
            429,
            "claude-opus-4-6",
            {"type": "error", "error": {"type": "rate_limit", "message": "Rate limited"}},
        )
    )
    assert is_rate_limit_error(
        ModelAPIError(
            "claude-opus-4-6",
            "Claude Code ended the turn: You've hit your limit · resets 3pm (UTC)",
        )
    )

    # Antigravity
    assert is_rate_limit_error(AcpError("Antigravity: RESOURCE_EXHAUSTED: quota limit reached"))
    assert is_rate_limit_error(
        AcpError(
            "Antigravity: Individual quota reached. Please upgrade your subscription. Resets in 1h."
        )
    )
    assert is_rate_limit_error(
        AcpError(
            "Antigravity: Third-party quota reached. Please switch to Gemini models. Resets in 4h."
        )
    )
    assert is_rate_limit_error(
        AcpError("Antigravity: You have exhausted your capacity on this model.")
    )
    assert is_rate_limit_error(AcpError("Antigravity: 429 Too Many Requests"))

    # Codex / OpenAI
    assert is_rate_limit_error(
        ModelHTTPError(
            status_code=429,
            model_name="gpt-5.4",
            body={"error": {"code": "rate_limit_exceeded", "message": "Too many requests"}},
        )
    )
    assert is_rate_limit_error(
        ModelAPIError("gpt-5.4", "usage_limit_reached: weekly limit reached")
    )

    # Non-rate-limit errors must NOT trigger rate-limit backups.
    assert not is_rate_limit_error(ModelHTTPError(status_code=500, model_name="claude-opus-4-6"))
    assert not is_rate_limit_error(ModelHTTPError(status_code=400, model_name="gpt-5.4"))
    assert not is_rate_limit_error(
        ModelHTTPError(
            status_code=400,
            model_name="gpt-5.4",
            body={"error": {"message": "Invalid parameter: rate_limit"}},
        )
    )
    assert not is_rate_limit_error(ValueError("rate_limit exceeded locally"))
    assert not is_rate_limit_error(AcpError("Antigravity: unknown model"))
    assert not is_rate_limit_error(UsageLimitExceeded("local limit"))
    assert not is_rate_limit_error(asyncio.CancelledError())

    # JSON-encoded 429 in Antigravity RPC error data.
    assert is_rate_limit_error(AcpError('Antigravity: failed: {"code": 429}'))

    # ExceptionGroup: catches 429 on non-first member, rejects MCP 429 in group.
    assert is_rate_limit_error(
        ExceptionGroup(
            "fallback",
            [
                ModelHTTPError(status_code=500, model_name="a"),
                ModelHTTPError(status_code=429, model_name="b"),
            ],
        )
    )

    class _FakeMCPError(Exception):
        pass

    _FakeMCPError.__module__ = "fastmcp.exceptions"
    mcp_429 = _FakeMCPError("HTTP 429 Too Many Requests")
    assert not is_rate_limit_error(ExceptionGroup("mcp", [mcp_429]))

    # Non-rate-limit AcpError still advances inside backup/chain failover.
    from pcode.fallback_chains import should_failover_chain

    assert should_failover_chain(AcpError("Antigravity: authentication required"))
    assert not should_failover_chain(ValueError("rate_limit locally"))


def test_expand_profile_fallbacks_skips_active_and_expands_chains(tmp_path, monkeypatch):
    from pcode.fallback_chains import expand_profile_fallbacks

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_chain("codex-pool", ["openai-codex:gpt-5.4", "claude:claude-opus-4-6"])

    backups = expand_profile_fallbacks(
        [
            "claude:claude-opus-4-6",
            "antigravity:gemini-4-neon",
            "chain:missing-chain",
            "chain:codex-pool",
        ],
        exclude_specs=["claude:claude-opus-4-6"],
    )
    assert [c.spec for c in backups] == ["antigravity:gemini-4-neon", "openai-codex:gpt-5.4"]
    assert all(c.is_profile_backup for c in backups)


def test_profile_rate_limit_backup_failover_claude_antigravity_codex(tmp_path, monkeypatch):
    from pcode import profiles
    from pcode.antigravity import AcpError
    from pcode.claude_sdk.errors import ClaudeHTTPError

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=[
                        "claude:claude-opus-4-6",
                        "antigravity:gemini-4-neon",
                        "openai-codex:gpt-5.4",
                    ],
                )
            ]
        )
    )

    calls: list[str] = []
    retired: list[str] = []

    async def fail_claude(_messages, _info):
        calls.append("claude")
        raise ClaudeHTTPError(
            429,
            "claude-opus-4-6",
            {"type": "error", "error": {"type": "rate_limit", "message": "Rate limit reached"}},
        )
        yield ""

    async def fail_agy(_messages, _info):
        calls.append("antigravity")
        raise AcpError("Antigravity: You have exhausted your capacity on this model.")
        yield ""

    async def ok_codex(_messages, _info):
        calls.append("codex")
        yield "handled by codex"

    claude_m = FunctionModel(stream_function=fail_claude, model_name="claude-opus-4-6")
    claude_m._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]

    agy_m = FunctionModel(stream_function=fail_agy, model_name="gemini-4-neon")
    agy_m.retire = lambda: retired.append("antigravity")  # type: ignore[attr-defined]
    codex_m = FunctionModel(stream_function=ok_codex, model_name="gpt-5.4")

    resolved_sides: list[tuple[str, bool]] = []

    def fake_resolve(spec: str, *, side: bool = False):
        resolved_sides.append((spec, side))
        if spec == "antigravity:gemini-4-neon":
            return agy_m
        if spec == "openai-codex:gpt-5.4":
            return codex_m
        raise AssertionError(f"Unexpected resolve: {spec}")

    monkeypatch.setattr("pcode.agent.resolve_candidate_model", fake_resolve)

    notices: list[str] = []
    runtime = AgentRuntime(Agent(claude_m))
    runtime.retry_notice = notices.append

    async def run():
        events = []
        async for event in runtime.stream("hello"):
            events.append(event)
        return events

    events = asyncio.run(run())
    assert any(isinstance(e, TextDelta) and e.text == "handled by codex" for e in events)
    # Skipped claude (already active), tried antigravity, then fell back to codex.
    assert calls == ["claude", "antigravity", "codex"]
    assert resolved_sides == [
        ("antigravity:gemini-4-neon", False),
        ("openai-codex:gpt-5.4", False),
    ]
    # Ephemeral backup AcpModel was retired on turn completion.
    assert retired == ["antigravity"]
    assert len(notices) == 2
    assert "antigravity:gemini-4-neon" in notices[0]
    assert "openai-codex:gpt-5.4" in notices[1]


def test_profile_rate_limit_backup_skips_currently_used_antigravity(tmp_path, monkeypatch):
    from pcode import profiles
    from pcode.antigravity import AcpError

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=[
                        "antigravity:gemini-4-neon",
                        "claude:claude-opus-4-6",
                    ],
                )
            ]
        )
    )

    calls: list[str] = []

    async def fail_agy(_messages, _info):
        calls.append("antigravity")
        raise AcpError("Antigravity: RESOURCE_EXHAUSTED: model quota exceeded")
        yield ""

    async def ok_claude(_messages, _info):
        calls.append("claude")
        yield "handled by claude"

    agy_m = FunctionModel(stream_function=fail_agy, model_name="gemini-4-neon")
    agy_m._pcode_model_spec = "antigravity:gemini-4-neon"  # type: ignore[attr-defined]
    claude_m = FunctionModel(stream_function=ok_claude, model_name="claude-opus-4-6")

    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: claude_m if spec == "claude:claude-opus-4-6" else None,
    )

    runtime = AgentRuntime(Agent(agy_m))
    notices: list[str] = []
    runtime.retry_notice = notices.append

    async def run():
        return [e async for e in runtime.stream("hi")]

    events = asyncio.run(run())
    assert any(isinstance(e, TextDelta) and e.text == "handled by claude" for e in events)
    assert calls == ["antigravity", "claude"]
    assert len(notices) == 1
    assert "claude:claude-opus-4-6" in notices[0]


def test_profile_rate_limit_backup_not_triggered_on_non_rate_limit_error(tmp_path, monkeypatch):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["antigravity:gemini-4-neon"],
                )
            ]
        )
    )

    async def fail_500(_messages, _info):
        raise ModelHTTPError(status_code=500, model_name="claude-opus-4-6")
        yield ""

    claude_m = FunctionModel(stream_function=fail_500, model_name="claude-opus-4-6")
    claude_m._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]

    resolved = False

    def fail_if_called(spec: str, *, side: bool = False):
        nonlocal resolved
        resolved = True
        raise AssertionError(f"Should not resolve backup on HTTP 500: {spec}")

    monkeypatch.setattr("pcode.agent.resolve_candidate_model", fail_if_called)

    runtime = AgentRuntime(Agent(claude_m))

    async def run():
        return [e async for e in runtime.stream("hi")]

    with pytest.raises(ModelHTTPError):
        asyncio.run(run())
    assert not resolved


def test_profile_rate_limit_backup_after_explicit_chain_exhausted(tmp_path, monkeypatch):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["openai-codex:gpt-5.4"],
                )
            ]
        )
    )

    async def fail_429(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="primary")
        yield ""

    async def ok_backup(_messages, _info):
        yield "from profile backup"

    m1 = FunctionModel(stream_function=fail_429, model_name="m1")
    m2 = FunctionModel(stream_function=fail_429, model_name="m2")
    codex_m = FunctionModel(stream_function=ok_backup, model_name="gpt-5.4")

    failover_model = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-4-6", m1), ("antigravity:gemini-4-neon", m2)]
    )
    original_candidates = failover_model.candidates
    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: codex_m if spec == "openai-codex:gpt-5.4" else None,
    )

    runtime = AgentRuntime(Agent(failover_model))

    async def run():
        return [e async for e in runtime.stream("hi")]

    events = asyncio.run(run())
    assert any(isinstance(e, TextDelta) and e.text == "from profile backup" for e in events)
    # Shared FailoverModel on the agent was not mutated.
    assert failover_model.candidates == original_candidates


def _save_neon_backup(tmp_path, monkeypatch):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["antigravity:gemini-4-neon", "claude:claude-opus-5-5"],
                )
            ]
        )
    )


def _five_hour_limit():
    from pcode.claude_sdk.errors import ClaudeHTTPError

    return ClaudeHTTPError(
        429,
        "claude-opus-5-5",
        {
            "type": "error",
            "error": {
                "type": "rate_limit",
                "message": (
                    "You've hit your 5-hour limit · resets 8:40pm (UTC) · out of usage credits"
                ),
            },
        },
    )


def test_profile_backup_takes_over_a_turn_that_already_ran_tools(tmp_path, monkeypatch):
    """Claude's 5-hour limit mid-turn: the backup resumes from the last settled
    request, the tool is not re-run, and the journal shows the turn recovered."""
    from pydantic_ai.messages import ToolReturnPart

    from pcode.history import read_turns
    from pcode.sessions import SavedSession

    _save_neon_backup(tmp_path, monkeypatch)
    ran: list[str] = []
    backup_saw: list[list] = []

    async def claude(messages, _info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "Checking first. "
            yield {0: DeltaToolCall(name="probe", json_args="{}", tool_call_id="c1")}
            return
        raise _five_hour_limit()
        yield ""

    async def neon(messages, _info):
        backup_saw.append(messages)
        yield "finished on neon"

    primary = FunctionModel(stream_function=claude, model_name="claude-opus-5-5")
    primary._pcode_model_spec = "claude:claude-opus-5-5"  # type: ignore[attr-defined]
    backup = FunctionModel(stream_function=neon, model_name="gemini-4-neon")
    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: backup if spec == "antigravity:gemini-4-neon" else None,
    )
    agent = Agent(primary)

    @agent.tool_plain
    def probe() -> str:
        ran.append("probe")
        return "probe result"

    root = tmp_path / "sessions"
    session = SavedSession.create("claude:claude-opus-5-5", tmp_path, root)
    runtime = AgentRuntime(agent, session)
    notices: list[str] = []
    runtime.retry_notice = notices.append

    async def run():
        return [e async for e in runtime.stream("do the work")]

    try:
        events = asyncio.run(run())
    finally:
        runtime.close()

    assert any(isinstance(e, TextDelta) and e.text == "finished on neon" for e in events)
    assert ran == ["probe"]
    (seen,) = backup_saw
    assert "probe result" in str(seen)
    (notice,) = notices
    assert notice.startswith("claude:claude-opus-5-5 rate limited")
    assert notice.endswith("Falling back to antigravity:gemini-4-neon…")

    _, turns, _ = read_turns(session.info, root)
    failed, resumed = turns.values()
    assert failed.status == "recovered"
    assert not any(b.startswith("Turn failed") for b in failed.blocks)
    assert failed.blocks[-1] == f"Recovered automatically: {notice}"
    assert resumed.parent == failed.id and resumed.status == "completed"
    starts = [r for r in session.records() if r["kind"] == "turn_started"]
    assert "recovery" not in starts[0] and starts[1]["recovery"] == notice


def test_subagent_profile_backup_after_tools_already_ran(tmp_path, monkeypatch):
    from pydantic_ai.messages import ModelResponse, TextPart, ToolCallPart, ToolReturnPart

    from pcode.delegation import ResumableAgent

    _save_neon_backup(tmp_path, monkeypatch)
    ran: list[str] = []

    def claude(messages, _info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            return ModelResponse(parts=[ToolCallPart("probe", {}, tool_call_id="c1")])
        raise _five_hour_limit()

    def neon(messages, _info):
        assert "probe result" in str(messages)
        return ModelResponse(parts=[TextPart("worker finished on neon")])

    primary = FunctionModel(claude, model_name="claude-opus-5-5")
    primary._pcode_model_spec = "claude:claude-opus-5-5"  # type: ignore[attr-defined]
    backup = FunctionModel(neon, model_name="gemini-4-neon")
    resolved: list[str] = []

    def resolve(spec):
        resolved.append(spec)
        return backup, None

    monkeypatch.setattr("pcode.delegation._resolve_worker_backup", resolve)
    agent = Agent(primary)

    @agent.tool_plain
    def probe() -> str:
        ran.append("probe")
        return "probe result"

    result = asyncio.run(ResumableAgent(agent).run("work"))
    assert result.output == "worker finished on neon"
    assert ran == ["probe"]
    assert resolved == ["antigravity:gemini-4-neon"]


def test_subagent_rate_limit_backup_failover(tmp_path, monkeypatch):
    from pydantic_ai.messages import ModelResponse, TextPart

    from pcode import profiles
    from pcode.delegation import ResumableAgent

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["claude:claude-opus-4-6", "openai-codex:gpt-5.4"],
                )
            ]
        )
    )

    def fail_quota(_messages, _info):
        raise ModelHTTPError(
            status_code=429,
            model_name="claude-opus-4-6",
            body={"error": {"message": "5-hour limit reached"}},
        )

    def ok_codex(_messages, _info):
        return ModelResponse(parts=[TextPart("subagent backup ok")])

    primary = FunctionModel(fail_quota, model_name="claude-opus-4-6")
    primary._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]
    backup = FunctionModel(ok_codex, model_name="gpt-5.4")

    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: backup if spec == "openai-codex:gpt-5.4" else None,
    )

    resumable = ResumableAgent(Agent(primary))
    result = asyncio.run(resumable.run("work"))
    assert result.output == "subagent backup ok"


def test_subagent_rate_limit_backup_immediate_on_429_and_dedups_failover_model(
    tmp_path, monkeypatch
):
    from pydantic_ai.messages import ModelResponse, TextPart

    from pcode import profiles
    from pcode.delegation import ResumableAgent

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=[
                        "claude:claude-opus-4-6",
                        "antigravity:gemini-4-neon",
                        "openai-codex:gpt-5.4",
                    ],
                )
            ]
        )
    )

    def fail_429(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="primary")

    def ok_codex(_messages, _info):
        return ModelResponse(parts=[TextPart("immediate backup ok")])

    m1 = FunctionModel(fail_429, model_name="claude-opus-4-6")
    m2 = FunctionModel(fail_429, model_name="gemini-4-neon")
    codex_m = FunctionModel(ok_codex, model_name="gpt-5.4")

    chain_model = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-4-6", m1), ("antigravity:gemini-4-neon", m2)]
    )
    resolved_specs: list[str] = []

    def fake_resolve(spec: str, *, side: bool = False):
        resolved_specs.append(spec)
        assert spec == "openai-codex:gpt-5.4"
        return codex_m

    async def fail_if_slept(_delay):
        raise AssertionError("Should fail over to profile backup without sleeping")

    monkeypatch.setattr("pcode.agent.resolve_candidate_model", fake_resolve)
    monkeypatch.setattr("pcode.delegation.asyncio.sleep", fail_if_slept)

    resumable = ResumableAgent(Agent(chain_model))
    result = asyncio.run(resumable.run("work"))
    assert result.output == "immediate backup ok"
    # Excluded both already-exhausted candidates from chain:work and went straight to codex.
    assert resolved_specs == ["openai-codex:gpt-5.4"]


def test_subagent_profile_backup_failover_updates_live_status_journal_and_frontmatter(
    tmp_path, monkeypatch
):
    from pydantic_ai.messages import ToolReturnPart
    from pydantic_ai.models.function import DeltaToolCall

    from pcode.agent import create_coder
    from pcode.live import AgentRuntime
    from pcode.runtime import ToolSummary, WorkerStatus
    from pcode.sessions import SavedSession
    from pcode.worker_channel import parse_frontmatter
    from pcode.workers import Workers

    _save_neon_backup(tmp_path, monkeypatch)
    monkeypatch.setenv("PCODE_HOME", str(tmp_path))

    async def parent_stream(messages, _info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "All done."
            return
        if any(
            getattr(p, "tool_name", "") == "delegate_task"
            for m in messages
            for p in getattr(m, "parts", ())
        ):
            yield "All done."
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "Check the repo",
                        "purpose": "checking the repo",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-failover",
            )
        }

    async def neon_stream(_messages, _info):
        yield "completed on neon"

    child_calls = 0

    async def claude_stream(messages, info):
        nonlocal child_calls
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "All done."
            return
        if "Check the repo" not in str(messages):
            async for chunk in parent_stream(messages, info):
                yield chunk
            return
        child_calls += 1
        raise _five_hour_limit()

    primary = FunctionModel(stream_function=claude_stream, model_name="claude-opus-5-5")
    primary._system = "claude"
    primary._pcode_model_spec = "claude:claude-opus-5-5"  # type: ignore[attr-defined]
    backup = FunctionModel(stream_function=neon_stream, model_name="gemini-4-neon")
    backup._system = "antigravity"

    monkeypatch.setattr(
        "pcode.delegation._resolve_worker_backup",
        lambda spec: (backup, None) if spec == "antigravity:gemini-4-neon" else (None, None),
    )

    saved = SavedSession.create("claude:claude-opus-5-5", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(primary, capabilities=[create_coder(tmp_path)]), saved)
    try:

        async def run():
            return [event async for event in runtime.stream("Run the worker")]

        events = asyncio.run(run())
    finally:
        runtime.close()

    assert child_calls == 1
    statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-failover"]
    failover_idx = next(
        i
        for i, s in enumerate(statuses)
        if s.model == "antigravity:gemini-4-neon" and s.status is None
    )
    done_idx = next(i for i, s in enumerate(statuses) if s.status == "done")
    assert failover_idx < done_idx
    assert statuses[failover_idx].lead == "claude:claude-opus-5-5"
    assert statuses[failover_idx].reason == "Rate-limit fallback from claude:claude-opus-5-5"
    assert statuses[done_idx].model == "antigravity:gemini-4-neon"

    workers = Workers()
    for event in events:
        workers.record(event)
    worker = workers.get("call-failover")
    assert worker is not None
    assert worker.model == "antigravity:gemini-4-neon"

    summary = next(e for e in events if isinstance(e, ToolSummary) and e.call_id == "call-failover")
    parsed = parse_frontmatter(summary.result or "")
    assert parsed is not None
    assert parsed[0]["model"] == "antigravity:gemini-4-neon"

    records = [
        r
        for r in saved.active_records()
        if r["kind"] == "WorkerStatus" and r["call_id"] == "call-failover"
    ]
    assert [r["model"] for r in records] == [
        "claude:claude-opus-5-5",
        "antigravity:gemini-4-neon",
    ]
    assert records[0]["reason"] == "Same as lead"
    assert records[1]["reason"] == "Rate-limit fallback from claude:claude-opus-5-5"
    assert records[1]["lead"] == "claude:claude-opus-5-5"


def test_subagent_failover_model_chain_updates_worker_status_live(tmp_path, monkeypatch):
    from pydantic_ai.messages import ToolReturnPart
    from pydantic_ai.models.function import DeltaToolCall

    from pcode.agent import SideModel, create_coder
    from pcode.live import AgentRuntime
    from pcode.runtime import ToolSummary, WorkerStatus
    from pcode.sessions import SavedSession
    from pcode.worker_channel import parse_frontmatter

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))

    async def parent_stream(messages, _info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "Done."
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "Work via chain",
                        "model": "chain:work",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-chain",
            )
        }

    async def fail_429(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="claude-opus-5-5")
        yield ""

    async def ok_neon(_messages, _info):
        yield "chain backup succeeded"

    m1 = FunctionModel(stream_function=fail_429, model_name="claude-opus-5-5")
    m1._system = "claude"
    m2 = FunctionModel(stream_function=ok_neon, model_name="gemini-4-neon")
    m2._system = "antigravity"
    chain = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-5-5", m1), ("antigravity:gemini-4-neon", m2)]
    )

    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, _session=None: SideModel(name, chain, None),
    )

    parent = FunctionModel(stream_function=parent_stream, model_name="claude-opus-5-5")
    parent._system = "claude"
    saved = SavedSession.create("claude:claude-opus-5-5", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(parent, capabilities=[create_coder(tmp_path)]), saved)
    try:

        async def run():
            return [event async for event in runtime.stream("Delegate via chain")]

        events = asyncio.run(run())
    finally:
        runtime.close()

    statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-chain"]
    failover = next(
        s for s in statuses if s.model == "antigravity:gemini-4-neon" and s.status is None
    )
    assert failover.reason == "Fallback from claude:claude-opus-5-5"

    summary = next(e for e in events if isinstance(e, ToolSummary) and e.call_id == "call-chain")
    parsed = parse_frontmatter(summary.result or "")
    assert parsed is not None
    assert parsed[0]["model"] == "antigravity:gemini-4-neon"

    records = [
        r
        for r in saved.active_records()
        if r["kind"] == "WorkerStatus" and r["call_id"] == "call-chain"
    ]
    assert [r["model"] for r in records] == [
        "claude:claude-opus-5-5",
        "antigravity:gemini-4-neon",
    ]


def test_subagent_exhausted_failover_model_keeps_profile_backup_label(tmp_path, monkeypatch):
    from pydantic_ai.messages import ToolReturnPart
    from pydantic_ai.models.function import DeltaToolCall

    from pcode import profiles
    from pcode.agent import SideModel, create_coder
    from pcode.live import AgentRuntime
    from pcode.runtime import ToolSummary, WorkerStatus
    from pcode.sessions import SavedSession
    from pcode.worker_channel import parse_frontmatter

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=[
                        "claude:claude-opus-4-6",
                        "antigravity:gemini-4-neon",
                        "openai-codex:gpt-5.4",
                    ],
                )
            ]
        )
    )

    async def parent_stream(messages, _info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "Done."
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "Work via exhausted chain",
                        "model": "chain:work",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-exhausted",
            )
        }

    async def fail_429(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="primary")
        yield ""

    async def ok_codex(_messages, _info):
        yield "codex backup ok"

    m1 = FunctionModel(stream_function=fail_429, model_name="claude-opus-4-6")
    m1._system = "claude"
    m2 = FunctionModel(stream_function=fail_429, model_name="gemini-4-neon")
    m2._system = "antigravity"
    codex = FunctionModel(stream_function=ok_codex, model_name="gpt-5.4")
    codex._system = "openai"
    chain = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-4-6", m1), ("antigravity:gemini-4-neon", m2)]
    )

    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, _session=None: SideModel(name, chain, None),
    )
    monkeypatch.setattr(
        "pcode.delegation._resolve_worker_backup",
        lambda spec: (codex, None) if spec == "openai-codex:gpt-5.4" else (None, None),
    )

    parent = FunctionModel(stream_function=parent_stream, model_name="claude-opus-4-6")
    parent._system = "claude"
    saved = SavedSession.create("claude:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(parent, capabilities=[create_coder(tmp_path)]), saved)
    try:

        async def run():
            return [event async for event in runtime.stream("Delegate via exhausted chain")]

        events = asyncio.run(run())
    finally:
        runtime.close()

    statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-exhausted"]
    assert any(s.model == "openai-codex:gpt-5.4" and s.status is None for s in statuses)
    done = next(s for s in statuses if s.status == "done")
    assert done.model == "openai-codex:gpt-5.4"

    summary = next(
        e for e in events if isinstance(e, ToolSummary) and e.call_id == "call-exhausted"
    )
    parsed = parse_frontmatter(summary.result or "")
    assert parsed is not None
    assert parsed[0]["model"] == "openai-codex:gpt-5.4"


def test_subagent_account_rotation_and_sibling_isolation_on_shared_failover_model(
    tmp_path, monkeypatch
):
    from pydantic_ai.messages import ToolReturnPart

    from pcode.agent import create_coder
    from pcode.live import AgentRuntime
    from pcode.runtime import ToolSummary, WorkerStatus
    from pcode.sessions import SavedSession
    from pcode.worker_channel import parse_frontmatter

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))

    # 1. Account rotation: two distinct inner models sharing identical (provider, model_name).
    async def fail_default(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="gpt-5.4")
        yield ""

    async def ok_work(_messages, _info):
        yield "rotated to work profile"

    default_m = FunctionModel(stream_function=fail_default, model_name="gpt-5.4")
    default_m._system = "openai"
    work_m = FunctionModel(stream_function=ok_work, model_name="gpt-5.4")
    work_m._system = "openai"
    rotated_chain = FailoverModel.from_models(
        "openai@*:gpt-5.4",
        [
            ("openai@default:gpt-5.4", default_m),
            ("openai@work:gpt-5.4", work_m),
        ],
        account_rotation=True,
    )

    # 2. Shared chain used by two concurrent sibling workers: worker A stays on primary,
    #    worker B fails over to backup; neither corrupts the other or `shared_chain.active_index`.
    b_failed_over = asyncio.Event()
    a_can_finish = asyncio.Event()

    async def primary_for_siblings(messages, _info):
        if "TASK_B" in str(messages):
            raise ModelHTTPError(status_code=429, model_name="claude-opus-5-5")
        await a_can_finish.wait()
        yield "worker A stayed on primary"

    async def backup_for_siblings(_messages, _info):
        b_failed_over.set()
        a_can_finish.set()
        yield "worker B fell over to neon"

    sib_m1 = FunctionModel(stream_function=primary_for_siblings, model_name="claude-opus-5-5")
    sib_m1._system = "claude"
    sib_m2 = FunctionModel(stream_function=backup_for_siblings, model_name="gemini-4-neon")
    sib_m2._system = "antigravity"
    shared_chain = FailoverModel.from_models(
        "chain:shared",
        [("claude:claude-opus-5-5", sib_m1), ("antigravity:gemini-4-neon", sib_m2)],
    )

    def fake_worker_model(name, _session=None):
        if name == "openai@*:gpt-5.4":
            return SideModel(name, rotated_chain, None)
        if name == "chain:shared":
            return SideModel(name, shared_chain, None)
        raise AssertionError(f"unexpected model {name}")

    monkeypatch.setattr("pcode.agent.worker_model", fake_worker_model)

    async def parent_stream(messages, _info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "All three done."
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "Rotate account",
                        "model": "openai@*:gpt-5.4",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-rot",
            ),
            1: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "TASK_A",
                        "model": "chain:shared",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-a",
            ),
            2: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "TASK_B",
                        "model": "chain:shared",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="call-b",
            ),
        }

    parent = FunctionModel(stream_function=parent_stream, model_name="claude-opus-5-5")
    parent._system = "claude"
    saved = SavedSession.create("claude:claude-opus-5-5", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(parent, capabilities=[create_coder(tmp_path)]), saved)
    try:

        async def run():
            return [event async for event in runtime.stream("Run concurrent workers")]

        events = asyncio.run(run())
    finally:
        runtime.close()

    assert b_failed_over.is_set()
    # Shared FailoverModel.active_index must never be mutated by sub-agent failover.
    assert rotated_chain.active_index == 0
    assert shared_chain.active_index == 0

    def frontmatter_model(call_id: str) -> str:
        summary = next(e for e in events if isinstance(e, ToolSummary) and e.call_id == call_id)
        parsed = parse_frontmatter(summary.result or "")
        assert parsed is not None
        return parsed[0]["model"]

    assert frontmatter_model("call-rot") == "openai@work:gpt-5.4"
    assert frontmatter_model("call-a") == "claude:claude-opus-5-5"
    assert frontmatter_model("call-b") == "antigravity:gemini-4-neon"

    rot_statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-rot"]
    assert any(
        s.model == "openai@work:gpt-5.4" and s.reason == "Fallback from openai@default:gpt-5.4"
        for s in rot_statuses
    )
    a_statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-a"]
    resolved_a = [s for s in a_statuses if not (s.status == "running" and s.workspace is None)]
    assert resolved_a
    assert all(s.model == "claude:claude-opus-5-5" for s in resolved_a)


def test_a_side_question_holds_its_backup_after_the_turn_that_shared_it_ends():
    """Leaving a model closes its HTTP client once nothing else holds it.

    The turn enters the agent for the chain's first model only, then switches to
    the backup; a `/btw` already using that backup must keep it open itself.
    """
    turn_done = None
    side_on_backup = None
    holders = []

    class Backup(FunctionModel):
        held = 0

        async def __aenter__(self):
            self.held += 1
            return await super().__aenter__()

        async def __aexit__(self, *args):
            self.held -= 1
            return await super().__aexit__(*args)

    async def primary_stream(messages, _info):
        if "SIDE_QUESTION" not in str(messages):
            await side_on_backup.wait()
        raise _five_hour_limit()
        yield

    async def backup_stream(messages, _info):
        if "SIDE_QUESTION" in str(messages):
            side_on_backup.set()
            await turn_done.wait()
            holders.append(backup.held)
            yield "side answer"
        else:
            yield "turn answer"

    primary = FunctionModel(stream_function=primary_stream)
    backup = Backup(stream_function=backup_stream)
    specs = ("openai:primary", "openai:backup")
    chain = FailoverModel(
        "chain:pair",
        [FailoverCandidate(spec, group=group) for group, spec in enumerate(specs)],
        [primary, backup],
        prebound_models={0: primary, 1: backup},
        candidate_settings={0: None, 1: None},
    )
    runtime = AgentRuntime(Agent(chain))

    async def run():
        nonlocal turn_done, side_on_backup
        turn_done, side_on_backup = asyncio.Event(), asyncio.Event()

        async def turn():
            events = [event async for event in runtime.stream("go")]
            turn_done.set()
            return events

        running = asyncio.create_task(turn())
        await asyncio.sleep(0.05)  # The turn enters the agent first.
        reply = await runtime.aside("SIDE_QUESTION")
        return await running, reply

    events, reply = asyncio.run(asyncio.wait_for(run(), 20))
    assert any(isinstance(e, Message) and "turn answer" in str(e) for e in events)
    assert "side answer" in str(reply.answer)
    assert holders == [1]
    assert backup.held == 0


def test_failover_model_match_candidate_longest_prefix_and_no_prebound():
    from pcode.fallback_chains import FailoverCandidate

    m_gpt5 = FunctionModel(lambda _m, _i: None, model_name="gpt-5")
    m_gpt5._system = "openai"
    m_mini = FunctionModel(lambda _m, _i: None, model_name="gpt-5-mini")
    m_mini._system = "openai"
    fm = FailoverModel(
        "chain:sizes",
        [
            FailoverCandidate("openai-responses:gpt-5", group=0),
            FailoverCandidate("openai-responses:gpt-5-mini", group=1),
        ],
        [m_gpt5, m_mini],
        prebound_models=None,
    )
    matched = fm._match_candidate("openai", "gpt-5-mini-2025-08-07")
    assert matched == ("openai-responses:gpt-5-mini", m_mini)


def test_nested_subagent_failover_forwards_reason_and_journals(tmp_path, monkeypatch):
    from pydantic_ai.messages import ToolReturnPart

    from pcode.agent import create_coder
    from pcode.live import AgentRuntime
    from pcode.runtime import WorkerStatus
    from pcode.sessions import SavedSession

    _save_neon_backup(tmp_path, monkeypatch)

    async def parent_and_nested(messages, _info):
        text = str(messages)
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "Done at this level."
            return
        if "LEAF_TASK" in text:
            raise _five_hour_limit()
        if "OUTER_TASK" in text:
            yield {
                0: DeltaToolCall(
                    name="delegate_task",
                    json_args=json.dumps(
                        {
                            "agent_name": "worker",
                            "task": "LEAF_TASK",
                            "workspace_mode": "shared",
                        }
                    ),
                    tool_call_id="leaf-call",
                )
            }
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {
                        "agent_name": "worker",
                        "task": "OUTER_TASK",
                        "workspace_mode": "shared",
                    }
                ),
                tool_call_id="outer-call",
            )
        }

    async def neon_leaf(_messages, _info):
        yield "leaf completed on neon"

    primary = FunctionModel(stream_function=parent_and_nested, model_name="claude-opus-5-5")
    primary._system = "claude"
    primary._pcode_model_spec = "claude:claude-opus-5-5"  # type: ignore[attr-defined]
    backup = FunctionModel(stream_function=neon_leaf, model_name="gemini-4-neon")
    backup._system = "antigravity"
    monkeypatch.setattr(
        "pcode.delegation._resolve_worker_backup",
        lambda spec: (backup, None) if spec == "antigravity:gemini-4-neon" else (None, None),
    )

    saved = SavedSession.create("claude:claude-opus-5-5", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(primary, capabilities=[create_coder(tmp_path)]), saved)
    try:

        async def run():
            return [event async for event in runtime.stream("Run nested")]

        events = asyncio.run(run())
    finally:
        runtime.close()

    nested_id = "outer-call:leaf-call"
    nested_statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == nested_id]
    assert any(
        s.model == "antigravity:gemini-4-neon"
        and s.reason == "Rate-limit fallback from claude:claude-opus-5-5"
        for s in nested_statuses
    )
    records = [
        r
        for r in saved.active_records()
        if r["kind"] == "WorkerStatus" and r["call_id"] == nested_id
    ]
    assert [r["model"] for r in records] == [
        "claude:claude-opus-5-5",
        "antigravity:gemini-4-neon",
    ]
    assert records[1]["reason"] == "Rate-limit fallback from claude:claude-opus-5-5"


def test_chain_backup_slash_command_and_completions(tmp_path, monkeypatch):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    app, buffer = _make_app("claude:claude-opus-4-6")

    app.handle("/chain backup")
    assert "No rate-limit backups configured" in buffer.getvalue()

    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain backup set claude:claude-opus-4-6 antigravity:gemini-4-neon")
    assert "Saved rate-limit backups" in buffer.getvalue()
    assert profiles.active_profile_fallback_models() == [
        "claude:claude-opus-4-6",
        "antigravity:gemini-4-neon",
    ]

    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain list")
    normalized = " ".join(buffer.getvalue().split())
    assert (
        "Rate-limit backups (Default): claude:claude-opus-4-6 -> antigravity:gemini-4-neon"
        in normalized
    )

    # Completions for `/chain backup `.
    save_chain("work", ["claude:claude-opus-4-6", "openai-codex:gpt-5.4"])
    comps = _complete(app, "/chain backup ")
    assert "set" in comps
    assert "clear" in comps
    assert "chain:work" in comps

    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/chain backup clear")
    assert "Cleared rate-limit backups" in buffer.getvalue()
    assert profiles.active_profile_fallback_models() == []


def test_rate_limit_failover_adopts_fallback_model_and_syncs_next_turn(tmp_path, monkeypatch):
    from types import SimpleNamespace

    from pcode import profiles
    from pcode.claude_sdk.errors import ClaudeHTTPError
    from pcode.preferences import load_preferences, save_preferences
    from pcode.sessions import SavedSession, read_info
    from pcode.ui import TerminalOutput

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    save_preferences(model="claude:claude-opus-4-6")
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=[
                        "claude:claude-opus-4-6",
                        "antigravity:gemini-4-neon",
                    ],
                )
            ]
        )
    )

    calls: list[str] = []

    async def fail_claude(_messages, _info):
        calls.append("claude")
        raise ClaudeHTTPError(
            429,
            "claude-opus-4-6",
            {"type": "error", "error": {"type": "rate_limit", "message": "Rate limit reached"}},
        )
        yield ""

    async def ok_agy(_messages, _info):
        calls.append("antigravity")
        yield "handled by agy"

    claude_m = FunctionModel(stream_function=fail_claude, model_name="claude-opus-4-6")
    claude_m._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]
    agy_m = FunctionModel(stream_function=ok_agy, model_name="gemini-4-neon")
    agy_m._pcode_model_spec = "antigravity:gemini-4-neon"  # type: ignore[attr-defined]

    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: agy_m if spec == "antigravity:gemini-4-neon" else claude_m,
    )
    monkeypatch.setattr(
        "pcode.agent.create_agent",
        lambda model, *_a, **_kw: Agent(
            agy_m if model == "antigravity:gemini-4-neon" else claude_m
        ),
    )

    sessions_root = tmp_path / "sessions"
    saved = SavedSession.create("claude:claude-opus-4-6", tmp_path, sessions_root)
    console = Console(file=StringIO(), color_system=None)
    app = PreviewApp(model="claude:claude-opus-4-6", console=console)
    app.output = TerminalOutput(console, SimpleNamespace(invalidate=lambda: None))
    controller = app.controller
    controller.workspace = tmp_path
    controller.session_dir = sessions_root
    controller.runtime = AgentRuntime(Agent(claude_m), saved)

    seen_states: list[tuple[str | None, str | None]] = []
    orig_session_changed = controller.view.session_changed

    def record_session_changed():
        seen_states.append((controller.model, controller.rate_limit_fallback_from))
        orig_session_changed()

    controller.view.session_changed = record_session_changed

    # Turn 1: claude hits 429, falls back to antigravity, adopts it mid-turn and post-turn.
    asyncio.run(controller.run_turn("first prompt"))
    assert calls == ["claude", "antigravity"]
    assert controller.model == "antigravity:gemini-4-neon"
    assert controller.rate_limit_fallback_from == "claude:claude-opus-4-6"
    assert ("antigravity:gemini-4-neon", "claude:claude-opus-4-6") in seen_states
    assert controller.session_state()["model"] == "antigravity:gemini-4-neon"
    assert controller.session_state()["rate_limit_fallback_from"] == "claude:claude-opus-4-6"

    # Session manifest updated, global default preference untouched.
    disk_info = read_info(saved.directory)
    assert disk_info.model == "antigravity:gemini-4-neon"
    assert disk_info.rate_limit_fallback_from == "claude:claude-opus-4-6"
    assert load_preferences().get("model") == "claude:claude-opus-4-6"

    # Turn 2: goes straight to the adopted fallback model without hitting claude again.
    asyncio.run(controller.run_turn("second prompt"))
    assert calls == ["claude", "antigravity", "antigravity"]

    # Explicitly confirming the fallback model clears the rate-limit indicator.
    asyncio.run(controller.session_model.activate("antigravity:gemini-4-neon"))
    assert controller.model == "antigravity:gemini-4-neon"
    assert controller.rate_limit_fallback_from is None
    assert controller.session_state()["rate_limit_fallback_from"] == ""
    assert read_info(saved.directory).rate_limit_fallback_from is None
    assert load_preferences().get("model") == "claude:claude-opus-4-6"


def test_rate_limit_failover_clears_on_switching_to_another_model_and_restores_on_resume(
    tmp_path, monkeypatch
):
    from pcode.host import plan_startup
    from pcode.sessions import SavedSession, read_info

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))

    m_agy = FunctionModel(
        stream_function=lambda _m, _i: _yield_once("agy"), model_name="gemini-4-neon"
    )
    m_claude = FunctionModel(
        stream_function=lambda _m, _i: _yield_once("claude"), model_name="claude-opus-4-6"
    )
    monkeypatch.setattr(
        "pcode.agent.create_agent",
        lambda model, *_a, **_kw: Agent(
            m_agy if model == "antigravity:gemini-4-neon" else m_claude
        ),
    )

    sessions_root = tmp_path / "sessions"
    saved = SavedSession.create("antigravity:gemini-4-neon", tmp_path, sessions_root)
    saved.info.rate_limit_fallback_from = "claude:claude-opus-4-6"
    saved.save_info()

    # Resuming via host startup restores `rate_limit_fallback_from`.
    app, _ = _make_app("antigravity:gemini-4-neon")
    plan_startup(app.controller, "antigravity:gemini-4-neon", saved)
    assert app.controller.rate_limit_fallback_from == "claude:claude-opus-4-6"

    # Switching to another model clears the indicator on controller and disk.
    app.controller.workspace = tmp_path
    app.controller.runtime = AgentRuntime(Agent(m_agy), saved)
    app.controller.startup_pending = False
    asyncio.run(app.controller.session_model.activate("claude:claude-opus-4-6"))
    assert app.controller.model == "claude:claude-opus-4-6"
    assert app.controller.rate_limit_fallback_from is None
    assert read_info(saved.directory).rate_limit_fallback_from is None


async def _yield_once(text: str):
    yield text


def test_rate_limit_failover_skips_adoption_for_borrowed_non_rate_limit_and_total_failure(
    tmp_path, monkeypatch
):
    from pcode import profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["openai-codex:gpt-5.4"],
                )
            ]
        )
    )

    async def fail_429(_messages, _info):
        raise ModelHTTPError(status_code=429, model_name="primary")
        yield ""

    async def fail_503(_messages, _info):
        raise ModelHTTPError(status_code=503, model_name="primary")
        yield ""

    async def ok_backup(_messages, _info):
        yield "ok"

    m_429 = FunctionModel(stream_function=fail_429, model_name="primary")
    m_429._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]
    m_503 = FunctionModel(stream_function=fail_503, model_name="primary")
    m_ok = FunctionModel(stream_function=ok_backup, model_name="gpt-5.4")

    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: m_ok if spec == "openai-codex:gpt-5.4" else m_429,
    )

    # 1. Borrowed `$MODEL` turn does NOT trigger failover_activated.
    activated: list[tuple[str, str]] = []
    runtime = AgentRuntime(Agent(m_ok))
    runtime.retry_attempts = 0
    runtime.failover_activated = lambda src, dst: activated.append((src, dst))
    borrowed = SideModel("claude:claude-opus-4-6", m_429, None)
    asyncio.run(_collect(runtime.stream("hi", model=borrowed)))
    assert activated == []

    # 2. Non-rate-limit (503) failover on explicit chain does NOT trigger failover_activated.
    fm_503 = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-4-6", m_503), ("openai-codex:gpt-5.4", m_ok)]
    )
    runtime_503 = AgentRuntime(Agent(fm_503))
    runtime_503.retry_attempts = 0
    runtime_503.failover_activated = lambda src, dst: activated.append((src, dst))
    asyncio.run(_collect(runtime_503.stream("hi")))
    assert activated == []

    # 3. Rate-limit (429) failover on explicit chain DOES trigger failover_activated.
    fm_429 = FailoverModel.from_models(
        "chain:work", [("claude:claude-opus-4-6", m_429), ("openai-codex:gpt-5.4", m_ok)]
    )
    runtime_429 = AgentRuntime(Agent(fm_429))
    runtime_429.retry_attempts = 0
    runtime_429.failover_activated = lambda src, dst: activated.append((src, dst))
    asyncio.run(_collect(runtime_429.stream("hi")))
    assert activated == [("claude:claude-opus-4-6", "openai-codex:gpt-5.4")]

    # 4. Total failure (all backups also fail) does NOT trigger failover_activated.
    activated.clear()
    monkeypatch.setattr("pcode.agent.resolve_candidate_model", lambda spec, *, side=False: m_429)
    runtime_fail = AgentRuntime(Agent(m_429))
    runtime_fail.retry_attempts = 0
    runtime_fail.failover_activated = lambda src, dst: activated.append((src, dst))
    with pytest.raises(ModelHTTPError):
        asyncio.run(_collect(runtime_fail.stream("hi")))
    assert activated == []


async def _collect(stream):
    return [event async for event in stream]


def test_rate_limit_failover_races_and_rollback(tmp_path, monkeypatch):
    import threading
    from types import SimpleNamespace

    from pcode import profiles
    from pcode.claude_sdk.errors import ClaudeHTTPError
    from pcode.remote import RemoteController
    from pcode.sessions import SavedSession, read_info
    from pcode.ui import TerminalOutput

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["claude:claude-opus-4-6", "antigravity:gemini-4-neon"],
                )
            ]
        )
    )

    async def fail_claude(_messages, _info):
        raise ClaudeHTTPError(
            429,
            "claude-opus-4-6",
            {"type": "error", "error": {"type": "rate_limit", "message": "Rate limit reached"}},
        )
        yield ""

    async def ok_agy(_messages, _info):
        yield "handled by agy"

    claude_m = FunctionModel(stream_function=fail_claude, model_name="claude-opus-4-6")
    claude_m._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]
    agy_m = FunctionModel(stream_function=ok_agy, model_name="gemini-4-neon")
    agy_m._pcode_model_spec = "antigravity:gemini-4-neon"  # type: ignore[attr-defined]
    codex_m = FunctionModel(stream_function=ok_agy, model_name="gpt-5.4")

    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: agy_m if spec == "antigravity:gemini-4-neon" else claude_m,
    )

    # 1. Confirming the fallback model while `adopt_failover` is in flight must
    #    NOT take the no-op fast path; `runtime.agent` and `session.json` must adopt it.
    entered = threading.Event()
    release = threading.Event()
    call_count = 0

    def slow_first_create(model, *_a, **_kw):
        nonlocal call_count
        call_count += 1
        if call_count == 1:
            entered.set()
            release.wait(timeout=5)
        return Agent(agy_m if model == "antigravity:gemini-4-neon" else codex_m)

    monkeypatch.setattr("pcode.agent.create_agent", slow_first_create)

    sessions_root = tmp_path / "sessions"
    saved = SavedSession.create("claude:claude-opus-4-6", tmp_path, sessions_root)
    console = Console(file=StringIO(), color_system=None)
    app = PreviewApp(model="claude:claude-opus-4-6", console=console)
    app.output = TerminalOutput(console, SimpleNamespace(invalidate=lambda: None))
    controller = app.controller
    controller.workspace = tmp_path
    controller.session_dir = sessions_root
    controller.runtime = AgentRuntime(Agent(claude_m), saved)

    async def run_concurrent_confirm():
        turn_task = asyncio.create_task(controller.run_turn("hello"))
        await asyncio.to_thread(entered.wait, 5)
        confirm_task = asyncio.create_task(
            controller.session_model.activate("antigravity:gemini-4-neon")
        )
        await confirm_task
        release.set()
        await turn_task

    asyncio.run(run_concurrent_confirm())
    assert controller.model == "antigravity:gemini-4-neon"
    assert controller.rate_limit_fallback_from is None
    assert controller.runtime.agent.model is agy_m
    assert read_info(saved.directory).model == "antigravity:gemini-4-neon"
    assert read_info(saved.directory).rate_limit_fallback_from is None

    # 2. Explicit mid-turn `/model` wins over a late `failover_activated` from the same turn.
    monkeypatch.setattr(
        "pcode.agent.create_agent",
        lambda model, *_a, **_kw: Agent(codex_m if model == "openai-codex:gpt-5.4" else agy_m),
    )

    async def slow_agy(_messages, _info):
        await controller.session_model.activate("openai-codex:gpt-5.4")
        yield "after manual switch"

    agy_mid = FunctionModel(stream_function=slow_agy, model_name="gemini-4-neon")
    monkeypatch.setattr(
        "pcode.agent.resolve_candidate_model",
        lambda spec, *, side=False: agy_mid if spec == "antigravity:gemini-4-neon" else claude_m,
    )
    controller.session_model.start_on("claude:claude-opus-4-6")
    controller.runtime = AgentRuntime(Agent(claude_m), saved)
    asyncio.run(controller.run_turn("race me"))
    assert controller.model == "openai-codex:gpt-5.4"
    assert controller.rate_limit_fallback_from is None
    assert controller.runtime.agent.model is codex_m

    # 3. Failed adoption restores previous model AND previous fallback indicator.
    def boom_create(_model, *_a, **_kw):
        raise RuntimeError("boom")

    monkeypatch.setattr("pcode.agent.create_agent", boom_create)
    saved.info.model = "antigravity:gemini-4-neon"
    saved.info.rate_limit_fallback_from = "claude:claude-opus-4-6"
    choice = controller.session_model
    choice.start_on("antigravity:gemini-4-neon", saved.info)
    generation = choice.generation
    choice.failed_over(generation, "antigravity:gemini-4-neon", "openai-codex:gpt-5.4")
    assert controller.model == "openai-codex:gpt-5.4"
    assert controller.rate_limit_fallback_from == "antigravity:gemini-4-neon"
    asyncio.run(choice.adopt_failover(generation))
    assert controller.model == "antigravity:gemini-4-neon"
    assert controller.rate_limit_fallback_from == "claude:claude-opus-4-6"
    assert not controller.session_model.adopting

    # 4. RemoteController propagates `rate_limit_fallback_from` from `session_state`.
    remote = RemoteController(app, app.activity)
    remote.apply_state(
        {
            "model": "antigravity:gemini-4-neon",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
        }
    )
    assert remote.model == "antigravity:gemini-4-neon"
    assert remote.rate_limit_fallback_from == "claude:claude-opus-4-6"
    remote.apply_state({"model": "antigravity:gemini-4-neon", "rate_limit_fallback_from": ""})
    assert remote.rate_limit_fallback_from is None


def test_resume_session_restores_and_clears_retired_rate_limit_fallback_from(tmp_path, monkeypatch):
    from pydantic_ai.exceptions import UserError

    from pcode.sessions import SavedSession, read_info

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    sessions_root = tmp_path / "sessions"
    m_agy = FunctionModel(
        stream_function=lambda _m, _i: _yield_once("agy"), model_name="gemini-4-neon"
    )
    m_codex = FunctionModel(
        stream_function=lambda _m, _i: _yield_once("codex"), model_name="gpt-5.4"
    )

    def fake_create(model, *_a, **_kw):
        if model == "meridian:retired-model":
            raise UserError("Unknown model: meridian:retired-model")
        return Agent(m_agy if model == "antigravity:gemini-4-neon" else m_codex)

    monkeypatch.setattr("pcode.agent.create_agent", fake_create)

    # Resuming a valid fallback session restores `rate_limit_fallback_from`.
    s1 = SavedSession.create("antigravity:gemini-4-neon", tmp_path, sessions_root)
    s1.info.rate_limit_fallback_from = "claude:claude-opus-4-6"
    s1.save_info()
    s1.close()

    app, _ = _make_app("openai-codex:gpt-5.4")
    app.controller.workspace = tmp_path
    app.controller.session_dir = sessions_root
    app.controller.runtime = AgentRuntime(Agent(m_codex))
    asyncio.run(app.controller.resume_session(s1.info.id))
    assert app.controller.model == "antigravity:gemini-4-neon"
    assert app.controller.rate_limit_fallback_from == "claude:claude-opus-4-6"

    # Resuming a retired-model session clears `rate_limit_fallback_from` in memory and on disk.
    s2 = SavedSession.create("meridian:retired-model", tmp_path, sessions_root)
    s2.info.rate_limit_fallback_from = "claude:claude-opus-4-6"
    s2.save_info()
    s2.close()

    asyncio.run(app.controller.resume_session(s2.info.id))
    assert app.controller.model == "antigravity:gemini-4-neon"
    assert app.controller.rate_limit_fallback_from is None
    assert read_info(s2.directory).rate_limit_fallback_from is None


def test_side_questions_use_failover_model_while_mid_turn_adoption_is_pending(
    tmp_path, monkeypatch
):
    import os
    from io import StringIO
    from types import SimpleNamespace

    from rich.console import Console

    from pcode import profiles
    from pcode.agent import SideModel
    from pcode.aside import Aside, SideTarget
    from pcode.claude_sdk.errors import ClaudeHTTPError
    from pcode.host import HostEntry, SessionHost
    from pcode.live import SideReply
    from pcode.preferences import save_model_effort
    from pcode.sessions import SavedSession
    from pcode.ui import TerminalOutput

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_PROFILE_ID", profiles.DEFAULT_PROFILE_ID)
    profiles.save_profiles(
        profiles.ProfilesConfig(
            profiles=[
                profiles.Profile(
                    id=profiles.DEFAULT_PROFILE_ID,
                    name="Default",
                    fallback_models=["claude:claude-opus-4-6", "antigravity:gemini-4-neon"],
                )
            ]
        )
    )
    save_model_effort("antigravity:gemini-4-neon", "high")

    async def fail_claude(_messages, _info):
        raise ClaudeHTTPError(
            429,
            "claude-opus-4-6",
            {"type": "error", "error": {"type": "rate_limit", "message": "Rate limit reached"}},
        )
        yield ""

    claude_m = FunctionModel(stream_function=fail_claude, model_name="claude-opus-4-6")
    claude_m._pcode_model_spec = "claude:claude-opus-4-6"  # type: ignore[attr-defined]
    side_calls: list[tuple[str, str, str | None]] = []
    retired_models: list[object] = []

    async def ok_agy_side(_messages, _info):
        yield "answered on failover"

    def make_side_model_obj():
        m = FunctionModel(stream_function=ok_agy_side, model_name="gemini-4-neon")
        m._pcode_model_spec = "antigravity:gemini-4-neon"  # type: ignore[attr-defined]
        m.retire = lambda m=m: retired_models.append(m)  # type: ignore[attr-defined]
        return m

    created_side_models: list[FunctionModel] = []

    def fake_side_model(name: str, effort: str = "", session=None):
        side_calls.append((name, effort, session))
        m = make_side_model_obj()
        created_side_models.append(m)
        return SideModel(name, m, {"effort_used": effort} if effort else None)

    agy_adopted_m = FunctionModel(stream_function=ok_agy_side, model_name="gemini-4-neon")
    monkeypatch.setattr("pcode.agent.side_model", fake_side_model)
    monkeypatch.setattr("pcode.agent.create_agent", lambda _m, *_a, **_kw: Agent(agy_adopted_m))

    sessions_root = tmp_path / "sessions"
    saved = SavedSession.create("claude:claude-opus-4-6", tmp_path, sessions_root)
    console = Console(file=StringIO(), color_system=None)
    app = PreviewApp(model="claude:claude-opus-4-6", console=console)
    app.output = TerminalOutput(console, SimpleNamespace(invalidate=lambda: None))
    controller = app.controller
    controller.startup_pending = False
    controller.workspace = tmp_path
    controller.session_dir = sessions_root
    controller.runtime = AgentRuntime(Agent(claude_m), saved)
    # Pre-failover in-memory side thread that ran on the original Claude agent.
    pre_failover_aside = Aside(
        "before failover",
        status="answered",
        answer="claude answer",
        conversation=controller.runtime.conversation_id,
    )
    pre_failover_aside.reply = SideReply(
        answer="claude answer",
        messages=[],
        conversation_id=controller.runtime.conversation_id,
        agent=controller.runtime.agent,
        model=None,
    )
    controller.side_questions.asides.items.append(pre_failover_aside)

    async def run():
        in_failover = asyncio.Event()
        release_turn = asyncio.Event()

        async def slow_agy_turn(_messages, _info):
            yield "working on failover "
            in_failover.set()
            await release_turn.wait()
            yield "done"

        agy_turn_m = FunctionModel(stream_function=slow_agy_turn, model_name="gemini-4-neon")
        agy_turn_m._pcode_model_spec = "antigravity:gemini-4-neon"  # type: ignore[attr-defined]
        monkeypatch.setattr(
            "pcode.agent.resolve_candidate_model",
            lambda spec, *, side=False: (
                agy_turn_m if spec == "antigravity:gemini-4-neon" else claude_m
            ),
        )

        turn_task = asyncio.create_task(controller.run_turn("benchmark"))
        try:
            await asyncio.wait_for(in_failover.wait(), timeout=5)
            # Main turn is on the failover model, while `runtime.agent` still holds Claude.
            assert controller.model == "antigravity:gemini-4-neon"
            assert controller.session_model.adopting
            assert controller.runtime.agent.model is claude_m

            # 1. Default `/btw` (empty target) resolves the failover model + its saved effort.
            started = await controller.side_questions.start("any new findings?")
            await asyncio.wait_for(
                controller.side_questions.asides._tasks[started[0].id], timeout=5
            )
            assert started[0].status == "answered"
            assert started[0].answer == "answered on failover"
            assert side_calls[0] == (
                "antigravity:gemini-4-neon",
                "high",
                "antigravity:gemini-4-neon",
            )

            # 2. Explicit `$antigravity:gemini-4-neon` and `+low` also resolve the failover model.
            opt_explicit = await controller.session_model.target_options(
                SideTarget("antigravity:gemini-4-neon")
            )
            assert opt_explicit["model"].model is created_side_models[-1]
            opt_effort = await controller.session_model.target_options(SideTarget("", "low"))
            assert opt_effort["model"].model is created_side_models[-1]
            assert side_calls[-1] == (
                "antigravity:gemini-4-neon",
                "low",
                "antigravity:gemini-4-neon",
            )

            # 3. Restoring a journaled aside during pending failover resolves the failover model.
            monkeypatch.setattr(
                controller.runtime, "side_history", lambda _aside_id: asyncio.sleep(0, result=[])
            )
            restored = await controller.side_questions.side_reply(Aside("old question"))
            assert restored.model is not None
            assert restored.model.model is created_side_models[-1]

            # 4. Pre-failover in-memory thread: explicit `$<failover>` escapes the stale agent,
            #    summarize_thread runs on the failover model and retires its temp reply,
            #    and a plain follow-up runs on the failover model.
            assert controller.side_questions.follow_up_target(
                pre_failover_aside, SideTarget("antigravity:gemini-4-neon")
            ) == SideTarget("", "")

            sent_summaries: list[str] = []

            async def fake_send_summary(_follows, text: str) -> None:
                sent_summaries.append(text)

            monkeypatch.setattr(controller.side_questions, "send_summary", fake_send_summary)
            retired_before_summary = len(retired_models)
            await controller.side_questions.summarize_thread(pre_failover_aside, "")
            assert sent_summaries == ["answered on failover"]
            assert len(retired_models) == retired_before_summary + 1

            controller.side_questions.follow_up(
                pre_failover_aside.thread, "follow up after failover"
            )
            follow_up = controller.side_questions.asides.items[-1]
            await asyncio.wait_for(controller.side_questions.asides._tasks[follow_up.id], timeout=5)
            assert follow_up.status == "answered"
            assert follow_up.answer == "answered on failover"

            # 5. Bare `/rename` mid-turn uses the failover model and retires its reply.
            retired_before_rename = len(retired_models)
            await controller.names._suggest_name(saved)
            assert saved.info.name == "answered on failover"
            assert len(retired_models) == retired_before_rename + 1

            # 6. Headless `ask_host` with no explicit model uses the failover model and retires it.
            retired_before_host = len(retired_models)
            entry = HostEntry(
                id="h1",
                pid=os.getpid(),
                model="claude:claude-opus-4-6",
                workspace=str(tmp_path),
                session_id=saved.info.id,
                state="working",
            )
            host = SessionHost(entry, directory=tmp_path / "hosts")
            host.controller = controller
            res = await host.ask_aside("status?")
            assert res["answer"] == "answered on failover"
            assert res["model"] == "antigravity:gemini-4-neon"
            assert len(retired_models) == retired_before_host + 1

            # 7. Toggling thinking while adoption is pending leaves the stale agent untouched.
            pre_settings = controller.runtime.agent.model_settings
            controller.set_thinking("scrollback")
            assert controller.activity.thinking_mode == "scrollback"
            assert controller.runtime.agent.model_settings is pre_settings
        finally:
            release_turn.set()
            await asyncio.wait_for(turn_task, timeout=5)
            await controller.side_questions.records_settled()
            await controller.side_questions.asides.close()
            if controller.names.naming_task is not None and not controller.names.naming_task.done():
                controller.names.naming_task.cancel()
                await asyncio.gather(controller.names.naming_task, return_exceptions=True)

        assert not controller.session_model.adopting
        assert controller.runtime.agent.model is agy_adopted_m

    asyncio.run(run())


def test_check_effort_ignores_stale_agent_model_while_failover_is_pending(monkeypatch):
    from types import SimpleNamespace

    from pcode.aside import SideTarget

    app, _ = _make_app("claude:claude-opus-4-6")
    controller = app.controller
    # Simulate a pre-failover agent whose resolved model disagrees with the failover model's
    # effort capability while adoption is pending.
    controller.runtime = SimpleNamespace(
        agent=SimpleNamespace(model=SimpleNamespace(supports_effort=False))
    )
    choice = controller.session_model
    choice.start_on("claude:claude-opus-4-6")
    choice.failed_over(choice.generation, "claude:claude-opus-4-6", "openai-codex:gpt-5.4")
    seen: list[tuple[str, object]] = []

    def fake_effort_setting_accept(name: str, resolved=None):
        seen.append((name, resolved))
        return "openai_reasoning_effort" if resolved is None else None

    monkeypatch.setattr("pcode.session_effort.effort_setting", fake_effort_setting_accept)
    controller.effort.check(SideTarget("", "low"))
    assert seen == [("openai-codex:gpt-5.4", None)]

    # And in reverse: a stale agent that *did* support effort must not mask a failover model
    # whose name does not support effort.
    seen.clear()

    def fake_effort_setting_reject(name: str, resolved=None):
        seen.append((name, resolved))
        return None if resolved is None else "anthropic_thinking"

    monkeypatch.setattr("pcode.session_effort.effort_setting", fake_effort_setting_reject)
    with pytest.raises(ValueError, match="openai-codex:gpt-5.4"):
        controller.effort.check(SideTarget("", "low"))
    assert seen == [("openai-codex:gpt-5.4", None)]
