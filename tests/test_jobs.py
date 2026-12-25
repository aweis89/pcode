"""The job registry and the tools built on it: waiting, readiness, delivery."""

import asyncio
import json
import os
import shlex
import sys

import pytest
from conftest import written
from pydantic_ai import Agent
from pydantic_ai.messages import ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode.agent import create_coder
from pcode.job_notices import notice, notice_for
from pcode.jobs import JobRegistry, format_duration, registry
from pcode.live import AgentRuntime
from pcode.runtime import Message, ToolStarted, ToolSummary


def command(source):
    return f"{shlex.quote(sys.executable)} -u -c {shlex.quote(source)}"


async def eventually(predicate, timeout=10):
    async with asyncio.timeout(timeout):
        while not predicate():
            await asyncio.sleep(0.02)


def wait_for(predicate, timeout=10):
    asyncio.run(eventually(predicate, timeout))


def exited(jobs, *watched):
    def done():
        jobs.refresh()
        return all(not job.running for job in watched)

    return done


def until_finished(jobs, *watched):
    wait_for(exited(jobs, *watched))


def test_registry_reports_exit_without_anyone_waiting(tmp_path):
    jobs = JobRegistry()
    job = jobs.launch(command("import sys; print('hi'); sys.exit(3)"), cwd=tmp_path)
    assert job.id == "j1" and job.running
    until_finished(jobs, job)
    assert job.exit_code == 3
    assert job.outcome() == "exit 3"
    assert jobs.read_output(job)[0].strip() == "hi"
    # Nothing was waiting on it, so nothing has been told yet.
    assert [j.id for j in jobs.take_announcements("ui")] == []


def test_background_jobs_are_announced_once_per_channel(tmp_path):
    jobs = JobRegistry()
    job = jobs.launch(command("pass"), cwd=tmp_path, background=True)
    until_finished(jobs, job)
    assert [j.id for j in jobs.take_announcements("model")] == ["j1"]
    # Each channel hears once: the terminal's copy is independent of the model's.
    assert [j.id for j in jobs.take_announcements("model")] == []
    assert [j.id for j in jobs.take_announcements("ui")] == ["j1"]


def test_finished_job_logs_are_evicted_but_running_ones_are_kept(tmp_path):
    jobs = JobRegistry(retain=1)
    first = jobs.launch(command("pass"), cwd=tmp_path)
    second = jobs.launch(command("pass"), cwd=tmp_path)
    live = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    until_finished(jobs, first, second)
    # Whichever exited first is evicted; under load that is not always j1.
    older, newer = sorted((first, second), key=lambda job: job.ended_at)
    assert not older.directory.exists()
    assert newer.directory.exists()
    assert older.id not in jobs.jobs and newer.id in jobs.jobs
    # A running job owns its log: the command is still writing to it.
    jobs.shutdown()
    assert live.directory.exists() and live.running
    jobs.stop(live)
    assert live.outcome() == "stopped"


def test_stop_kills_the_whole_process_group(tmp_path):
    jobs = JobRegistry()
    marker = tmp_path / "child-started"
    job = jobs.launch(
        command(
            "import subprocess, sys, pathlib, time; "
            f"child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)']); "
            f"pathlib.Path({str(marker)!r}).write_text(str(child.pid)); time.sleep(60)"
        ),
        cwd=tmp_path,
    )
    wait_for(lambda: written(marker))
    child = int(marker.read_text())
    assert jobs.stop(job)

    def gone():
        import os

        try:
            os.kill(child, 0)
        except ProcessLookupError:
            return True
        return False

    wait_for(gone)


def test_stop_is_a_term_first_and_the_exit_is_still_published(tmp_path):
    jobs = JobRegistry()
    job = jobs.launch(
        command(
            "import signal, sys, time\n"
            "def bye(*_):\n"
            "    print('cleaning up', flush=True); sys.exit(7)\n"
            "signal.signal(signal.SIGTERM, bye)\n"
            "print('ready', flush=True); time.sleep(60)"
        ),
        cwd=tmp_path,
    )
    wait_for(lambda: "ready" in jobs.read_output(job)[0])
    assert jobs.stop(job) and job.outcome() == "stopped"
    # The command got to run its handler, and the supervisor outlived the
    # signal to record what it did.
    wait_for(lambda: "cleaning up" in jobs.read_output(job)[0])
    wait_for(lambda: (jobs.refresh(), jobs._read_status(job)["exit_code"] is not None)[1])


