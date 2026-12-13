"""`subagent_models`: which models `delegate_task` may run a sub-agent on."""

import asyncio
import json
from io import StringIO

from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from pydantic_ai import Agent
from pydantic_ai.messages import ToolReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from retry_parts import is_retry
from rich.console import Console

from pcode import agent as agent_module
from pcode.agent import SideModel, create_coder, subagent_menu
from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.live import AgentRuntime
from pcode.preferences import save_preferences, subagent_models


def fake_side_model(models):
    """A `side_model` stand-in resolving only the names in `models`."""

    def resolve(name, effort="", session=None):
        if name not in models:
            raise ValueError(f"Cannot use {name}: no credentials")
        return SideModel(name, models[name], {"temperature": 0.5})

    return resolve


def test_the_setting_reads_as_ordered_unique_names():
    assert subagent_models() == []
    save_preferences(subagent_models="b:y,a:x,b:y")
    assert subagent_models() == ["b:y", "a:x"]


def test_the_menu_keeps_resolvable_models_and_reports_the_rest(monkeypatch):
    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(agent_module, "side_model", fake_side_model({"a:x": model}))
    menu, problems = subagent_menu(["a:x", "b:y"])
    assert list(menu) == ["a:x"]
    assert menu["a:x"].model is model and menu["a:x"].settings == {"temperature": 0.5}
    assert problems == ["Cannot use b:y: no credentials"]


def test_a_delegation_runs_on_the_model_it_picks(tmp_path, monkeypatch):
    """The worker keeps its tools but answers from the chosen menu model."""
    seen = {}

    async def child(messages, info):
        seen["tools"] = {tool.name for tool in info.function_tools}
        seen["settings"] = info.model_settings
        yield "from the other provider"

    monkeypatch.setattr(
        agent_module,
        "side_model",
        fake_side_model({"other:big": FunctionModel(stream_function=child)}),
    )
    save_preferences(subagent_models="other:big")

    async def parent(messages, info):
        delegate = next(tool for tool in info.function_tools if tool.name == "delegate_task")
        seen["model"] = delegate.parameters_json_schema["properties"]["model"]
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "done"
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {"agent_name": "worker", "task": "Look around", "model": "other:big"}
                ),
                tool_call_id="call",
            )
        }

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=parent), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        async for _ in runtime.stream("Delegate it"):
            pass

    asyncio.run(run())
    # Any provider:model name is accepted; the menu only resolves some up front.
    assert seen["model"]["type"] == "string" and "enum" not in seen["model"]
    assert (
        "read_file" in seen["tools"]
        and "delegate_task" in seen["tools"]
        and "task_worktree" not in seen["tools"]
    )
    # The option's own settings (its defaults and saved /effort) reach the child.
    assert seen["settings"]["temperature"] == 0.5
    returned = [
        part.content
        for message in runtime.history
        for part in message.parts
        if isinstance(part, ToolReturnPart)
    ]
    assert returned == [
        "---\nworker_id: w1\nworkspace_mode: shared\nmodel: other:big\n---\n\n"
        "from the other provider"
    ]


def test_a_worker_without_delegation_resolves_no_models(tmp_path, monkeypatch):
    def refuse(name, effort="", session=None):
        raise AssertionError("an isolated child resolved the menu")

    monkeypatch.setattr(agent_module, "side_model", refuse)
    save_preferences(subagent_models="a:x")
    create_coder(tmp_path, delegation=False)


def test_a_terminal_completes_btw_models_from_a_host_that_predates_completer_names():
    from pcode.remote import RemoteController, _proxy
    from pcode.ui import Activity

    controller = RemoteController(None, Activity())
    old = _proxy({"name": "/btw", "description": "", "models": True}, controller)
    new = _proxy(
        {"name": "/subagents", "description": "", "completer": "model_list_completions"}, controller
    )
    unknown = _proxy({"name": "/x", "description": "", "completer": "subagents"}, controller)
    assert old.argument_completer == controller.aside_completions
    assert new.argument_completer == controller.model_list_completions
    assert unknown.argument_completer is None


