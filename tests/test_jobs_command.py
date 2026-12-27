"""`/jobs`, and the terminal's side of job reporting."""

import asyncio
import shlex
import sys
import time
from io import StringIO
from unittest.mock import AsyncMock

import pytest
from rich.console import Console

from pcode.app import PreviewApp
from pcode.jobs import Job, JobRegistry
from pcode.preferences import save_preferences


class Runtime:
    """Enough runtime for the app's job paths; no model, no session."""

    session = None
    history: list = []

    def __init__(self):
        self.jobs = JobRegistry()


def command(source):
    return f"{shlex.quote(sys.executable)} -u -c {shlex.quote(source)}"


def app_with_jobs():
    app = PreviewApp(model="test:local", runtime=Runtime())
    return app, app.runtime.jobs


def run_jobs(app, argument):
    """Run `/jobs ARGUMENT` the way the controller does."""
    asyncio.run(app.controller.jobs(argument))


def test_bare_jobs_opens_the_browser_only_when_there_is_something_to_browse(tmp_path):
    app, registry = app_with_jobs()
    app.browse_jobs = AsyncMock()
    run_jobs(app, "")
    app.browse_jobs.assert_not_awaited()
    registry.launch(command("pass"), cwd=tmp_path)
    run_jobs(app, "")
    app.browse_jobs.assert_awaited_once()
    # `list` predates the browser and still opens it.
    run_jobs(app, "list")
    assert app.browse_jobs.await_count == 2


def test_jobs_stop_all_reports_each_stop_once(tmp_path):
    app, jobs = app_with_jobs()
    jobs.launch(command("pass"), cwd=tmp_path)
    live = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    run_jobs(app, "stop all")
    assert not live.running and live.outcome() == "stopped"
    # Stopping reported it, so the idle watcher must not say it again.
    assert app.controller.report_finished_jobs() == []


def test_jobs_arguments_offer_running_ids_for_stop_and_watch(tmp_path):
    app, jobs = app_with_jobs()
    assert app.controller.jobs_arguments() == ("unwatch", "stop all")
    live = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path)
    done = jobs.launch(command("pass"), cwd=tmp_path)
    until_finished(jobs, done)
    assert app.controller.jobs_arguments() == (
        "unwatch",
        "stop all",
        f"stop {live.id}",
        f"watch {live.id}",
    )
    jobs.stop(live)


def test_jobs_rejects_unknown_actions_and_ids(tmp_path):
    app, jobs = app_with_jobs()
    with pytest.raises(ValueError, match="stop ID, stop all, watch ID, or unwatch"):
        run_jobs(app, "burn")
    with pytest.raises(ValueError, match="No job 'j9'"):
        run_jobs(app, "stop j9")


def test_cancel_policy_is_set_for_the_registry_and_survives_a_bare_runtime():
    app, jobs = app_with_jobs()
    app.controller.set_cancel_policy("stop")
    assert jobs.cancel_policy == "stop"
    app.controller.set_cancel_policy("detach")
    assert jobs.cancel_policy == "detach"
    # A preview app without a live runtime has no registry; this must not raise.
    PreviewApp().controller.set_cancel_policy("stop")
    assert PreviewApp().controller.report_finished_jobs() == []
    assert PreviewApp().controller.refresh_jobs() is False
    assert PreviewApp().controller.wake_prompt() is None


def until_finished(jobs, *watched):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        jobs.refresh()
        if all(not job.running for job in watched):
            return
        time.sleep(0.02)
    raise AssertionError("jobs did not finish")


def test_job_count_includes_waited_jobs_but_not_completed_work(tmp_path):
    app, jobs = app_with_jobs()
    live = jobs.launch(
        command("import time; time.sleep(60)"), cwd=tmp_path, background=True, purpose="serving"
    )
    assert app.controller.refresh_jobs() is True
    assert app.activity.job_count == 1
    # Waiting on a background job changes the main status, not how many jobs are running.
    live.waiting = True
    assert app.controller.refresh_jobs() is False
    assert app.activity.job_count == 1
    live.waiting = False
    failed = jobs.launch(command("import sys; sys.exit(2)"), cwd=tmp_path, background=True)
    until_finished(jobs, failed)
    app.controller.refresh_jobs()
    assert app.activity.job_count == 1
    # Hiding the completed job must not consume its deferred completion notice.
    assert "ui" not in failed.announced
    assert [job.id for job in app.controller.report_finished_jobs()] == ["j2"]
    app.controller.refresh_jobs()
    assert app.activity.job_count == 1
    jobs.stop(live)
    app.controller.refresh_jobs()
    assert app.activity.job_count == 0