def test_stop_escalates_to_kill_when_term_is_ignored(tmp_path, monkeypatch):
    from pcode import jobs as module

    monkeypatch.setattr(module, "STOP_GRACE_SECONDS", 0.3)
    jobs = JobRegistry()
    job = jobs.launch(
        command(
            "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
            "print('ready', flush=True); time.sleep(60)"
        ),
        cwd=tmp_path,
    )
    wait_for(lambda: "ready" in jobs.read_output(job)[0])
    assert jobs.stop(job)
    wait_for(lambda: (jobs.refresh(), not module._alive(job.supervisor_pid))[1])


def test_running_jobs_are_adopted_by_the_next_registry(tmp_path):
    """A pcode that exits leaves its record; the next one takes the jobs over."""
    root = tmp_path / "jobs"
    earlier = JobRegistry(state=lambda: root)
    # Stand in for another process: its directory is named after its pid.
    earlier._home = root / "99999"
    finished = earlier.launch(command("pass"), cwd=tmp_path)
    live = earlier.launch(
        command("import time; time.sleep(60)"), cwd=tmp_path, purpose="serving the docs"
    )
    until_finished(earlier, finished)
    earlier.shutdown()
    assert live.directory.is_dir() and not finished.directory.exists()
    # The dead owner's pid is not ours, so a fresh registry sees an orphan.
    record = live.directory.parent / "registry.json"
    data = json.loads(record.read_text())
    data["owner_pid"] = 2**22 - 1
    record.write_text(json.dumps(data))

    later = JobRegistry(state=lambda: root)
    adopted = later.adopt_orphans()
    assert [job.command for job in adopted] == [live.command]
    job = adopted[0]
    assert job.adopted and job.running and job.label() == "serving the docs"
    assert "adopted from an earlier pcode" in job.summary()
    assert not record.exists()
    # Adopting is once: the record is gone and the job is ours now.
    assert later.adopt_orphans() == []
    later.stop(job)
    until_finished(later, job)
    # A registry whose owner is alive is left alone.
    other = JobRegistry(state=lambda: root)
    other.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    assert JobRegistry(state=lambda: root).adopt_orphans() == []
    other.reset()


def test_released_jobs_are_adopted_though_their_owner_lives_on(tmp_path):
    """`/detach` hands a session's jobs to the host it moves into."""
    root = tmp_path / "jobs"
    terminal = JobRegistry(state=lambda: root)
    terminal._home = root / "99999"  # Another process's, so this one may adopt.
    until_finished(terminal, terminal.launch(command("pass"), cwd=tmp_path))
    live = terminal.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    released = terminal.release()
    assert released is not None and terminal.jobs == {}
    assert JobRegistry(state=lambda: root).release() is None  # Nothing running: nothing to do.
    host = JobRegistry(state=lambda: root)
    host.launch(command("pass"), cwd=tmp_path)  # j1 is taken here; the job was j2.
    adopted = host.adopt_orphans()
    assert [job.command for job in adopted] == [live.command]
    # Under the id the conversation knows it by, and later launches count on from it.
    assert adopted[0].id == live.id == "j2"
    assert host.launch(command("pass"), cwd=tmp_path).id == "j3"
    # Too late to take back; and the terminal's next job gets a directory of its own.
    terminal.reclaim(released)
    assert terminal.jobs == {}
    later = terminal.launch(command("pass"), cwd=tmp_path)
    assert later.directory.parent != live.directory.parent
    until_finished(terminal, later)
    host.reset()
    terminal.reset()


