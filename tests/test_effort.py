import asyncio
from io import StringIO
from types import SimpleNamespace

import pytest
from anthropic_mock import anthropic_response
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.live import AgentRuntime
from pcode.ui import create_prompt


def make_app(model="openai-codex:test", runtime=None):
    output = StringIO()
    runtime = runtime or SimpleNamespace(
        agent=SimpleNamespace(model=None, model_settings={"temperature": 0.5})
    )
    return PreviewApp(
        model=model, runtime=runtime, console=Console(file=output, color_system=None)
    ), output


@pytest.mark.parametrize(
    "model",
    [
        "openai-codex:test",
        "anthropic:claude-opus-4-5",
        "claude:claude-opus-4-5",
        "antigravity:gemini-4-neon",
    ],
)
def test_command_validation_completion_and_defaults(model):
    app, output = make_app(model)
    assert app.current_effort() == "default"
    for level in ("low", "medium", "high", "xhigh"):
        assert not app.handle(f"/effort {level}")
        assert app.current_effort() == level
        assert app.runtime.agent.model_settings["temperature"] == 0.5
    app.handle("/effort invalid")
    assert app.current_effort() == "xhigh"
    assert "Usage: /effort" in output.getvalue()
    app.handle("/effort")
    assert "Effort: xhigh" in output.getvalue()
    app.handle("/effort default")
    assert app.current_effort() == "default"
    assert app.runtime.agent.model_settings == {"temperature": 0.5}
    completions = list(
        SlashCompleter(app.registry).get_completions(Document("/effort "), CompleteEvent())
    )
    assert [item.text for item in completions] == ["low", "medium", "high", "xhigh", "default"]


@pytest.mark.parametrize("model", [None, "groq:llama-3.3-70b"])
def test_unsupported_models_do_not_silently_change_settings(model):
    app, output = make_app(model)
    app.handle("/effort high")
    assert app.runtime.agent.model_settings == {"temperature": 0.5}
    assert (
        "requires an OpenAI/Codex, Anthropic, Claude, Gemini, Antigravity, or Grok model"
        in " ".join(output.getvalue().split())
    )


@pytest.mark.parametrize(
    "model",
    ["openai-codex:gpt-6.3-astra", "openai@work:gpt-6.3-astra-2026-12-01"],
)
def test_persistent_is_session_only_and_excludes_fixed_effort(model):
    from pcode.preferences import model_efforts

    app, output = make_app(model)
    completions = SlashCompleter(app.registry).get_completions(
        Document("/effort p"), CompleteEvent()
    )
    assert [item.text for item in completions] == ["persistent"]
    app.handle("/effort high --save")
    before = app.runtime.agent.model_settings
    app.handle("/effort persistent")
    app.handle("/persistent on")
    assert app.current_effort() == "persistent"
    assert app.runtime.agent.model_settings["pcode_persistent"] is True
    assert "openai_reasoning_effort" not in app.runtime.agent.model_settings
    assert before["openai_reasoning_effort"] == "high"
    assert model_efforts() == {model: "high"}
    assert make_app(model)[0].current_effort() == "high"
    app.handle("/effort")
    assert "Effort: persistent" in output.getvalue()
    app.handle("/persistent off")
    assert app.runtime.agent.model_settings == before
    app.handle("/persistent")
    assert app.current_effort() == "persistent"
    app.handle("/effort low")
    assert app.current_effort() == "low"
    assert "pcode_persistent" not in app.runtime.agent.model_settings
    app.handle("/persistent on")
    app.handle("/effort default")
    assert app.current_effort() == "default"
    assert "pcode_persistent" not in app.runtime.agent.model_settings


@pytest.mark.parametrize(
    "model",
    [None, "openai:gpt-6.2-astra", "openai:gpt-6.3-astra-mini", "openai-chat:gpt-6.3-astra"],
)
def test_persistent_rejects_unsupported_models(model):
    app, output = make_app(model)
    app.handle("/persistent on")
    app.handle("/effort persistent")
    assert "requires GPT-6.3 Astra" in output.getvalue()
    assert "pcode_persistent" not in app.runtime.agent.model_settings
    assert app.controller.effort.own is None