def test_job_count_skips_short_foreground_waits(tmp_path):
    from pcode.controller import FOREGROUND_JOB_COUNT_DELAY_SECONDS

    app, jobs = app_with_jobs()
    fg = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, background=False)
    fg.waiting = True
    try:
        # A brand-new foreground wait stays out of the `N jobs` pill.
        assert app.controller.refresh_jobs() is False
        assert app.activity.job_count == 0

        # Once it runs past the grace window, the badge counts it.
        fg.started_at = time.time() - FOREGROUND_JOB_COUNT_DELAY_SECONDS - 0.1
        assert app.controller.refresh_jobs() is True
        assert app.activity.job_count == 1

        # A foreground job that outlived its wait (handle handed to model) counts immediately.
        fg.started_at = time.time()
        jobs.mark_waited(fg)
        assert app.controller.refresh_jobs() is False
        assert app.activity.job_count == 1
    finally:
        jobs.stop(fg)

    # Detached and adopted jobs count immediately even when younger than the grace window.
    detached = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, background=False)
    detached.waiting = True
    detached.detached = True
    adopted = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, background=False)
    adopted.waiting = True
    adopted.adopted = True
    try:
        assert app.controller.refresh_jobs() is True
        assert app.activity.job_count == 2
    finally:
        jobs.stop(detached)
        jobs.stop(adopted)


def test_foreground_shell_marks_waiting_before_emitting_started_event(tmp_path):
    """A 1s job poll waking during CommandStartedEvent must not flash `1 job`."""
    import asyncio
    from types import SimpleNamespace

    from pcode.shell_tools import JobShell

    app, jobs = app_with_jobs()
    toolset = JobShell(workdir=tmp_path)._make_toolset()
    toolset._jobs = jobs
    seen_counts = []

    async def fake_emit(event):
        if type(event).__name__ == "CommandStartedEvent":
            app.controller.refresh_jobs()
            seen_counts.append(app.activity.job_count)

    ctx = SimpleNamespace(tool_call_id="c1", emit=fake_emit, capabilities={})
    asyncio.run(toolset.shell(ctx, command("print('hi')")))
    assert seen_counts == [0]


def test_job_count_excludes_older_exits(tmp_path):
    app, jobs = app_with_jobs()
    done = jobs.launch(command("import sys; sys.exit(3)"), cwd=tmp_path, background=True)
    until_finished(jobs, done)
    live = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, purpose="serving")
    app.controller.refresh_jobs()
    assert app.activity.job_count == 1
    jobs.stop(live)


@pytest.mark.parametrize("busy", [False, True])
@pytest.mark.parametrize("show_commands", ["off", "on"])
@pytest.mark.parametrize("outcome", ["success", "failure", "crash", "stopped"])
def test_finished_jobs_leave_footer_count_and_report_once_like_run_commands(
    tmp_path, busy, show_commands, outcome
):
    save_preferences(show_commands=show_commands, tool_error_scrollback="on")
    stream = StringIO()
    app = PreviewApp(
        model="test:local",
        runtime=Runtime(),
        console=Console(file=stream, width=100, color_system=None),
    )
    app.activity.busy = busy
    jobs = app.runtime.jobs
    job = Job(
        id="j12",
        command="make test",
        directory=tmp_path,
        supervisor_pid=0,
        started_at=time.time(),
        background=True,
        purpose="running the suite",
    )
    jobs.jobs[job.id] = job
    job.output_path.write_text("test output\n")
    assert app.controller.refresh_jobs() is True
    assert app.activity.job_count == 1

    job.ended_at = job.started_at + 8.8
    job.stopped = outcome == "stopped"
    job.exit_code = {"success": 0, "failure": 2, "crash": -11}.get(outcome)
    assert app.controller.refresh_jobs() is True
    assert app.activity.job_count == 0
    assert job.announced == set()
    assert stream.getvalue() == ""
    assert app.controller.refresh_jobs() is False

    # The turn-end/idle reporter, not the count refresh, owns the completion.
    app.activity.busy = False
    assert app.controller.report_finished_jobs() == [job]
    printed = stream.getvalue()
    # A non-zero exit or a stop is an ordinary ending; only a crash failed.
    marker = {"success": "✓", "crash": "✗"}.get(outcome, "•")
    assert f"{marker} Run shell · j12 · " in printed
    assert "j12" in printed and "8.8s" in printed
    assert "make test" in printed
    assert job.outcome() in printed
    if show_commands == "on":
        assert "$ make test" in printed
        assert "running the suite" in printed
        assert "test output" in printed
    else:
        assert "test output" not in printed
    assert app.controller.report_finished_jobs() == []
    assert stream.getvalue() == printed
    # Completion uses the retained command renderer, so redraws keep it too.
    stream.seek(0)
    stream.truncate()
    for objects, end, soft_wrap in app.transcript.replay():
        app.transcript.console.print(*objects, end=end, soft_wrap=soft_wrap)
    assert stream.getvalue() == printed
    # Terminal delivery does not consume the model's independent notification.
    assert jobs.take_announcements("model") == [job]