@pytest.mark.parametrize(
    ("released_as", "host_session", "adopted"),
    [
        ("sess-a", "sess-a", False),  # /detach into this session's own host
        ("sess-a", "sess-b", True),  # another session's job
        ("", "sess-a", True),  # a terminal that could not say whose it was
    ],
)
def test_a_session_takes_its_own_released_jobs_back_rather_than_adopting_them(
    tmp_path, released_as, host_session, adopted
):
    """Its own jobs keep its host running and wake it; another's are only carried."""
    root = tmp_path / "jobs"
    terminal = JobRegistry(state=lambda: root)
    terminal._home = root / "99999"  # Another process's, so this one may adopt.
    terminal.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    terminal.release(released_as)
    host = JobRegistry(state=lambda: root)
    host.session = host_session
    [job] = host.adopt_orphans()
    assert job.adopted is adopted and job.session == released_as
    # And a host stamps its own launches, so the next host of the session takes them back.
    assert host.launch(command("pass"), cwd=tmp_path).record()["session"] == host_session
    host.reset()
    terminal.reset()


def test_a_detach_does_not_make_a_job_the_terminal_adopted_its_sessions_own(tmp_path):
    """Else a daemon some other pcode left would hold the host up and wake its model."""
    root = tmp_path / "jobs"
    stranger = JobRegistry(state=lambda: root)
    stranger._home = root / "99998"
    stranger.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    stranger._save()
    record = stranger._home / "registry.json"
    record.write_text(json.dumps({**json.loads(record.read_text()), "owner_pid": 2**22 - 1}))
    terminal = JobRegistry(state=lambda: root)
    terminal._home = root / "99999"  # Another process's, so the host may adopt from it.
    [carried] = terminal.adopt_orphans()
    terminal.release("sess-a")
    host = JobRegistry(state=lambda: root)
    host.session = "sess-a"
    [job] = host.adopt_orphans()
    assert carried.adopted and job.adopted and job.session == ""
    host.reset()
    terminal.reset()
    stranger.reset()


def test_released_jobs_are_reclaimed_when_nobody_adopted_them(tmp_path):
    root = tmp_path / "jobs"
    terminal = JobRegistry(state=lambda: root)
    live = terminal.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    released = terminal.release()
    terminal.reclaim(released)
    assert list(terminal.jobs.values()) == [live]
    record = json.loads((live.directory.parent / "registry.json").read_text())
    assert record["owner_pid"] == os.getpid()
    terminal.reset()


def test_a_record_claimed_by_a_process_that_died_is_claimed_again(tmp_path):
    """A host killed while it started may have claimed the jobs released to it."""
    root = tmp_path / "jobs"
    terminal = JobRegistry(state=lambda: root)
    live = terminal.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    released = terminal.release()
    published = released.home / "registry.json"
    published.rename(released.home / f"registry.claimed-{2**22 - 1}.json")
    assert terminal.reclaim(released)
    assert list(terminal.jobs.values()) == [live]
    assert [path.name for path in released.home.glob("registry*.json")] == ["registry.json"]
    # And by another pcode, had this one gone too.
    home = root / "99999"
    home.mkdir()
    record = {"owner_pid": 2**22 - 2, "jobs": {live.id: live.record()}}
    (home / f"registry.claimed-{2**22 - 1}.json").write_text(json.dumps(record))
    assert [job.command for job in JobRegistry(state=lambda: root).adopt_orphans()] == [
        live.command
    ]
    terminal.reset()


def test_failed_job_notice_carries_its_tail_but_a_success_does_not(tmp_path):
    jobs = JobRegistry()
    # A purpose keeps the command text (which also contains the output) out of
    # the label, so the asserts see only what the tail contributes.
    failed = jobs.launch(
        command("import sys; print('boom: missing module'); sys.exit(1)"),
        cwd=tmp_path,
        background=True,
        purpose="failing",
    )
    passed = jobs.launch(command("print('fine')"), cwd=tmp_path, background=True, purpose="passing")
    until_finished(jobs, failed, passed)
    assert "boom: missing module" in notice_for(jobs, failed)
    assert "fine" not in notice_for(jobs, passed)


def test_format_duration_reads_at_a_glance():
    assert format_duration(0.25) == "250ms"
    assert format_duration(4.2) == "4.2s"
    assert format_duration(95) == "1m35s"
    assert format_duration(3725) == "1h02m"


def runtime_with(calls_plan, workspace):
    """An agent that issues the given tool calls, one per model request."""
    seen = []

    async def model(messages, info):
        step = len(seen)
        seen.append(step)
        if step < len(calls_plan):
            name, args = calls_plan[step]
            yield {0: DeltaToolCall(name=name, json_args=json.dumps(args))}
        else:
            yield "Done."

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(workspace)])
    )
    return runtime