def test_persistent_deadline_and_shortcuts_follow_the_current_turn(monkeypatch):
    from pydantic_ai.messages import ModelResponse, ThinkingPart

    app, _ = make_app("openai:gpt-6.3-astra")
    app.handle("/persistent on")
    app.controller.adjust_effort(1)
    assert app.current_effort() == "persistent"
    monkeypatch.setattr(app.controller, "turn_running", lambda: True)
    deadline = {"type": "reasoning_deadline", "deadline": "2026-12-08T14:00:00Z"}
    app.runtime.context_history = [
        ModelResponse(
            parts=[ThinkingPart("", provider_details={"timing_item": deadline})], run_id="old"
        )
    ]
    app.runtime.context = SimpleNamespace(run_id="new")
    assert not app.controller.reasoning_deadline()
    app.runtime.context_history[0].run_id = "new"
    assert app.controller.reasoning_deadline() == deadline["deadline"]
    app.controller.adjust_effort(-1)
    assert app.current_effort() == "xhigh"


def test_persistent_restores_this_sessions_effort_not_another_sessions_default():
    model = "openai:gpt-6.3-astra"
    app, _ = make_app(model)
    app.handle("/effort high")
    app.handle("/persistent")
    make_app(model)[0].handle("/effort low --save")
    assert app.controller.effort.restart_level == "high"
    app.handle("/persistent")
    assert app.current_effort() == "high"
    assert make_app(model)[0].current_effort() == "low"


def test_persistent_ends_with_the_conversation_or_model(monkeypatch):
    model = "openai-codex:gpt-6.3-astra"
    monkeypatch.setattr("pcode.agent.create_agent", lambda *args: Agent("test"))
    app, _ = make_app(model, AgentRuntime(Agent("test")))
    app.handle("/persistent on")
    assert app.controller.session_state()["effort"] == "persistent"
    app.controller.new("")
    assert app.current_effort() == "default"
    app.handle("/persistent on")
    asyncio.run(app.controller.session_model.switch("openai-codex:other"))
    assert app.current_effort() == "default"
    asyncio.run(app.controller.session_model.switch(model))
    assert app.current_effort() == "default"
    app.runtime.close()


def test_gemini_models_that_do_not_think_are_refused():
    app, output = make_app("google:gemma-3-27b-it")
    app.handle("/effort high")
    assert "thinking" not in app.runtime.agent.model_settings
    assert "google:gemma-3-27b-it has no effort control" in output.getvalue()
    assert app.current_effort() == "n/a"


@pytest.mark.parametrize("model", ["google:gemini-4-neon", "google-cloud:gemini-4-neon"])
def test_gemini_effort_and_readable_thinking_share_one_setting(model):
    """A level wins; without one, the thinking mode decides whether summaries come back."""
    app, _ = make_app(model)
    settings = lambda: app.runtime.agent.model_settings  # noqa: E731
    # The default mode (activity panel) asks for summaries at the model's own level.
    assert settings() == {"temperature": 0.5, "thinking": True}
    assert app.current_effort() == "default"
    for level in ("low", "medium", "high", "xhigh"):
        app.handle(f"/effort {level}")
        assert settings() == {"temperature": 0.5, "thinking": level}
        assert app.current_effort() == level
    # Turning the display off cannot clear a level: Pydantic AI sends one with
    # summaries, and the level is what was asked for.
    app.controller.set_thinking("off")
    assert settings()["thinking"] == "xhigh"
    app.handle("/effort default")
    assert settings() == {"temperature": 0.5}
    app.controller.set_thinking("scrollback")
    assert settings() == {"temperature": 0.5, "thinking": True}
    app.handle("/effort low")
    app.handle("/effort default")
    # Back to the mode's own request, not dropped with the level.
    assert settings() == {"temperature": 0.5, "thinking": True}
    app.adjust_effort(1)
    assert app.current_effort() == "high"