def test_a_delegation_runs_on_a_model_off_the_menu(tmp_path, monkeypatch):
    """Without /subagents, `model` still takes any name, resolved when used."""
    seen = {}

    async def child(messages, info):
        yield "second opinion"

    resolve = fake_side_model({"other:big": FunctionModel(stream_function=child)})
    resolved = []

    def counting(name, effort="", session=None):
        resolved.append(name)
        return resolve(name, effort)

    monkeypatch.setattr(agent_module, "side_model", counting)

    async def parent(messages, info):
        parts = [p for m in messages for p in m.parts]
        retries = [p for p in parts if is_retry(p)]
        returns = [p for p in parts if isinstance(p, ToolReturnPart) and not is_retry(p)]
        if len(returns) == 2:
            seen["returned"] = [r.content for r in returns]
            yield "done"
            return
        name = "other:big" if retries else "nope:z"
        if retries:
            seen["retry"] = retries[0].content
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps({"agent_name": "worker", "task": "Review", "model": name}),
                tool_call_id=f"call-{name}-{len(returns)}",
            )
        }

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=parent), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        async for _ in runtime.stream("Get a second opinion"):
            pass

    asyncio.run(run())
    assert "Cannot use nope:z: no credentials" in seen["retry"]
    from pcode.worker_channel import report_text

    assert [report_text(r) for r in seen["returned"]] == ["second opinion"] * 2
    # A name is resolved once, then reused; a failed one is not remembered.
    assert resolved == ["nope:z", "other:big"]