def test_collected_job_exit_prints_where_the_wait_settled(tmp_path):
    """Not after the final answer, minutes after the model already acted on it."""
    from pcode.controller import delivered_job
    from pcode.runtime import ToolSummary

    stream = StringIO()
    app = PreviewApp(
        model="test:local",
        runtime=Runtime(),
        console=Console(file=stream, width=100, color_system=None),
    )
    app.activity.busy = True
    jobs = app.runtime.jobs
    done = jobs.launch(command("pass"), cwd=tmp_path, background=True)
    live = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, background=True)

    def settle(event):
        # What the turn loop does with each event it shows.
        app.present_events((event,))
        app.controller.report_delivered_job(delivered_job(event))

    try:
        until_finished(jobs, done)
        settle(ToolSummary("wait_for_job", "j2 · still running", outcome="success"))
        assert stream.getvalue() == ""
        settle(ToolSummary("wait_for_job", "j1", outcome="success"))
        assert stream.getvalue().startswith("✓ Run shell · j1 · exit 0 · ")
        # Reported once: neither a second read nor the idle reporter repeats it.
        settle(ToolSummary("job_output", "j1", outcome="success"))
        assert app.controller.report_finished_jobs() == []
        assert stream.getvalue().count("j1") == 1
    finally:
        jobs.stop(live)


def test_wake_prompt_is_the_notice_for_jobs_the_model_launched(tmp_path, monkeypatch):
    app, jobs = app_with_jobs()
    background = jobs.launch(
        command("import sys; print('boom'); sys.exit(1)"), cwd=tmp_path, background=True
    )
    foreground = jobs.launch(command("pass"), cwd=tmp_path)
    until_finished(jobs, background, foreground)
    prompt = app.controller.wake_prompt()
    # The failed background job wakes the model with its tail; the foreground
    # command reported itself inside its own call and is nobody's news.
    assert prompt is not None and "[j1]" in prompt and "boom" in prompt and "j2" not in prompt
    # Waking is delivery: the next request must not repeat it.
    assert app.controller.wake_prompt() is None
    assert [job.id for job in jobs.take_announcements("model")] == []
    adopted = jobs.launch(command("pass"), cwd=tmp_path, background=True)
    adopted.adopted = True
    stopped = jobs.launch(command("import time; time.sleep(60)"), cwd=tmp_path, background=True)
    until_finished(jobs, adopted)
    jobs.stop(stopped)
    assert app.controller.wake_prompt() is None
    fresh = jobs.launch(command("pass"), cwd=tmp_path, background=True)
    until_finished(jobs, fresh)
    monkeypatch.setattr("pcode.controller.load_preferences", lambda: {"job_wake": "off"})
    assert app.controller.wake_prompt() is None


def test_jobs_watch_pins_the_tail_until_the_job_ends(tmp_path):
    app, jobs = app_with_jobs()
    live = jobs.launch(
        command("import time; print('serving on 8000', flush=True); time.sleep(60)"), cwd=tmp_path
    )
    with pytest.raises(ValueError, match="No job 'j9'"):
        run_jobs(app, "watch j9")
    run_jobs(app, "watch j1")
    assert app.activity.watched_job == "j1"

    def pinned():
        app.controller.refresh_jobs()
        preview = app.activity.command_outputs.get("job:j1")
        return preview is not None and "serving on 8000" in preview.output

    deadline = time.monotonic() + 10
    while not pinned() and time.monotonic() < deadline:
        time.sleep(0.02)
    assert pinned()
    jobs.stop(live)
    app.controller.refresh_jobs()
    assert app.activity.watched_job == "" and "job:j1" not in app.activity.command_outputs
    with pytest.raises(ValueError, match="has finished"):
        run_jobs(app, "watch j1")


def test_job_tail_shows_live_output_without_taking_the_watch_pin(tmp_path):
    app, jobs = app_with_jobs()
    live = jobs.launch(
        command("import time; print('10%\\r20%', end='', flush=True); time.sleep(60)"),
        cwd=tmp_path,
    )
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        tail = asyncio.run(app.controller.query("job_tail", "j1"))
        if tail["output"]:
            break
        time.sleep(0.02)
    assert tail == {"output": "20%", "running": True}
    assert app.activity.watched_job == ""
    jobs.stop(live)
    assert asyncio.run(app.controller.query("job_tail", "j1"))["running"] is False
    assert asyncio.run(app.controller.query("job_tail", "j9")) is None