def test_show_thinking_off_says_a_gemini_level_still_returns_summaries():
    app, output = make_app("google:gemini-4-neon")
    app.handle("/effort high")
    app.handle("/show-thinking off")
    assert "Effort high still returns thinking summaries" in output.getvalue()
    app.handle("/effort default")
    app.handle("/show-thinking off")
    assert (
        output.getvalue().rstrip().endswith("Asks for no readable thinking from the next request.")
    )
    # Not on OpenAI, whose effort leaves summaries to the mode.
    app, output = make_app("openai:o4-mini")
    app.handle("/effort high")
    app.handle("/show-thinking off")
    assert "still returns" not in output.getvalue()


def test_gemini_side_calls_take_their_own_effort():
    from pcode.agent import with_effort

    assert with_effort("google:gemini-4-neon", None, None, "low") == {"thinking": "low"}
    assert with_effort("google:gemini-4-neon", None, {"x": 1}, "default") == {"x": 1}


@pytest.mark.parametrize(
    "model",
    ["anthropic:claude-haiku-4-5", "anthropic:claude-sonnet-4-5", "claude:claude-haiku-4-5"],
)
def test_anthropic_models_without_effort_control_are_refused(model):
    """The adapter forwards `anthropic_effort` unchecked, so sending it would 400."""
    app, output = make_app(model)
    app.handle("/effort high")
    assert app.runtime.agent.model_settings == {"temperature": 0.5}
    assert f"{model} has no effort control" in output.getvalue()
    # The footer says so rather than showing a level nothing sends.
    assert app.current_effort() == "n/a"
    # Bare /effort says it too, instead of inviting a command that is refused.
    app.handle("/effort")
    assert "Usage" not in output.getvalue()


def test_default_clears_a_saved_effort_on_a_gated_model():
    """Saved before the gate, or on another machine: it has to be clearable."""
    from pcode.preferences import model_efforts, save_model_effort

    name = "anthropic:claude-haiku-4-5"
    save_model_effort(name, "high")
    app, output = make_app(name)
    app.handle("/effort default")
    assert model_efforts()[name] == "default"
    assert "Cleared the saved effort" in output.getvalue()


def test_effort_before_the_agent_starts_does_not_claim_the_model_lacks_it():
    app, output = make_app("anthropic:claude-opus-4-5")
    app.runtime = SimpleNamespace()
    app.handle("/effort high")
    assert "still starting" in output.getvalue() or "until the agent" in output.getvalue()
    assert "has no effort control" not in output.getvalue()


def test_shortcuts_clamp_and_default_baseline():
    app, _ = make_app()
    app.adjust_effort(1)
    assert app.current_effort() == "high"
    app.adjust_effort(1)
    app.adjust_effort(1)
    assert app.current_effort() == "xhigh"
    app.controller.effort.set("default")
    app.adjust_effort(-1)
    app.adjust_effort(-1)
    assert app.current_effort() == "low"


@pytest.mark.parametrize("busy", [False, True])
def test_real_keybindings_preserve_draft_and_cursor(busy):
    async def run():
        app, _ = make_app()
        app.activity.busy = busy
        app.controller.effort.set("medium")
        with create_pipe_input() as pipe:
            session = create_prompt(
                app.registry,
                activity=app.activity,
                on_effort=app.adjust_effort,
                input=pipe,
                output=DummyOutput(),
            )
            task = asyncio.create_task(session.prompt_async())
            try:

                async def wait_for(predicate):
                    async with asyncio.timeout(5):
                        while not predicate():
                            await asyncio.sleep(0.01)

                await wait_for(lambda: session.app.is_running)
                pipe.send_text("draft\x1b[D\x0e")
                await wait_for(lambda: app.current_effort() == "high")
                assert session.default_buffer.text == "draft"
                assert session.default_buffer.cursor_position == 4
                pipe.send_text("\x10")
                await wait_for(lambda: app.current_effort() == "medium")
                assert session.default_buffer.text == "draft"
                assert session.default_buffer.cursor_position == 4
            finally:
                session.app.exit(result="")
                await task

    asyncio.run(run())