def results_of(runtime, prompt="go"):
    async def run():
        return [e async for e in runtime.stream(prompt)]

    return [e for e in asyncio.run(run()) if isinstance(e, ToolSummary)]


def test_background_then_wait_returns_the_result_without_rerunning(tmp_path):
    source = "import time; time.sleep(.3); print('LATE')"
    runtime = runtime_with(
        [
            ("shell", {"command": command(source), "background": True}),
            ("wait_for_job", {"job_id": "j1"}),
        ],
        tmp_path,
    )
    background, waited = results_of(runtime)
    assert background.result.startswith("[j1 · running · pid ")
    # The same job, finished: output and status, and no handles to manage.
    assert waited.result.startswith("LATE\n[j1 · exit 0 · ")
    assert 'wait_for_job("j1")' not in waited.result
    # One launch, not two.
    assert len(runtime.jobs.jobs) == 1
    # The wait was the model's report; only the terminal has yet to show it.
    assert runtime.jobs.take_announcements("model") == []
    assert [job.id for job in runtime.jobs.take_announcements("ui")] == ["j1"]


def test_purpose_from_the_model_reaches_the_row_and_the_registry(tmp_path):
    runtime = runtime_with(
        [
            (
                "shell",
                {
                    "command": command("print('done')"),
                    "background": True,
                    "purpose": "checking the build",
                },
            )
        ],
        tmp_path,
    )
    (started,) = [e for e in results_of(runtime) if e.name == "shell"]
    assert started.detail.startswith("checking the build · ")
    assert runtime.jobs.get("j1").purpose == "checking the build"


def test_a_wait_names_the_command_and_purpose_of_the_job_it_waits_on(tmp_path):
    source = command("print('done')")
    runtime = runtime_with(
        [
            ("shell", {"command": source, "background": True, "purpose": "checking the build"}),
            ("wait_for_job", {"job_id": "j1"}),
            ("wait_for_job", {"job_id": "j99"}),
        ],
        tmp_path,
    )

    async def run():
        return [e async for e in runtime.stream("go") if isinstance(e, ToolStarted)]

    _, known, unknown = asyncio.run(run())
    assert (known.detail, known.command, known.purpose) == ("j1", source, "checking the build")
    # An id nobody launched says only what the model asked for.
    assert (unknown.detail, unknown.command, unknown.purpose) == ("j99", "", "")


def test_until_output_returns_at_readiness_for_a_server_that_never_exits(tmp_path):
    source = "import time; print('listening on 8080'); time.sleep(60)"
    runtime = runtime_with(
        [
            ("shell", {"command": command(source), "background": True}),
            ("wait_for_job", {"job_id": "j1", "until_output": "listening on (\\d+)"}),
        ],
        tmp_path,
    )
    try:
        _, ready = results_of(runtime)
        assert "Matched until_output" in ready.result
        assert "[j1 · running · pid " in ready.result
        assert runtime.jobs.get("j1").running
    finally:
        runtime.jobs.stop_all()


def test_released_wait_hands_back_a_handle_and_leaves_the_command_running(tmp_path):
    """A follow-up must not sit behind a slow command until the wait times out."""
    source = "import time; print('slow'); time.sleep(60)"
    runtime = runtime_with([("shell", {"command": command(source), "timeout": 30})], tmp_path)

    async def run():
        events = []

        async def collect():
            async for event in runtime.stream("go"):
                events.append(event)

        task = asyncio.create_task(collect())
        async with asyncio.timeout(10):
            while not (job := runtime.jobs.get("j1")) or not job.waiting:
                await asyncio.sleep(0.02)
            runtime.jobs.release_waits()
            await task
        return [e for e in events if isinstance(e, ToolSummary)]

    try:
        (waited,) = asyncio.run(run())
        assert waited.elapsed_seconds < 5
        assert "The user sent a follow-up, so the wait ended" in waited.result
        assert "[j1 · running · pid " in waited.result
        job = runtime.jobs.get("j1")
        assert job.running
        # The model holds a handle now, so the exit is news when it comes.
        assert runtime.jobs.announceable(job)
    finally:
        runtime.jobs.stop_all()


