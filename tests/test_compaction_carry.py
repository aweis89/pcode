"""What survives a compaction word for word, and the compactions beside the usual one."""

import asyncio
import json
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelContextWindowExceededError, ModelHTTPError
from pydantic_ai.messages import (
    CompactionPart,
    ModelMessagesTypeAdapter,
    ModelRequest,
    ModelResponse,
    TextPart,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.usage import RequestUsage
from pydantic_ai_harness.planning import PlanItem
from pydantic_ai_harness.step_persistence import is_provider_valid

from pcode.compaction import DEFAULT_COMPACT_AT, compaction_trigger, warm_cache
from pcode.compaction_carry import (
    MESSAGE_CHARS,
    Facts,
    carry_over,
    changed_files,
    user_messages,
    with_recent_steps,
)
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession

SUMMARY = "## Goal and constraints\nFix auth."


def user(text):
    return ModelRequest(parts=[UserPromptPart(text)])


def says(text, **usage):
    return ModelResponse(parts=[TextPart(text)], usage=RequestUsage(**usage))


def step(tool, args, result, call_id, **kwargs):
    return [
        ModelResponse(parts=[ToolCallPart(tool, args, call_id)]),
        ModelRequest(parts=[ToolReturnPart(tool, result, call_id, **kwargs)]),
    ]


def summarized(before, tail):
    """`before` as a strategy leaves it: a summary and its last `tail` messages."""
    return [ModelRequest(parts=[CompactionPart(content=SUMMARY)]), *before[len(before) - tail :]]


def carried_text(messages):
    return "\n".join(item.content for item in messages[1].parts[0].content)


def test_user_messages_leave_out_what_pcode_added():
    messages = [
        ModelRequest(
            parts=[
                UserPromptPart("Never read keys.pem."),
                UserPromptPart("<sub-agents>\nSub-agent policy: auto.\n</sub-agents>"),
                UserPromptPart("[j12] build → exit 0 after 3s."),
                UserPromptPart("[pcode] The user sent the message(s) above"),
                UserPromptPart("[Request interrupted by user]"),
            ]
        ),
        says("ok"),
        user(["Look at this", "and that"]),
    ]
    assert user_messages(messages) == ["Never read keys.pem.", "Look at this\nand that"]


def test_user_messages_that_only_look_like_notices_are_kept():
    resumed = (
        "[pcode] Your last run was cut off (failed). A tool it was running may have partly "
        "taken effect.\n\nFinish the fix; never push."
    )
    texts = ["The delegation code crashes. Never touch it.", "[j12] keeps failing, why?", resumed]
    assert user_messages([user(text) for text in texts]) == [
        *texts[:2],
        "Finish the fix; never push.",
    ]


def test_carried_messages_survive_repeated_compactions_and_saving():
    before = [user("Never read keys.pem."), says("ok"), user("Two builds at most."), says("ok")]
    for turn in range(3):
        before = [*before, user(f"Turn {turn}"), says("done")]
        after = carry_over(before, summarized(before, 2), 0, Facts())
        before = ModelMessagesTypeAdapter.validate_json(ModelMessagesTypeAdapter.dump_json(after))
    text = carried_text(before)
    assert text.count("Never read keys.pem.") == text.count("Two builds at most.") == 1
    assert text.count("Turn 0") == text.count("Turn 1") == 1
    # The newest turn is still there in full, so it is not repeated.
    assert "Turn 2" not in text and "Turn 2" in str(before[2:])
    assert text.count("Facts recorded") == 1


def test_an_earlier_carried_request_in_the_kept_tail_is_folded_in():
    before = [user("Never read keys.pem."), says("ok"), user("next"), says("ok")]
    once = carry_over(before, summarized(before, 2), 0, Facts())
    again = carry_over(once, summarized(once, 3), 0, Facts())
    assert str(again).count("Never read keys.pem.") == 1
    assert [type(m) for m in again] == [ModelRequest, ModelRequest, ModelRequest, ModelResponse]


def test_a_tight_budget_keeps_the_task_and_the_newest_messages():
    before = [user("The task" + "!" * 500), *(user(f"note {i} " + "x" * 500) for i in range(9))]
    before.append(says("ok"))
    text = carried_text(carry_over(before, summarized(before, 1), 0, Facts(), budget=2_000))
    assert "The task" in text and "note 8" in text and "note 1 " not in text
    assert "7 left out" in text
    small = [user("big task " + "z" * 4_500), says("ok"), user("never push"), says("ok")]
    text = carried_text(carry_over(small, summarized(small, 1), 0, Facts(), budget=4_000))
    assert "big task" in text and "never push" in text
    long = [user("start " + "y" * 50_000 + " end"), says("ok")]
    text = carried_text(carry_over(long, summarized(long, 1), 0, Facts()))
    assert "characters left out" in text and " end\n" in text
    assert len(text) < MESSAGE_CHARS + 2_000


def test_the_note_lists_facts_and_only_edits_that_worked():
    before = [
        user("go"),
        *step("edit_file", {"path": "a.py"}, "ok", "1"),
        *step("edit_file", {"path": "bad.py"}, "no match", "2", outcome="failed"),
        *step("read_file", {"path": "seen.py"}, "text", "3"),
        *step("write_file", '{"path": "b.py", "content": ""}', "ok", "4"),
        says("ok"),
    ]
    facts = Facts(["[in_progress] Write tests"], ["shell job j3: the build"], searchable=True)
    after = carry_over(before, summarized(before, 1), 0, facts)
    text = carried_text(after)
    assert "a.py, b.py" in text and "bad.py" not in text and "seen.py" not in text
    assert "Write tests" in text and "j3" in text and "search_sessions(scope='session')" in text
    # The next compaction still knows them.
    assert changed_files([*after, *step("edit_file", {"path": "a.py"}, "ok", "5")]) == [
        "b.py",
        "a.py",
    ]
    assert "search_sessions" not in carried_text(
        carry_over(before, summarized(before, 1), 0, Facts())
    )


def test_recent_steps_are_whole_and_bounded():
    before = [user("go")]
    for index in range(12):
        before += step("read_file", {"path": "x"}, f"result-{index} " + "word " * 1_000, str(index))
    after = with_recent_steps(before, summarized(before, 2), 4_000)
    assert is_provider_valid(after)
    assert "result-11" in str(after) and "result-9" in str(after) and "result-3" not in str(after)
    # A step far over the budget stays out rather than undoing the compaction.
    huge = [user("go"), *step("read_file", {}, "word " * 40_000, "a"), *before[-2:]]
    assert len(with_recent_steps(huge, summarized(huge, 2), 4_000)) == 3
    # Nothing before the latest summary comes back.
    assert "result-3" not in str(with_recent_steps(after, summarized(after, 2), 500_000))


def test_the_default_limit_applies_to_large_windows_only():
    assert compaction_trigger(1_000_000, 64_000, None) == DEFAULT_COMPACT_AT
    assert compaction_trigger(1_000_000, 64_000, 600_000) == 600_000
    assert compaction_trigger(200_000, 4_096, None) == 180_000
    assert compaction_trigger(200_000, 4_096, 600_000) == 180_000


@pytest.mark.parametrize(
    "provider,minutes,warm",
    [("claude", 4, True), ("claude", 6, False), ("openai-codex", 20, True), ("google", 2, False)],
)
def test_the_cache_is_trusted_as_long_as_the_provider_keeps_it(provider, minutes, warm):
    from datetime import datetime, timedelta, timezone

    now = datetime.now(timezone.utc)
    last = ModelResponse(
        parts=[TextPart("x")], provider_name=provider, timestamp=now - timedelta(minutes=minutes)
    )
    assert warm_cache([last], now=now) is warm


def journal(session, kind):
    lines = (session.directory / "transcript.jsonl").read_text().splitlines()
    return [record for line in lines if (record := json.loads(line)).get("kind") == kind]


def overflow_runtime(session=None, *, auto=True):
    """A runtime whose provider refuses the first request as too long."""
    sent = []

    async def stream(messages, info):
        if "context summarization assistant" in (info.instructions or ""):
            yield SUMMARY
            return
        sent.append(messages)
        if len(sent) == 1:
            raise ModelHTTPError.for_category(
                ModelContextWindowExceededError, status_code=400, model_name="m", body="too long"
            )
        yield "carried on"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=stream)), session)
    runtime.auto_compact = auto
    runtime.history = [
        user("Never read keys.pem."),
        *step("read_file", {"path": "x"}, "old result " * 12_000, "1"),
        says("ok"),
    ]
    return runtime, sent