@pytest.mark.parametrize(
    "name, key",
    [
        ("openai-codex:gpt-5", "openai_reasoning_effort"),
        ("anthropic:claude-opus-4-5", "anthropic_effort"),
        ("google:gemini-4-neon", "thinking"),
        ("antigravity:gemini-4-neon", "antigravity_effort"),
    ],
)
def test_effort_changes_apply_from_the_running_turns_next_request(name, key):
    requests = []

    async def model(messages, info):
        # Pydantic AI moves the unified `thinking` level into the request parameters.
        settings = dict(info.model_settings or {})
        settings["thinking"] = info.model_request_parameters.thinking
        requests.append(settings)
        if len(requests) == 1:
            app.adjust_effort(1)
            yield {0: DeltaToolCall(name="ping", json_args="{}")}
        else:
            yield "Done."

    from pydantic_ai.profiles.anthropic import AnthropicModelProfile

    agent = Agent(
        FunctionModel(
            stream_function=model,
            profile=AnthropicModelProfile(anthropic_supports_effort=True, supports_thinking=True),
        )
    )

    @agent.tool_plain
    def ping() -> str:
        return "pong"

    runtime = AgentRuntime(agent)
    app, _ = make_app(model=name, runtime=runtime)
    app.controller.effort.set("low")

    async def run():
        _ = [event async for event in runtime.stream("first")]
        _ = [event async for event in runtime.stream("second")]

    asyncio.run(run())
    # The request in flight keeps its effort; the tool step after it has the new one.
    assert [request[key] for request in requests] == ["low", "medium", "medium"]
    runtime.reset()
    assert app.current_effort() == "medium"


@pytest.mark.parametrize("native_xhigh", [False, True])
def test_anthropic_effort_settings_and_restore(native_xhigh):
    from pcode.preferences import apply_effort, effort_for

    app, _ = make_app("anthropic:claude-opus-4-5")
    agent = app.runtime.agent
    agent.model = SimpleNamespace(
        profile={
            "anthropic_supports_effort": True,
            "anthropic_supports_xhigh_effort": native_xhigh,
        }
    )
    original = agent.model_settings
    app.controller.effort.set("xhigh --save")
    assert agent.model_settings == {
        "temperature": 0.5,
        "anthropic_effort": "xhigh" if native_xhigh else "max",
    }
    assert original == {"temperature": 0.5}
    assert app.current_effort() == "xhigh"
    agent.model_settings = {}
    apply_effort(agent, app.model, effort_for(app.model))
    assert app.current_effort() == "xhigh"
    app.adjust_effort(-1)
    assert agent.model_settings == {"anthropic_effort": "high"}
    app.controller.effort.set("default")
    assert agent.model_settings == {}


def anthropic_request_body(model_name, send):
    """The JSON body one request builds, against a mock Anthropic transport."""
    import json

    import httpx2
    from anthropic import AsyncAnthropic
    from pydantic_ai.models.anthropic import AnthropicModel
    from pydantic_ai.providers.anthropic import AnthropicProvider

    requests = []

    def handle(request):
        requests.append(json.loads(request.content))
        return anthropic_response(
            request,
            {
                "id": "msg_test",
                "type": "message",
                "role": "assistant",
                "model": model_name,
                "content": [{"type": "text", "text": "Done."}],
                "stop_reason": "end_turn",
                "usage": {"input_tokens": 1, "output_tokens": 1},
            },
        )

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as http:
            client = AsyncAnthropic(api_key="synthetic", http_client=http)
            model = AnthropicModel(model_name, provider=AnthropicProvider(anthropic_client=client))
            agent = Agent(model)
            await send(agent)
            await agent.run("Hello")

    asyncio.run(run())
    return requests[0]