@pytest.mark.parametrize("wait_tool", ["shell", "wait_for_job"])
def test_steering_can_do_independent_work_then_collect_the_original_job(tmp_path, wait_tool):
    """Exercise the real tools and streaming runtime, not model obedience."""
    release = tmp_path / "release-job"
    source = (
        "import time; from pathlib import Path\n"
        f"while not Path({str(release)!r}).exists(): time.sleep(.02)\n"
        "print('JOB_FINISHED')"
    )
    calls = [("shell", {"command": command(source), "background": wait_tool != "shell"})]
    if wait_tool == "wait_for_job":
        calls.append(("wait_for_job", {"job_id": "j1"}))
    follow_up_step = len(calls)
    calls.extend(
        [
            ("write_file", {"path": "notes.txt", "content": "Independent work completed.\n"}),
            ("wait_for_job", {"job_id": "j1"}),
        ]
    )
    question = "In the meantime, write notes.txt while the job keeps running."
    answer = "I'll write the notes while the original job continues."
    pending = []
    step = 0

    async def model(messages, info):
        nonlocal step
        if step == follow_up_step:
            parts = messages[-1].parts
            result = next(p for p in parts if isinstance(p, ToolReturnPart))
            follow_up = next(p for p in parts if isinstance(p, UserPromptPart))
            assert "The user sent a follow-up, so the wait ended" in result.content
            assert follow_up.content == question
            assert parts.index(result) < parts.index(follow_up)
            assert runtime.jobs.get("j1").running
            yield answer
        if step < len(calls):
            name, args = calls[step]
            yield {0: DeltaToolCall(name=name, json_args=json.dumps(args))}
        else:
            result = next(p for p in messages[-1].parts if isinstance(p, ToolReturnPart))
            assert "JOB_FINISHED" in result.content
            assert "[j1 · exit 0 · " in result.content
            yield "Both tasks are complete."
        step += 1

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    )

    def take():
        messages = pending[:]
        pending.clear()
        return messages

    runtime.take_steering = take

    async def run():
        events = []

        async def collect():
            async for event in runtime.stream("Run the job and verify its result."):
                events.append(event)
                if isinstance(event, ToolSummary) and event.name == "write_file":
                    assert not event.failed
                    assert Message(answer) in events
                    assert runtime.jobs.get("j1").running
                    assert (tmp_path / "notes.txt").read_text() == "Independent work completed.\n"
                    release.touch()

        task = asyncio.create_task(collect())
        try:
            async with asyncio.timeout(10):
                while not (job := runtime.jobs.get("j1")) or not job.waiting:
                    await asyncio.sleep(0.02)
                pending.append(question)
                runtime.jobs.release_waits()
                await task
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        return events

    events = asyncio.run(run())
    assert [e.name for e in events if isinstance(e, ToolSummary)] == [name for name, _ in calls]
    assert Message("Both tasks are complete.") in events
    assert not pending
    assert len(runtime.jobs.jobs) == 1
    assert runtime.jobs.get("j1").exit_code == 0
    assert not runtime.jobs.get("j1").stopped