def test_a_request_refused_as_too_long_is_compacted_and_sent_again(tmp_path):
    async def run():
        session = SavedSession.create("test", tmp_path, tmp_path / "sessions")
        runtime, sent = overflow_runtime(session)
        async for _ in runtime.stream("Continue"):
            pass
        assert len(sent) == 2
        assert "old result" in str(sent[0]) and "old result" not in str(sent[1])
        assert "Never read keys.pem." in str(sent[1]) and "Continue" in str(sent[1])
        assert "old result" not in str(runtime.history) and "carried on" in str(runtime.history)
        [record] = journal(session, "auto_compacted")
        assert (record["trigger"], record["method"]) == ("overflow", "separate")
        assert record["summary_chars"] == len(SUMMARY) and record["output_tokens"] > 0
        session.close()

    asyncio.run(run())


def test_an_overflow_keeps_images_the_request_left_out(monkeypatch):
    from pydantic_ai.messages import BinaryContent

    from pcode.images import ImageGate

    monkeypatch.setenv("PCODE_IMAGE_INPUT", "off")

    async def run():
        runtime, sent = overflow_runtime()
        runtime.agent = Agent(runtime.agent.model, capabilities=[ImageGate()])
        picture = BinaryContent(b"png bytes", media_type="image/png")
        # Between two answers that are both kept word for word, so the picture is too.
        runtime.history[-1] = says("earlier " * 4_000)
        runtime.history.append(ModelRequest(parts=[UserPromptPart(["See", picture])]))
        runtime.history.append(says("seen " * 7_000))
        async for _ in runtime.stream("Continue"):
            pass
        assert len(sent) == 2 and "png bytes" not in str(sent[1])
        assert "png bytes" in str(runtime.history)

    asyncio.run(run())


