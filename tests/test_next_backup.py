"""Before a plan runs out, sessions compact to fit the smaller model that takes over."""

import asyncio
import time
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import (
    ModelRequest,
    ModelResponse,
    TextPart,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.models.function import FunctionModel
from pydantic_ai.usage import RequestUsage

from pcode import auto_model
from pcode import next_backup as next_backup_module
from pcode.auto_model import Budget
from pcode.compaction import CompactionResult
from pcode.fallback_chains import FailoverModel
from pcode.live import AgentRuntime
from pcode.next_backup import NextBackup, compact_idle, next_backup

BIG = "claude:claude-opus-5-6"
SMALL = "openai-codex:gpt-6.3-astra"
SUMMARY = "## Goal and constraints\nFix auth.\n## Verification\nTests failed; not yet fixed."


def spend(**used) -> None:
    """Record how much of each plan is used up."""
    for provider, percent in used.items():
        window = {"key": "weekly", "used_percent": percent, "reset_at": time.time() + 9999}
        auto_model.record_usage(provider.replace("_", "-"), {"windows": [window]})


@pytest.fixture(autouse=True)
def windows(monkeypatch):
    sizes = {BIG: 1_000_000, SMALL: 20_000}
    monkeypatch.setattr(next_backup_module, "_windows", sizes)
    monkeypatch.setattr(next_backup_module, "_unknown", {})
    return sizes


def history(tokens=50_000):
    return [
        ModelRequest(parts=[UserPromptPart("Fix auth")]),
        ModelResponse(parts=[ToolCallPart("read_file", {"path": "auth.py"}, "read-1")]),
        ModelRequest(parts=[ToolReturnPart("read_file", "important failure " * 6000, "read-1")]),
        ModelResponse(parts=[TextPart("Still working")], usage=RequestUsage(input_tokens=tokens)),
    ]


def session(summaries, *, fail=False):
    """A runtime on a chain from the big model to the small one, which must never answer."""

    async def big(messages, info):
        if "context summarization assistant" in (info.instructions or ""):
            summaries.append(messages)
            if fail:
                raise ValueError("no summary")
            yield SUMMARY
        else:
            yield "continuing"

    async def small(messages, info):
        pytest.fail("the backup answered")
        yield ""

    chain = FailoverModel.from_models(
        "chain:x",
        [(BIG, FunctionModel(stream_function=big)), (SMALL, FunctionModel(stream_function=small))],
    )
    runtime = AgentRuntime(Agent(chain))
    runtime.history = history()
    return runtime


async def turn(runtime) -> list[str]:
    notices = []
    runtime.compaction_notice = notices.append
    async for _ in runtime.stream("Continue"):
        pass
    return notices


@pytest.fixture
def big_window(monkeypatch):
    """The conversation's own (scripted) model has room to spare."""
    monkeypatch.setattr("pcode.compaction.effective_window", lambda model: 1_000_000)


def test_a_turn_compacts_to_fit_the_backup_once_the_plan_is_nearly_used_up(big_window):
    spend(claude=95)
    summaries = []
    runtime = session(summaries)
    notices = asyncio.run(turn(runtime))
    assert len(summaries) == 1
    assert SMALL in notices[0] and "5% left" in notices[0]
    assert "Tests failed; not yet fixed." in str(runtime.history)


@pytest.mark.parametrize("why", ["plan has room", "backup is as big", "backup used up", "off"])
def test_a_turn_keeps_its_whole_history_when_no_smaller_backup_is_near(big_window, windows, why):
    spend(claude=50 if why == "plan has room" else 95)
    if why == "backup used up":
        auto_model.mark_limited("openai-codex")
    if why == "backup is as big":
        windows[SMALL] = 1_000_000
    summaries = []
    runtime = session(summaries)
    runtime.auto_compact = why != "off"
    assert asyncio.run(turn(runtime)) == []
    assert summaries == []
    assert "important failure" in str(runtime.history)


def test_a_failed_compaction_for_the_backup_does_not_fail_the_turn(big_window):
    spend(claude=95)
    runtime = session([], fail=True)
    notices = asyncio.run(turn(runtime))
    assert "continuing with all of it" in notices[-1]
    assert "continuing" in str(runtime.history[-1])


def test_a_needed_compaction_too_big_for_the_backup_still_counts(monkeypatch, windows):
    monkeypatch.setattr("pcode.compaction.effective_window", lambda model: 50_000)
    windows[SMALL] = 100
    spend(claude=95)
    summaries = []
    runtime = session(summaries)
    notices = asyncio.run(turn(runtime))
    assert summaries and "Context compacted" in notices[-1]
    assert "Tests failed; not yet fixed." in str(runtime.history)


def test_lookahead_preserves_current_chatgpt_account_and_backup_position(monkeypatch):
    other = "openai-codex@work:gpt-5"
    entries = [BIG, other, SMALL, "openai:gpt-5"]
    monkeypatch.setattr("pcode.profiles.active_profile_fallback_models", lambda: entries)
    model = FunctionModel(function=lambda m, i: None)
    _, backups = next_backup_module._upcoming(model, SMALL, None)
    assert [c.spec for c in backups] == ["openai:gpt-5"]
    _, backups = next_backup_module._upcoming(model, "openai-codex:gpt-5", None)
    assert [c.spec for c in backups] == [BIG, SMALL, "openai:gpt-5"]


def test_profile_backups_count_and_unusable_ones_are_passed_over(monkeypatch, windows):
    spend(claude=95)
    # Same plan, then one nobody is signed in to, then the one that takes over.
    entries = ["claude:claude-haiku-5-5", "openai@gone:gpt-5", SMALL]
    monkeypatch.setattr("pcode.profiles.active_profile_fallback_models", lambda: entries)
    found = asyncio.run(next_backup(FunctionModel(function=lambda m, i: None), BIG))
    assert (found.model, found.window) == (SMALL, 20_000)
    spend(claude=50)
    assert asyncio.run(next_backup(FunctionModel(function=lambda m, i: None), BIG)) is None


def test_sessions_share_one_usage_reading(monkeypatch):
    reads = []
    monkeypatch.setattr(auto_model, "_read", lambda provider, path: reads.append(provider))
    for _ in range(3):
        auto_model.watch_budget(BIG)
        auto_model.watch_budget("claude@work:claude-opus-5-6")
        auto_model.watch_budget("openai:gpt-6.3-astra")
    deadline = time.monotonic() + 5
    while not reads and time.monotonic() < deadline:
        time.sleep(0.01)
    assert reads == ["claude"]


def test_the_summary_of_an_idle_session_is_written_by_the_current_model(big_window):
    spend(claude=95)
    summaries = []
    runtime = session(summaries)

    async def run():
        return await runtime.compact(backup=await runtime.next_backup())

    result = asyncio.run(run())
    assert result.changed and len(summaries) == 1
    assert result.after < NextBackup(SMALL, 20_000, Budget("claude")).threshold(None)
    assert runtime.history is result.messages


@pytest.mark.parametrize("fails", [False, True])
def test_an_idle_session_compacts_once_and_keeps_what_is_sent_meanwhile(fails):
    from test_message_queue import Stage

    async def run():
        stage = Stage()
        controller, runtime = stage.controller, stage.model
        controller.open_queue()
        runtime.history, runtime.auto_compact, runtime.auto_compact_limit = history(), True, None
        runtime.agent = SimpleNamespace(model=None)
        found = NextBackup(SMALL, 20_000, Budget("claude", left=5, window="weekly"))
        asked, release = [], asyncio.Event()

        async def find():
            return found

        async def compact(focus="", *, backup=None):
            asked.append(backup)
            await release.wait()
            if fails:
                raise ValueError("no summary")
            return CompactionResult([], 50_000, 9_000, True)

        runtime.next_backup, runtime.compact = find, compact
        await compact_idle(controller)
        await asyncio.sleep(0)
        assert asked == [found]
        await compact_idle(controller)  # Busy with it already.
        stage.send("next")
        task = controller.compact_task
        release.set()
        await asyncio.gather(task, return_exceptions=True)
        await asyncio.sleep(0)
        assert [str(p) for p in controller.activity.queued_prompts] == ["next"]
        controller.clear_queue()
        await compact_idle(controller)  # The same history isn't tried twice.
        assert asked == [found]

    asyncio.run(run())


def test_what_cannot_fit_the_backup_is_not_summarized_again_and_again():
    backup = NextBackup(SMALL, 20_000, Budget("claude", left=5))
    runtime = SimpleNamespace(conversation_id="one", auto_compact_limit=None)
    assert backup.outgrown(runtime, 50_000)
    backup.compacted(runtime, 30_000)
    assert not backup.outgrown(runtime, 32_000)
    assert backup.outgrown(runtime, 34_000)
    runtime.conversation_id = "another"
    assert backup.outgrown(runtime, 30_000)


def test_the_models_own_plan_decides_after_a_switch():
    """The last turn's model is still the turn context's, until another turn starts."""
    spend(claude=95, openai_codex=10)
    runtime = session([])
    old = runtime.agent.model
    assert asyncio.run(runtime.next_backup()).model == SMALL
    runtime.context.model = old.models[0]
    runtime.agent = Agent(FunctionModel(function=lambda m, i: None))
    runtime.agent.model._pcode_model_spec = SMALL
    assert asyncio.run(runtime.next_backup()) is None


def test_a_request_on_a_later_member_of_the_chain_looks_past_it():
    spend(claude=95)
    chain = session([]).agent.model
    assert asyncio.run(next_backup(chain, "", chain.models[0])).model == SMALL
    assert asyncio.run(next_backup(chain, "", chain.models[1])) is None


def test_a_backup_nobody_can_use_is_not_built_for_every_request(monkeypatch):
    spend(claude=95)
    built = []

    def refuse(spec, side=False):
        built.append(spec)
        raise ValueError("not signed in")

    monkeypatch.setattr("pcode.agent.resolve_candidate_model", refuse)
    gone = "openai-codex:gone"
    monkeypatch.setattr("pcode.profiles.active_profile_fallback_models", lambda: [gone, SMALL])
    for _ in range(3):
        found = asyncio.run(next_backup(FunctionModel(function=lambda m, i: None), BIG))
        assert found.model == SMALL
    assert built == [gone]


@pytest.mark.parametrize("held", ["branch", "command"])
def test_an_idle_session_is_left_alone_while_its_history_may_move(held):
    from test_message_queue import Stage

    from pcode.queue_holds import HoldKind

    controller = Stage().controller
    controller.open_queue()
    assert controller.at_rest()
    with controller.holds.take(HoldKind(held)):
        assert not controller.at_rest()
    assert controller.at_rest()


def test_a_chain_now_on_an_agent_with_its_own_context_is_left_alone():
    from test_message_queue import Stage

    from pcode.antigravity import AcpModel

    stage = Stage()
    stage.controller.open_queue()
    runtime = stage.model
    chain = FailoverModel.from_models(
        "chain:x",
        [
            ("antigravity:gemini-4-neon", AcpModel("gemini-4-neon")),
            (SMALL, FunctionModel(function=lambda m, i: None)),
        ],
    )
    runtime.history, runtime.auto_compact, runtime.agent = (
        history(),
        True,
        SimpleNamespace(model=chain),
    )
    runtime.next_backup = lambda: pytest.fail("looked for a backup")
    asyncio.run(compact_idle(stage.controller))