@pytest.mark.parametrize("wait_tool", ["shell", "wait_for_job"])
def test_steering_before_an_admitted_shell_wait_does_not_miss_the_release(tmp_path, wait_tool):
    from pydantic_ai.capabilities import AbstractCapability

    async def run():
        admitted = asyncio.Event()
        proceed = asyncio.Event()
        pending = []
        release = tmp_path / "release-job"
        source = (
            "import time; from pathlib import Path\n"
            f"while not Path({str(release)!r}).exists(): time.sleep(.02)\n"
            "print('JOB_FINISHED')"
        )
        requests = 0

        class PauseAfterAdmission(AbstractCapability):
            async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
                if call.tool_name == wait_tool:
                    admitted.set()
                    await proceed.wait()
                return await handler(args)

        async def model(messages, info):
            nonlocal requests
            requests += 1
            if requests == 1:
                yield {
                    0: DeltaToolCall(
                        name="shell",
                        json_args=json.dumps(
                            {"command": command(source), "background": wait_tool != "shell"}
                        ),
                    )
                }
            elif requests == 2 and wait_tool == "wait_for_job":
                yield {0: DeltaToolCall(name="wait_for_job", json_args='{"job_id": "j1"}')}
            else:
                parts = messages[-1].parts
                result = next(p for p in parts if isinstance(p, ToolReturnPart))
                follow_up = next(p for p in parts if isinstance(p, UserPromptPart))
                assert "The user sent a follow-up, so the wait ended" in result.content
                assert "[j1 · running · pid " in result.content
                assert follow_up.content == "Change direction"
                assert parts.index(result) < parts.index(follow_up)
                assert runtime.jobs.get("j1").running
                yield "Steering received"

        runtime = AgentRuntime(
            Agent(
                FunctionModel(stream_function=model),
                capabilities=[create_coder(tmp_path), PauseAfterAdmission()],
            )
        )

        def take():
            messages = pending[:]
            pending.clear()
            return messages

        runtime.take_steering = take
        runtime.has_steering = lambda: bool(pending)

        async def collect():
            return [event async for event in runtime.stream("Start the job")]

        task = asyncio.create_task(collect())
        try:
            async with asyncio.timeout(10):
                await admitted.wait()
                pending.append("Change direction")
                runtime.jobs.release_waits()
                proceed.set()
                events = await task
            assert Message("Steering received") in events
            assert not pending
            job = runtime.jobs.get("j1")
            assert job.running and runtime.jobs.announceable(job) and not job.stopped
        finally:
            proceed.set()
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            runtime.jobs.stop_all()

    asyncio.run(run())


def test_completed_job_is_reported_to_the_model_at_the_next_request(tmp_path):
    """The point of the design: no `sleep`, no polling call, no extra turn."""
    prompts = []

    async def model(messages, info):
        parts = [p for m in messages for p in m.parts]
        prompts.append([p for p in parts if type(p).__name__ == "UserPromptPart"])
        step = len(prompts)
        if step == 1:
            yield {
                0: DeltaToolCall(
                    name="shell",
                    json_args=json.dumps({"command": command("print('FAST')"), "background": True}),
                )
            }
        elif step == 2:
            # Independent work while the job runs. Its exit is settled here, not
            # raced: the third request is the last, so a job still starting
            # under a loaded machine would never be announced at all.
            await eventually(exited(runtime.jobs, runtime.jobs.get("j1")))
            yield {0: DeltaToolCall(name="list_jobs", json_args="{}")}
        else:
            yield "Done."

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        async for _ in runtime.stream("go"):
            pass

    asyncio.run(run())
    assert len(prompts) == 3
    delivered = [p.content for turn in prompts for p in turn]
    assert any("j1" in text and "exit 0" in text for text in delivered), delivered
    assert not any("sleep" in text for text in delivered)


def test_unknown_job_is_a_retry_not_a_crash(tmp_path):
    runtime = runtime_with([("wait_for_job", {"job_id": "j99"})], tmp_path)

    async def run():
        return [e async for e in runtime.stream("go")]

    events = asyncio.run(run())
    summaries = [e for e in events if isinstance(e, ToolSummary)]
    assert summaries and summaries[0].outcome == "retry"


def test_purpose_labels_a_job_without_hiding_what_runs(tmp_path):
    jobs = JobRegistry()
    plain = jobs.launch("sleep 60", cwd=tmp_path)
    labelled = jobs.launch(
        "docker compose -f ops/ci/e2e.yml up --abort-on-container-exit",
        cwd=tmp_path,
        background=True,
        purpose="running   the end-to-end\nsuite",
    )
    try:
        # Without a purpose nothing changes: the command is the label.
        assert plain.label() == "sleep 60"
        assert plain.summary().startswith("[j1] sleep 60 → running · ")
        # Whitespace is normalized so a multi-line value cannot break a row.
        assert labelled.label() == "running the end-to-end suite"
        # The inventory keeps the command: a stated intention is not evidence
        # of what is actually running, and this is where you decide to stop it.
        assert "running the end-to-end suite · docker compose -f ops/ci/e2e.yml" in (
            labelled.summary()
        )
    finally:
        jobs.reset()