def test_compacting_by_size_keeps_images_the_request_left_out(monkeypatch):
    from pydantic_ai.messages import BinaryContent

    from pcode.images import ImageGate

    monkeypatch.setenv("PCODE_IMAGE_INPUT", "off")
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "32000")
    sent = []

    async def stream(messages, info):
        if "context summarization assistant" in (info.instructions or ""):
            yield SUMMARY
        else:
            sent.append(messages)
            yield "done"

    async def run():
        runtime = AgentRuntime(
            Agent(FunctionModel(stream_function=stream), capabilities=[ImageGate()])
        )
        runtime.auto_compact = True
        picture = BinaryContent(b"png bytes", media_type="image/png")
        runtime.history = [
            user("go"),
            says("old finding " * 12_000),
            user("More"),
            says("earlier " * 1_500),
            ModelRequest(parts=[UserPromptPart(["See", picture])]),
            says("seen " * 2_500),
        ]
        async for _ in runtime.stream("Continue"):
            pass
        [request] = sent
        assert "old finding" not in str(request) and "png bytes" not in str(request)
        assert "png bytes" in str(runtime.history)

    asyncio.run(run())


def test_a_drop_after_an_overflow_does_not_compact_again(monkeypatch):
    from pydantic_ai.exceptions import ModelAPIError

    monkeypatch.setattr("pcode.retries.retry_delay", lambda *a, **k: 0, raising=False)

    async def run():
        from pcode.compaction import AutoCompaction
        from pcode.retries import RequestCheckpoint

        runtime, _ = overflow_runtime()
        checkpoint = RequestCheckpoint()
        calls = []

        async def stream(messages, info):
            if "context summarization assistant" in (info.instructions or ""):
                yield SUMMARY
                return
            calls.append(messages)
            if len(calls) == 1:
                raise ModelHTTPError.for_category(
                    ModelContextWindowExceededError, status_code=400, model_name="m"
                )
            raise ModelAPIError("m", "connection dropped")
            yield ""

        model = FunctionModel(stream_function=stream)
        capabilities = [checkpoint, AutoCompaction(runtime, runtime.context)]
        with pytest.raises(ModelAPIError, match="dropped"):
            async with Agent(model).run_stream_events(
                "Continue", message_history=runtime.history, capabilities=capabilities
            ) as events:
                async for _ in events:
                    pass
        assert "old result" not in str(checkpoint.messages)
        assert "Never read keys.pem." in str(checkpoint.messages)

    asyncio.run(run())