def test_the_command_sets_lists_and_clears_the_models(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(agent_module, "side_model", fake_side_model({"a:x": model, "b:y": model}))
    output = StringIO()
    app = PreviewApp(console=Console(file=output, width=200), workspace=tmp_path, model="test")
    controller = app.controller

    async def scenario():
        await app._initialize_runtime()
        await controller.run_command("/subagents")
        assert "No sub-agent models" in output.getvalue()

        await controller.run_command("/subagents a:x b:y a:x")
        assert subagent_models() == ["a:x", "b:y"]
        assert controller.reload_requested
        await controller.reload_extensions()
        assert "Sub-agent models: a:x, b:y. Reloading." in output.getvalue()

        # A name that does not resolve is refused, and nothing is saved.
        await controller.run_command("/subagents a:x nope:z")
        assert "Cannot use nope:z: no credentials" in output.getvalue()
        assert subagent_models() == ["a:x", "b:y"]
        assert not controller.reload_requested

        # One saved earlier that no longer resolves is listed as left out.
        save_preferences(subagent_models="a:x,gone:q")
        await controller.run_command("/subagents")
        assert "    a:x\n  Unavailable, left out: Cannot use gone:q" in output.getvalue()

        await controller.run_command("/subagents off")
        assert subagent_models() == []
        await controller.reload_extensions()
        app.runtime.close()

    asyncio.run(scenario())


def test_setting_models_waits_for_the_running_turn(tmp_path, monkeypatch):
    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(agent_module, "side_model", fake_side_model({"a:x": model}))
    output = StringIO()
    app = PreviewApp(console=Console(file=output, width=200), workspace=tmp_path, model="test")

    async def scenario():
        await app._initialize_runtime()
        app.activity.busy = True
        await app.controller.run_command("/subagents a:x")
        app.activity.busy = False
        app.runtime.close()

    asyncio.run(scenario())
    assert "/reload is unavailable while working" in output.getvalue()
    assert subagent_models() == []


def test_an_unsaved_choice_is_refused_without_reloading(tmp_path, monkeypatch):
    from pcode import controller as controller_module

    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(agent_module, "side_model", fake_side_model({"a:x": model}))

    def fail(**updates):
        raise OSError("read-only")

    monkeypatch.setattr(controller_module, "save_preferences", fail)
    output = StringIO()
    app = PreviewApp(console=Console(file=output, width=200), workspace=tmp_path, model="test")

    async def scenario():
        await app._initialize_runtime()
        await app.controller.run_command("/subagents a:x")
        assert not app.controller.reload_requested
        app.runtime.close()

    asyncio.run(scenario())
    text = output.getvalue()
    assert "Could not save subagent_models: read-only" in text
    assert "overrides" not in text


def test_a_workspace_setting_is_named_and_not_shadowed_by_a_user_choice(tmp_path, monkeypatch):
    from pcode import preferences

    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(agent_module, "side_model", fake_side_model({"a:x": model, "b:y": model}))
    (tmp_path / ".pcode").mkdir()
    (tmp_path / ".pcode" / "preferences.json").write_text('{"subagent_models": "a:x"}')
    monkeypatch.setattr(preferences, "_project_root", tmp_path)
    output = StringIO()
    app = PreviewApp(console=Console(file=output, width=200), workspace=tmp_path, model="test")

    async def scenario():
        await app._initialize_runtime()
        await app.controller.run_command("/subagents")
        await app.controller.run_command("/subagents b:y")
        assert not app.controller.reload_requested
        app.runtime.close()

    asyncio.run(scenario())
    text = output.getvalue()
    assert "set by this workspace's .pcode/preferences.json:\n    a:x" in text
    assert "change it with pcode config project set|unset subagent_models" in text
    assert "subagent_models" not in preferences.read_preferences()


def test_a_name_outside_the_catalog_is_saved_with_a_warning(tmp_path, monkeypatch):
    model = FunctionModel(lambda messages, info: None)
    monkeypatch.setattr(
        agent_module, "side_model", fake_side_model({"a:x": model, "a:typo": model})
    )
    output = StringIO()
    app = PreviewApp(console=Console(file=output, width=200), workspace=tmp_path, model="test")
    monkeypatch.setattr(app.controller, "model_suggestions", lambda: ["a:x"])

    async def scenario():
        await app._initialize_runtime()
        await app.controller.run_command("/subagents a:x a:typo")
        await app.controller.reload_extensions()
        app.runtime.close()

    asyncio.run(scenario())
    assert "Not in the /model catalog, so check the spelling: a:typo" in output.getvalue()
    assert subagent_models() == ["a:x", "a:typo"]


def test_model_names_complete_for_every_word(monkeypatch):
    app = PreviewApp(console=Console(file=StringIO()))
    monkeypatch.setattr(
        app.controller,
        "model_suggestions",
        lambda: ["anthropic:claude-opus", "openai-codex:gpt-6-astra", "openai:gpt-6"],
    )
    completer = SlashCompleter(app.registry)

    def complete(text):
        return [
            (item.text, item.start_position)
            for item in completer.get_completions(Document(text), CompleteEvent())
        ]

    assert complete("/subagents ") == [
        ("off", 0),
        ("anthropic:claude-opus", 0),
        ("openai-codex:gpt-6-astra", 0),
        ("openai:gpt-6", 0),
    ]
    assert complete("/subagents o") == [
        ("off", -1),
        ("anthropic:claude-opus", -1),
        ("openai-codex:gpt-6-astra", -1),
        ("openai:gpt-6", -1),
    ]
    assert complete("/subagents astra") == [("openai-codex:gpt-6-astra", -5)]
    # Later words complete too, without repeating a name already typed.
    assert complete("/subagents openai-codex:gpt-6-astra gpt") == [("openai:gpt-6", -3)]
    assert complete("/subagents anthropic:claude-opus ") == [
        ("openai-codex:gpt-6-astra", 0),
        ("openai:gpt-6", 0),
    ]
    # `off` stands alone.
    assert complete("/subagents off ") == []


def test_a_bare_delegation_model_resolves_under_the_sessions_provider(tmp_path, monkeypatch):
    """On a `claude:` session, `claude-fable-5-2` is `claude:`, never `anthropic:`."""
    seen = {}

    async def child(messages, info):
        yield "from fable"

    resolve = fake_side_model({"claude:claude-fable-5-2": FunctionModel(stream_function=child)})
    resolved = []

    def counting(name, effort="", session=None):
        resolved.append(name)
        return resolve(name, effort)

    monkeypatch.setattr(agent_module, "side_model", counting)

    async def parent(messages, info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            seen["returned"] = [
                p.content for m in messages for p in m.parts if isinstance(p, ToolReturnPart)
            ]
            yield "done"
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {"agent_name": "worker", "task": "Review", "model": "claude-fable-5-2"}
                ),
                tool_call_id="call",
            )
        }

    session = FunctionModel(stream_function=parent, model_name="claude-opus-5-5")
    session._system = "claude"
    runtime = AgentRuntime(Agent(session, capabilities=[create_coder(tmp_path)]))

    async def run():
        async for _ in runtime.stream("Ask fable"):
            pass

    asyncio.run(run())
    assert resolved == ["claude:claude-fable-5-2"]
    assert seen["returned"] == [
        "---\nworker_id: w1\nworkspace_mode: shared\nmodel: claude:claude-fable-5-2\n---\n\n"
        "from fable"
    ]


