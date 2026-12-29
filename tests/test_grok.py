"""`grok:` models against `fake_grok.py`, a scripted `grok agent stdio`."""

import asyncio
import json
import sys
from io import StringIO
from pathlib import Path

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import NativeToolCallPart, NativeToolReturnPart, UserPromptPart
from rich.console import Console

from pcode import account_models, antigravity
from pcode.antigravity import AcpError, cached_models, cached_window, own_loop_model
from pcode.app import PreviewApp
from pcode.auth import LoginError
from pcode.claude_sdk.workspace import CWD_SETTING
from pcode.grok import GROK, GrokTranslator
from pcode.models import model_catalog


@pytest.fixture
def fake_grok(tmp_path, monkeypatch):
    """Put the fake on PATH as `grok`; returns a reader for what it received."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    script = bin_dir / "grok"
    fake = Path(__file__).with_name("fake_grok.py")
    script.write_text(f'#!/bin/sh\nexec {sys.executable} -I {fake} "$@"\n')
    script.chmod(0o755)
    log = tmp_path / "grok.jsonl"
    monkeypatch.setenv("FAKE_GROK_LOG", str(log))
    monkeypatch.setenv("PATH", f"{bin_dir}:/usr/bin:/bin")
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setenv("XAI_API_KEY", "synthetic")

    def received(method: str | None = None) -> list[dict]:
        if not log.exists():
            return []
        entries = [json.loads(line) for line in log.read_text().split("\n")[:-1]]
        return [e for e in entries if method is None or e.get("method") == method]

    return received


def run(coro):
    async def main():
        try:
            return await coro
        finally:
            await antigravity.shutdown()

    return asyncio.run(main())


async def streamed(agent: Agent, prompt: str):
    """Run as pcode does: streaming, which is what steering needs."""
    async with agent.run_stream_events(prompt) as events:
        async for event in events:
            pass
    return event.result


def agent(workspace, *, capabilities=(), **settings) -> Agent:
    return Agent(
        own_loop_model("grok:grok-4.7"),
        model_settings={CWD_SETTING: str(workspace), **settings},
        capabilities=list(capabilities),
    )


def test_a_turn_reads_as_pcodes_own_tools_and_counts_tokens_once(fake_grok, tmp_path):
    result = run(agent(tmp_path, antigravity_effort="low").run("hello"))

    # Grok's sub-agent streams on the same connection; its text isn't the answer.
    assert result.output == "done"
    parts = result.response.parts
    call = next(p for p in parts if isinstance(p, NativeToolCallPart))
    returned = next(p for p in parts if isinstance(p, NativeToolReturnPart))
    assert (call.tool_name, call.args) == (
        "run_command",
        {"command": "echo hi", "purpose": "Say hi"},
    )
    assert (returned.content, returned.outcome) == ("hi\n", "success")
    # Grok's input count includes what it read from cache.
    usage = result.response.usage
    assert (usage.input_tokens, usage.cache_read_tokens, usage.output_tokens) == (100, 60, 20)
    assert result.response.provider_name == "grok"
    assert result.response.provider_details["context_used"] == 120
    assert cached_window("grok-4.7", "grok") == 256000
    assert cached_models("grok") == ("grok-4.7", "grok-4.6")
    assert cached_models() == ()  # Antigravity's list is its own.
    start = fake_grok()[0]
    assert start["keys"] == []  # An API key would bill instead of the plan.
    assert start["asks"] == "0"  # Its question form has nowhere to show.
    assert "--no-leader" in start["argv"]
    changes = [e["params"] for e in fake_grok("session/set_config_option")]
    assert [(c["configId"], c["value"]) for c in changes] == [
        ("model", "grok-4.7"),
        ("reasoning_effort", "low"),
    ]


@pytest.mark.parametrize("supported", [True, False])
def test_steering_joins_the_running_turn_or_queues(fake_grok, tmp_path, monkeypatch, supported):
    from pcode.steering import STEERING_REMINDER, Steering

    if not supported:
        monkeypatch.setenv("FAKE_GROK_NO_INTERJECT", "1")
    queue: list = []

    def take():
        taken = list(queue)
        queue.clear()
        return taken

    steering = Steering(take, lambda: bool(queue), reminder=STEERING_REMINDER)

    async def go():
        turn = asyncio.create_task(streamed(agent(tmp_path, capabilities=[steering]), "STEER"))
        while not fake_grok("session/prompt") and not turn.done():
            await asyncio.sleep(0.02)
        queue.append("also this")
        async with asyncio.timeout(10):
            return await turn

    result = run(go())
    assert [e["params"]["text"] for e in fake_grok("_x.ai/interject")] == ["also this"]
    prompts = [e["params"]["prompt"][0]["text"] for e in fake_grok("session/prompt")]
    if supported:
        assert result.output == "working heard: also this"
        assert prompts == ["STEER"]
    else:
        assert prompts == ["STEER", "also this"]
    request = result.all_messages()[-2]
    asked = [p.content for p in request.parts if isinstance(p, UserPromptPart)]
    assert asked == ["STEER", "also this"]


def test_a_message_awaiting_groks_answer_survives_a_cancel(fake_grok, tmp_path, monkeypatch):
    """Cancelled mid-interject, the session still knows what it was told."""
    from pcode.steering import Steering

    monkeypatch.setenv("FAKE_GROK_SLOW_INTERJECT", "1")
    queue: list = []
    committed: list = []

    def take(*, defer_commit=False):
        taken = list(queue)
        queue.clear()
        return taken

    steering = Steering(take, lambda: bool(queue), commit_messages=committed.extend)
    lead = agent(tmp_path, capabilities=[steering])

    async def go():
        turn = asyncio.create_task(streamed(lead, "STEER"))
        while not fake_grok("session/prompt") and not turn.done():
            await asyncio.sleep(0.02)
        queue.append("also this")
        async with asyncio.timeout(10):
            while not fake_grok("_x.ai/interject"):
                await asyncio.sleep(0.02)
        turn.cancel()
        await asyncio.gather(turn, return_exceptions=True)
        return list(lead.model._session.interrupted)

    assert run(go()) == ["STEER\nalso this"]
    assert committed == ["also this"]


def test_a_slow_answer_to_steering_does_not_send_it_twice(monkeypatch):
    from pcode import grok

    monkeypatch.setattr(grok, "INTERJECT_TIMEOUT", 0.01)

    class Slow:
        async def request(self, method, params):
            await asyncio.sleep(5)

    blocks = [{"type": "text", "text": "hi"}]
    assert asyncio.run(GROK.steer(Slow(), "s", blocks)) is True


def test_a_worker_waits_for_its_background_command(fake_grok, tmp_path, monkeypatch):
    """Nothing can wake a finished worker, so its turn outlasts the command."""
    monkeypatch.setattr(antigravity, "DEFERRED_FINALIZE_DEBOUNCE", 0.2)
    # Real Grok takes seconds between a command ending and saying so.
    monkeypatch.setenv("FAKE_GROK_REPORT_DELAY", "0.6")
    worker = Agent(
        own_loop_model("grok:grok-4.7", worker=True), model_settings={CWD_SETTING: str(tmp_path)}
    )
    result = run(worker.run("BACKGROUND"))
    assert result.output.endswith("it finished")


def test_background_work_is_forgotten_once_ended_or_too_old(monkeypatch):
    from pcode import grok

    def task(translator, kind, **update):
        params = {"sessionId": "s", "update": {"sessionUpdate": kind, **update}}
        translator.incoming({"method": "_x.ai/session_notification", "params": params})

    early = GrokTranslator()  # The end can overtake the launch.
    task(early, "subagent_finished", child_session_id="c")
    task(early, "subagent_spawned", child_session_id="c")
    assert not early.busy()
    lost = GrokTranslator()
    task(lost, "subagent_spawned", child_session_id="c")
    assert lost.busy()
    monkeypatch.setattr(grok, "SUBAGENT_WAIT_LIMIT", -1)
    assert not lost.busy()


def test_a_plan_is_shown_as_the_answer(fake_grok, tmp_path):
    result = run(agent(tmp_path).run("PLAN"))
    assert result.output.strip() == "# The plan\n\nDo it."


def test_a_background_command_wakes_the_conversation(fake_grok, tmp_path):
    async def go():
        lead = agent(tmp_path)
        model = lead.model
        woken = asyncio.Event()
        model.wake_listener = woken.set
        first = await lead.run("BACKGROUND")
        # Idle retirement would kill the command.
        assert model._session.connection.working() and model.has_background_work()
        async with asyncio.timeout(5):
            await woken.wait()
        with model.continuation():
            second = await lead.run(message_history=first.all_messages(), user_prompt="wake")
        assert not model._session.connection.working()
        return first.output, second.output

    assert run(go()) == ("started", "it finished")


def test_signed_out_names_the_way_in(fake_grok, tmp_path, monkeypatch):
    monkeypatch.setenv("FAKE_GROK_SIGNED_OUT", "1")
    with pytest.raises(AcpError, match=r"Grok Build: Authentication required.*/login grok"):
        run(agent(tmp_path).run("hello"))


def test_a_missing_cli_says_where_to_get_it(monkeypatch, tmp_path):
    monkeypatch.setenv("PATH", str(tmp_path))
    with pytest.raises(ValueError, match="Grok Build CLI"):
        own_loop_model("grok:grok-4.7")


def test_login_shows_the_link_and_reports_failure(fake_grok, monkeypatch):
    from pcode.grok_login import grok_login

    notes: list[str] = []
    asyncio.run(grok_login(notes.append, open_browser=False))
    assert "https://example.test/login" in notes
    monkeypatch.setenv("FAKE_GROK_LOGIN_EXIT", "1")
    with pytest.raises(LoginError, match="did not complete"):
        asyncio.run(grok_login(notes.append, open_browser=False))


# Before the suite stubs it out.
FETCH = account_models.fetch
OFFERED = ("grok-4.7", "claude-opus-5-6", "gpt-6-luna")


@pytest.fixture
def new_process(monkeypatch):
    monkeypatch.setattr(account_models, "fetch", FETCH)
    monkeypatch.setattr(account_models, "_retry_at", {})


def test_the_picker_offers_every_account_model_before_any_session(
    fake_grok, new_process, monkeypatch
):
    app = PreviewApp(model="grok:grok-4.7", console=Console(file=StringIO()))
    shown = []

    async def choose(values, providers, current):
        shown.extend(values)

    monkeypatch.setattr(app.controller.view, "choose_model", choose)
    assert model_catalog({"grok"}) == ["grok:grok-4.7"]
    asyncio.run(app.controller.model_commands.pick("grok:grok-4.7"))
    assert {f"grok:{name}" for name in OFFERED} <= set(shown)
    assert not fake_grok("session/new")


def test_the_model_list_is_asked_for_again_only_when_stale_or_forced(
    fake_grok, new_process, monkeypatch
):
    def asked() -> int:
        return sum("models" in entry for entry in fake_grok())

    account_models.refresh({"grok"})
    assert cached_models("grok") == OFFERED
    monkeypatch.setattr(account_models, "RETRY_SECONDS", 0.0)
    monkeypatch.setattr(account_models, "_retry_at", {})
    account_models.refresh({"grok"})
    assert asked() == 1  # The same day.
    monkeypatch.setattr(account_models, "FRESH_SECONDS", 0)
    account_models.refresh({"grok"})
    assert asked() == 2
    account_models.refresh({"grok"}, force=True)
    assert asked() == 3


def test_signing_in_elsewhere_is_noticed_after_a_pause(fake_grok, new_process, monkeypatch):
    monkeypatch.setenv("FAKE_GROK_SIGNED_OUT", "1")
    account_models.refresh({"grok"})
    monkeypatch.delenv("FAKE_GROK_SIGNED_OUT")
    account_models.refresh({"grok"})
    assert cached_models("grok") == ()  # Not asked again straight away.
    monkeypatch.setattr(account_models, "_retry_at", {})
    account_models.refresh({"grok"})
    assert cached_models("grok") == OFFERED


def test_a_signed_out_listing_is_not_kept(fake_grok, new_process, monkeypatch):
    monkeypatch.setenv("FAKE_GROK_SIGNED_OUT", "1")
    account_models.refresh({"grok"})
    assert cached_models("grok") == ()
    assert model_catalog({"grok"}) == ["grok:grok-4.7"]


def translate_tool(**update) -> dict:
    params = {"sessionId": "s", "update": {"sessionUpdate": "tool_call", **update}}
    [message] = GrokTranslator().incoming({"method": "session/update", "params": params})
    return message["params"]["update"]


def test_edits_and_mcp_calls_take_pcodes_names():
    edit = translate_tool(
        toolCallId="e",
        title="search_replace",
        rawInput={"file_path": "/a", "old_string": "x", "new_string": "y"},
        _meta={"x.ai/tool": {"name": "search_replace"}},
    )
    assert edit["name"] == "edit_file" and "title" not in edit
    assert edit["rawInput"] == {"path": "/a", "old_text": "x", "new_text": "y"}
    call = translate_tool(
        toolCallId="m",
        title="use_tool",
        rawInput={"tool_name": "pcode__delegate_task", "tool_input": {"task": "t"}},
        _meta={"x.ai/tool": {"name": "use_tool"}},
    )
    assert (call["name"], call["rawInput"]) == ("mcp_pcode_delegate_task", {"task": "t"})


def test_instructions_use_groks_tool_names():
    from pcode.antigravity_tools import CONDUCTOR_ANTIGRAVITY_NOTE, DELEGATION_PROMPT_NOTE

    text = GROK.phrase(DELEGATION_PROMPT_NOTE + CONDUCTOR_ANTIGRAVITY_NOTE)
    assert "`pcode__delegate_task`" in text and "`spawn_subagent`" in text
    assert not any(word in text for word in ("mcp_pcode", "invoke_subagent", "Antigravity"))


def test_grok_runs_in_the_workspace_with_no_request_timeout(fake_grok, tmp_path):
    from pcode.claude_sdk import ClaudeWorkspace
    from pcode.stream_timeout import timeout_settings

    workspace = tmp_path / "worktree"
    workspace.mkdir()
    lead = Agent(own_loop_model("grok:grok-4.7"), capabilities=[ClaudeWorkspace(workspace)])
    run(lead.run("hello"))
    assert fake_grok("session/new")[0]["params"]["cwd"] == str(workspace)
    assert timeout_settings(lead.model) == {}


def test_a_side_question_keeps_the_agent_and_leaves_the_conversation(fake_grok):
    side = own_loop_model("grok:grok-4.7").fresh(side=True)
    assert (side.system, side.model_name, side._side) == ("grok", "grok-4.7", True)