def test_an_attempt_that_saves_nothing_leaves_the_history_alone():
    from copy import deepcopy

    from pcode.compaction import CompactionError, finish, measure

    before = [user("short"), says("ok", input_tokens=20), user("next")]
    saved = deepcopy(before)
    candidate = [ModelRequest(parts=[CompactionPart(content="long " * 500)]), before[-1]]
    with pytest.raises(CompactionError):
        finish(before, candidate, measure(before))
    finish(
        [user("x" * 9_000), *before],
        [ModelRequest(parts=[CompactionPart(content="s")]), before[-1]],
        measure([user("x" * 90_000), *before[2:]]),
    )
    assert before == saved


def test_a_replay_for_another_agent_includes_the_summary():
    from pcode.antigravity import replay_text

    before = [user("Never read keys.pem."), says("ok")]
    text = replay_text(carry_over(before, summarized(before, 1), 0, Facts()))
    assert "Fix auth." in text and "Never read keys.pem." in text


def test_an_overflow_is_reported_when_compaction_is_off():
    async def run():
        runtime, sent = overflow_runtime(auto=False)
        with pytest.raises(ModelContextWindowExceededError):
            async for _ in runtime.stream("Continue"):
                pass
        assert len(sent) == 1

    asyncio.run(run())


def worker_compaction(**settings):
    from pcode.compaction import WorkerCompaction

    totals = []
    parent = SimpleNamespace(
        totals=SimpleNamespace(add=totals.append),
        session=None,
        **{"auto_compact": True, "auto_compact_limit": None, **settings},
    )
    return WorkerCompaction(parent), totals


def run_worker(monkeypatch, capability, *, summary=SUMMARY):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "32000")
    sent, summaries = [], []

    async def stream(messages, info):
        if "context summarization assistant" in (info.instructions or ""):
            summaries.append(messages)
            yield summary
            return
        sent.append(messages)
        if len(sent) <= 4:
            yield {0: DeltaToolCall(name="read", json_args="{}", tool_call_id=f"c{len(sent)}")}
        else:
            yield "report"

    model = FunctionModel(
        function=lambda messages, info: ModelResponse(parts=[TextPart("no record")]),
        stream_function=stream,
    )
    agent = Agent(model, capabilities=[capability])

    @agent.tool_plain
    def read() -> str:
        return "worker finding " * 2_500

    async def run():
        async with agent.run_stream_events("Find the bug; never touch main.") as events:
            async for event in events:
                last = event
        return last.result

    return asyncio.run(run()), sent, summaries