def test_purpose_leads_the_tool_row_but_never_replaces_the_command():
    from pcode.tool_display import target

    args = {"command": "make test", "purpose": "running the test suite"}
    assert target("shell", args) == "running the test suite · make test"
    assert target("shell", {"command": "make test"}) == "make test"
    # A non-string or blank purpose is ignored rather than rendered.
    assert target("shell", {"command": "make test", "purpose": "  "}) == "make test"
    assert target("shell", {"command": "make test", "purpose": 3}) == "make test"


def test_purpose_reaches_the_widget_row_the_inspector_and_the_output_header():
    """Three surfaces, one rule: purpose leads, the command is never dropped."""
    from io import StringIO

    from rich.console import Console

    from pcode.inspection import ToolArchive
    from pcode.runtime import ToolStarted
    from pcode.tool_panel import ToolCall
    from pcode.ui import Transcript

    started = ToolStarted(
        "shell", "detail", "1", command="docker compose up", purpose="running the e2e suite"
    )
    row = ToolCall(started, started=0.0).line()
    assert "running the e2e suite · docker compose up" in row

    archive = ToolArchive()
    archive.event(started)
    assert archive.calls[0].detail == "running the e2e suite · docker compose up"
    # Without one, the row is exactly what it was before.
    plain_archive = ToolArchive()
    plain_archive.event(ToolStarted("shell", "detail", "2", command="ls"))
    assert plain_archive.calls[0].detail == "ls"

    stream = StringIO()
    transcript = Transcript(Console(file=stream, width=100, color_system=None))
    transcript.command_scrollback = True
    transcript.command_output(
        ToolSummary(
            "shell",
            "detail",
            call_id="1",
            command="docker compose up",
            result="ok",
            purpose="running the e2e suite",
        )
    )
    printed = stream.getvalue()
    # The header carries the purpose; the command line stays runnable.
    assert "running the e2e suite" in printed
    assert "docker compose up" in printed


def test_notice_prefers_the_purpose_over_the_command(tmp_path):
    jobs = JobRegistry()
    job = jobs.launch("sleep 1", cwd=tmp_path, background=True, purpose="warming the cache")
    job.exit_code, job.ended_at = 0, job.started_at + 1
    assert notice(job).startswith("[j1] warming the cache → exit 0 after 1.0s.")
    jobs.reset()


def test_notice_text_names_the_job_and_how_to_read_it():
    jobs = JobRegistry()
    job = jobs.launch("true", cwd=".", background=True)
    job.exit_code, job.ended_at = 0, job.started_at + 2
    assert notice(job) == '[j1] true → exit 0 after 2.0s. Read its output with job_output("j1").'
    job.stopped = True
    assert "stopped" in notice(job)
    jobs.reset()


def test_registry_is_shared_so_jobs_outlive_the_run(tmp_path):
    shell = next(c for c in create_coder(tmp_path).capabilities if type(c).__name__ == "JobShell")
    assert shell.get_toolset()._jobs is registry()


@pytest.mark.parametrize("policy", ["detach", "stop"])
def test_cancel_policy_defaults_back_to_detach(policy):
    jobs = JobRegistry()
    jobs.cancel_policy = policy
    jobs.reset()
    assert jobs.cancel_policy == "detach"


def test_state_directories_and_registry_have_private_permissions(tmp_path):
    state_pcode = tmp_path / "pcode"
    jobs_dir = state_pcode / "jobs"
    jobs_dir.mkdir(parents=True)
    os.chmod(state_pcode, 0o755)
    os.chmod(jobs_dir, 0o755)

    jobs = JobRegistry(state=lambda: jobs_dir)
    job = jobs.launch(command("pass"), cwd=tmp_path)
    try:
        until_finished(jobs, job)
        home = jobs.home()
        assert home is not None
        assert (state_pcode.stat().st_mode & 0o777) == 0o700
        assert (jobs_dir.stat().st_mode & 0o777) == 0o700
        assert (home.stat().st_mode & 0o777) == 0o700
        assert (job.directory.stat().st_mode & 0o777) == 0o700
        assert ((home / "registry.json").stat().st_mode & 0o777) == 0o600
    finally:
        jobs.reset()