def test_a_bare_menu_key_is_used_as_configured(tmp_path, monkeypatch):
    """A bare /subagents name keeps its menu entry rather than being qualified past it."""
    seen = {}

    async def child(messages, info):
        yield "from fable"

    resolve = fake_side_model({"claude-fable-5-2": FunctionModel(stream_function=child)})
    resolved = []

    def counting(name, effort="", session=None):
        resolved.append(name)
        return resolve(name, effort)

    monkeypatch.setattr(agent_module, "side_model", counting)

    async def parent(messages, info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            seen["returned"] = [
                p.content for m in messages for p in m.parts if isinstance(p, ToolReturnPart)
            ]
            yield "done"
            return
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {"agent_name": "worker", "task": "Review", "model": "claude-fable-5-2"}
                ),
                tool_call_id="call",
            )
        }

    save_preferences(subagent_models="claude-fable-5-2")
    session = FunctionModel(stream_function=parent, model_name="claude-opus-5-5")
    session._system = "claude"
    runtime = AgentRuntime(Agent(session, capabilities=[create_coder(tmp_path)]))

    async def run():
        async for _ in runtime.stream("Ask fable"):
            pass

    asyncio.run(run())
    # Resolved once, for the menu, and never again under `claude:`.
    assert resolved == ["claude-fable-5-2"]
    assert seen["returned"] == [
        "---\nworker_id: w1\nworkspace_mode: shared\nmodel: claude-fable-5-2\n---\n\nfrom fable"
    ]


def test_unconfigured_delegate_schema_lists_offered_models_and_stays_stable(tmp_path, monkeypatch):
    """Without /subagents, `delegate_task` suggests `offered_models()` and freezes the schema."""
    from pcode import models as models_module

    offered = ["claude:claude-opus-5-5", "openai-codex:gpt-6.2-sol"]
    monkeypatch.setattr(models_module, "offered_models", lambda: list(offered))

    async def child(messages, info):
        yield "ok"

    monkeypatch.setattr(
        agent_module,
        "side_model",
        fake_side_model({"claude:claude-opus-5-5": FunctionModel(stream_function=child)}),
    )
    descriptions: list[str] = []

    async def parent(messages, info):
        delegate = next(tool for tool in info.function_tools if tool.name == "delegate_task")
        descriptions.append(delegate.parameters_json_schema["properties"]["model"]["description"])
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "done"
            return
        # Mutate the live catalog before the next request: the frozen schema must not drift.
        offered.append("google:gemini-4-neon")
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps(
                    {"agent_name": "worker", "task": "Check", "model": "claude:claude-opus-5-5"}
                ),
                tool_call_id="call",
            )
        }

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=parent), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        async for _ in runtime.stream("First turn"):
            pass
        async for _ in runtime.stream("Second turn"):
            pass

    asyncio.run(run())
    assert len(descriptions) >= 3
    assert "such as: claude:claude-opus-5-5, openai-codex:gpt-6.2-sol." in descriptions[0]
    assert "google:gemini-4-neon" not in descriptions[-1]
    assert len(set(descriptions)) == 1