def test_a_long_worker_compacts_its_own_run(monkeypatch):
    capability, totals = worker_compaction()
    result, sent, summaries = run_worker(monkeypatch, capability)
    assert result.output == "report"
    assert summaries and totals
    assert "never touch main" in str(sent[-1])
    assert str(sent[-1]).count("worker finding") < 4 * 2_500
    # Each run has its own state; the shared one is untouched.
    assert capability.context.run_id == ""


def test_a_resumed_workers_earlier_tokens_are_not_counted_again(monkeypatch):
    from pcode import worker_channel
    from pcode.compaction import CompactionResult

    handle = SimpleNamespace(dropped_tokens=0)
    monkeypatch.setattr(worker_channel, "current_worker", lambda: handle)
    capability, _ = worker_compaction()
    capability.context.run_id = "now"
    old, new, kept = (says("x", input_tokens=n) for n in (100_000, 700, 30))
    old.run_id, new.run_id, kept.run_id = "earlier", "now", "now"
    ctx = SimpleNamespace(messages=[old, new, kept])
    result = CompactionResult([*summarized([kept], 1)], 1, 1, True)
    spent = RequestUsage(input_tokens=5)
    asyncio.run(capability.publish(ctx, result, "size", spent, 1.0, "m", None))
    assert handle.dropped_tokens == 705


def test_a_worker_that_cannot_compact_carries_on(monkeypatch):
    capability, _ = worker_compaction()
    result, sent, summaries = run_worker(monkeypatch, capability, summary="")
    assert result.output == "report" and len(sent) == 5
    assert str(sent[-1]).count("worker finding") == 4 * 2_500


def test_workers_follow_autocompact_off(monkeypatch):
    capability, _ = worker_compaction(auto_compact=False)
    result, _, summaries = run_worker(monkeypatch, capability)
    assert result.output == "report" and summaries == []


def test_facts_come_from_the_runtime(tmp_path):
    from pcode.agent import create_agent
    from pcode.compaction_carry import runtime_facts
    from pcode.ext import load_extensions

    async def run():
        extensions = load_extensions(tmp_path)
        agent = create_agent("test", tmp_path, extensions.capabilities)
        session = SavedSession.create("test", tmp_path, tmp_path / "sessions")
        runtime = AgentRuntime(agent, session)
        done = PlanItem(content="Read code", status="completed")
        await runtime.plan_store.set_items([done, PlanItem(content="Write tests")])
        facts = await runtime_facts(runtime, runtime.plan_store)
        assert facts.plan == ["[pending] Write tests"]
        assert facts.searchable
        session.close()

    asyncio.run(run())


def test_the_report_reads_records_and_not_text_that_mentions_them(tmp_path):
    import importlib.util
    from pathlib import Path

    path = Path(__file__).resolve().parent.parent / "scripts" / "compaction_report.py"
    spec = importlib.util.spec_from_file_location("compaction_report", path)
    report = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(report)
    (tmp_path / "s1").mkdir()
    old = {"kind": "auto_compacted", "time": "2026-01-02", "before": 9_000, "after": 1_000}
    new = {**old, "time": "2026-01-03", "trigger": "size", "method": "cached", "focus": "secret"}
    new |= {"input_tokens": 9_100, "cache_read_tokens": 9_000, "output_tokens": 50}
    noise = {"kind": "ToolSummary", "output": '{"kind": "auto_compacted"}'}
    lines = [json.dumps(record) for record in (new, noise, old)]
    (tmp_path / "s1" / "transcript.jsonl").write_text("\n".join([*lines, "torn {"]))
    rows = [report.row(record) for record in report.compactions(tmp_path)]
    assert len(rows) == 2 and "?/?" in rows[0]
    assert "size/cached" in rows[1] and "(9,000 cached)" in rows[1] and "secret" not in rows[1]
    prompt = report.ROUNDS[0][0]
    before = [user(prompt), says("E-4471-QX"), says("ok")]
    assert report.score(before)["error code"]
    kept = report.score(carry_over(before, summarized(before, 1), 0, Facts()))
    assert kept["limit: a file not to open"] and not kept["error code"]