@pytest.mark.parametrize("level", ["low", "medium", "high", "xhigh", "default"])
def test_anthropic_request_payload(level):
    async def send(agent):
        app, _ = make_app("anthropic:claude-opus-4-6", AgentRuntime(agent))
        app.controller.effort.set(level)

    body = anthropic_request_body("claude-opus-4-6", send)
    if level == "default":
        assert "effort" not in body.get("output_config", {})
    else:
        assert body["output_config"]["effort"] == ("max" if level == "xhigh" else level)
    assert "openai_reasoning_effort" not in body


def test_an_effort_set_on_a_gated_model_would_still_reach_the_provider():
    """Why pcode gates effort itself: Pydantic AI forwards it without checking.

    The day upstream starts dropping it for a model whose profile reports no
    effort support, this fails and pcode's own gate becomes belt and braces.
    """

    async def send(agent):
        agent.model_settings = {"anthropic_effort": "high"}

    body = anthropic_request_body("claude-haiku-4-5", send)
    assert body["output_config"]["effort"] == "high"


def test_task_session_effort_applies_to_its_model_only_and_is_never_saved():
    from pcode.preferences import model_efforts

    output = StringIO()
    app = PreviewApp(
        model="openai-codex:test",
        runtime=SimpleNamespace(agent=SimpleNamespace(model=None, model_settings={})),
        console=Console(file=output, color_system=None),
        session_effort="high",
    )
    assert app.current_effort() == "high"
    assert "openai-codex:test" not in model_efforts()
    # Another model, or the session after /effort, falls back to the saved level.
    assert app.controller.effort.for_model("openai-codex:other") is None
    app.handle("/effort low")
    assert app.controller.effort.for_model("openai-codex:test") == "low"
    assert app.controller.effort.for_model("openai-codex:other") is None
    assert model_efforts() == {}


def test_effort_is_the_sessions_own_until_saved():
    from pcode.preferences import load_preferences, model_efforts

    app, output = make_app()
    app.handle("/effort high")
    assert "this session only" in output.getvalue()
    assert model_efforts() == {} and "model" not in load_preferences()
    assert make_app()[0].current_effort() == "default"
    # Bare --save keeps the level in use for new sessions, on this model alone.
    app.handle("/effort --save")
    assert model_efforts() == {"openai-codex:test": "high"} and "model" not in load_preferences()
    assert make_app()[0].current_effort() == "high"
    assert make_app("openai-codex:other")[0].current_effort() == "default"


def test_a_picked_effort_comes_back_with_its_session_and_model():
    app, _ = make_app()
    app.handle("/effort high")
    info = SimpleNamespace(model="openai-codex:test", effort=None)
    app.controller._record_settings(info)
    assert info.effort == "high"
    resumed, _ = make_app()
    resumed.controller.effort.adopt(info)
    assert resumed.controller.effort.for_model("openai-codex:test") == "high"
    # Not on another model, nor over a level this start asked for.
    other, _ = make_app("openai-codex:other")
    other.controller.effort.adopt(info)
    assert other.controller.effort.own is None
    resumed.controller.effort.start_at("low")
    resumed.controller.effort.adopt(info)
    assert resumed.controller.effort.own == "low"


def test_task_session_effort_survives_picking_the_first_model_but_not_new():
    output = StringIO()
    app = PreviewApp(
        model=None,
        runtime=SimpleNamespace(agent=SimpleNamespace(model=None, model_settings={})),
        console=Console(file=output, color_system=None),
        session_effort="high",
    )
    # No model yet (no task model, no saved default): the first pick keeps it.
    assert app.controller.effort.for_model("openai-codex:test") == "high"
    app.controller.session_model.start_on("openai-codex:test")
    app.controller.runtime = SimpleNamespace(
        agent=SimpleNamespace(model=None, model_settings={"openai_reasoning_effort": "high"}),
        reset=lambda: None,
        session=None,
    )
    app.controller.new("")
    assert app.controller.effort.own is None
    assert app.current_effort() == "default"