def test_configured_subagents_omit_offered_models_from_delegate_schema(tmp_path, monkeypatch):
    """When `/subagents` is set, the schema does not override it with `offered_models()`."""
    from pcode import models as models_module

    monkeypatch.setattr(
        models_module,
        "offered_models",
        lambda: ["claude:claude-opus-5-5", "openai-codex:gpt-6.2-sol"],
    )
    monkeypatch.setattr(
        agent_module,
        "side_model",
        fake_side_model({"other:big": FunctionModel(lambda messages, info: None)}),
    )
    save_preferences(subagent_models="other:big")
    seen = {}

    async def parent(messages, info):
        delegate = next(tool for tool in info.function_tools if tool.name == "delegate_task")
        seen["description"] = delegate.parameters_json_schema["properties"]["model"]["description"]
        yield "done"

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=parent), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        async for _ in runtime.stream("Hello"):
            pass

    asyncio.run(run())
    assert "claude:claude-opus-5-5" not in seen["description"]
    assert "openai-codex:gpt-6.2-sol" not in seen["description"]


def test_dynamic_routing_emits_worker_status_model_and_frontmatter(tmp_path, monkeypatch):
    """When dynamic routing picks a worker model, live WorkerStatus and frontmatter carry it."""
    from pcode.runtime import ToolSummary, WorkerStatus
    from pcode.worker_channel import parse_frontmatter

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    (tmp_path / "implementation-routing.json").write_text(
        json.dumps({"mode": "manual", "models": ["antigravity:gemini-4-neon"]}),
        encoding="utf-8",
    )

    async def child(messages, info):
        yield "Implemented."

    monkeypatch.setattr(
        agent_module,
        "side_model",
        fake_side_model({"antigravity:gemini-4-neon": FunctionModel(stream_function=child)}),
    )

    async def parent(messages, info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "All set."
            return
        # Lead intentionally omits `model` as instructed under dynamic routing.
        yield {
            0: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps({"agent_name": "worker", "task": "Implement feature"}),
                tool_call_id="call-routed",
            )
        }

    session = FunctionModel(stream_function=parent, model_name="claude-opus-5-5")
    session._system = "claude"
    runtime = AgentRuntime(Agent(session, capabilities=[create_coder(tmp_path)]))

    async def run():
        return [event async for event in runtime.stream("Build it")]

    events = asyncio.run(run())
    statuses = [e for e in events if isinstance(e, WorkerStatus) and e.call_id == "call-routed"]
    assert any(s.model == "antigravity:gemini-4-neon" for s in statuses)

    summary = next(e for e in events if isinstance(e, ToolSummary) and e.call_id == "call-routed")
    parsed = parse_frontmatter(summary.result or "")
    assert parsed is not None
    assert parsed[0]["model"] == "antigravity:gemini-4-neon"


def test_model_label_unwraps_wrapper_and_failover_models():
    from pcode.antigravity import AntigravityModel
    from pcode.fallback_chains import FailoverCandidate, FailoverModel
    from pcode.isolated_delegation import _model_label
    from pcode.stream_timeout import _IdleTimeoutModel

    inner = AntigravityModel("gemini-4-neon", worker=True)
    wrapped = _IdleTimeoutModel(inner, timeout=60)
    assert _model_label(wrapped) == "antigravity:gemini-4-neon"

    candidate = FailoverCandidate(spec="claude@work:claude-opus-5-5", group=0)
    failover = FailoverModel("chain:fast", [candidate], [inner])
    assert _model_label(_IdleTimeoutModel(failover, timeout=60)) == "claude@work:claude-opus-5-5"

    # Guard against recursive MagicMock attributes hanging the unwrapper.
    from unittest.mock import MagicMock

    assert _model_label(MagicMock()) == ""
