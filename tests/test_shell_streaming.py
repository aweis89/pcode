import asyncio
import json
import os
import shlex
import signal
import sys
from unittest.mock import Mock

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai_harness.shell import Shell

from pcode.agent import create_coder
from pcode.app import PreviewApp
from pcode.jobs import registry
from pcode.live import AgentRuntime
from pcode.runtime import CommandOutput, ToolSummary
from pcode.shell import ShellPreview, preview_text, shown_result
from pcode.shell_tools import JobShell


def command(source):
    return f"{shlex.quote(sys.executable)} -u -c {shlex.quote(source)}"


def runtime_for(workspace, source, timeout=5, background=False, session=None):
    calls = 0

    async def model(messages, info):
        nonlocal calls
        calls += 1
        if calls == 1:
            yield {
                0: DeltaToolCall(
                    name="shell",
                    json_args=json.dumps(
                        {
                            "command": command(source),
                            "timeout": timeout,
                            "background": background,
                        }
                    ),
                )
            }
        else:
            assert calls == 2  # Output events do not add model calls.
            yield "Done."

    return AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(workspace)]), session
    )


def test_output_arrives_before_exit_and_final_result_is_unchanged(tmp_path):
    gate = tmp_path / "continue"
    runtime = runtime_for(
        tmp_path,
        "import pathlib, time, sys; print('FIRST'); print('ERROR', file=sys.stderr); "
        f"gate = pathlib.Path({str(gate)!r})\n"
        "while not gate.exists(): time.sleep(.02)\n"
        "print('LAST')",
    )
    runtime.tree.consume = Mock(wraps=runtime.tree.consume)

    async def run():
        events = []
        async with asyncio.timeout(10):
            async for event in runtime.stream("run"):
                events.append(event)
                if isinstance(event, CommandOutput) and "ERROR" in event.output:
                    assert not any(isinstance(e, ToolSummary) for e in events)
                    assert "FIRST" in event.output
                    gate.touch()
        result = next(e for e in events if isinstance(e, ToolSummary))
        preview = next(e for e in events if isinstance(e, CommandOutput))
        assert preview.call_id == result.call_id
        assert not result.failed
        # A command that finished carries its output and one status line: no
        # pid, no log paths, nothing to manage.
        assert result.result.startswith("FIRST\nERROR\nLAST\n[j1 · exit 0 · ")
        assert "wait_for_job" not in result.result
        assert result.process_id.isdecimal()
        assert all(
            call.args[0]["kind"] != "CommandOutput" for call in runtime.tree.consume.call_args_list
        )

    asyncio.run(run())


@pytest.mark.parametrize(
    ("printed", "shown"),
    [
        ("start\n 10%|#    |\r 50%|###  |\r 90%|#### |", "start\n 90%|#### |"),
        ("one\r\ntwo\r\n", "one\ntwo"),
        ("downloading 100\rdone\x1b[K", "done"),
        ("a 1%\nb 1%\n\x1b[2A\x1b[2Ka 9%\n\x1b[2Kb 9%\n", "a 9%\nb 9%"),
        ("\x1b[32m 5%\x1b[0m\r\x1b[32m50%\x1b[0m", "50%"),
        ("abc\x08\x08X", "aXc"),
        ("old\nscreen\x1b[2Jnew", "new"),
        ("top\x1b[9Aline", "topline"),
    ],
)
def test_preview_redraws_progress_in_place(printed, shown):
    assert preview_text(printed) == shown


def test_a_long_progress_bar_keeps_the_lines_above_it():
    from pydantic_ai_harness.shell import CommandOutputEvent, CommandStartedEvent

    preview = ShellPreview()
    preview.update(CommandStartedEvent(tool_call_id="c", command="install", pid=1))
    shown = preview.update(CommandOutputEvent(tool_call_id="c", text="Resolving\n"))
    for step in range(2000):
        frame = f"\r\x1b[32m{'#' * 20}\x1b[0m {step}/2000"
        # Pieces can end anywhere, an escape sequence included.
        for piece in (frame[:4], frame[4:]):
            shown = preview.update(CommandOutputEvent(tool_call_id="c", text=piece))
    assert shown.output == f"Resolving\n{'#' * 20} 1999/2000"


def test_one_very_long_line_does_not_blank_the_preview():
    from pydantic_ai_harness.shell import CommandOutputEvent, CommandStartedEvent

    preview = ShellPreview()
    preview.update(CommandStartedEvent(tool_call_id="c", command="cat", pid=1))
    shown = preview.update(
        CommandOutputEvent(tool_call_id="c", text="start\n" + "x" * 20_000 + "\n")
    )
    assert shown.output.endswith("xxx")


def test_a_redraw_leaves_the_reduced_notice_alone():
    from pcode.shell import REDUCED_SHELL_OUTPUT

    result = f"{REDUCED_SHELL_OUTPUT}\na\n\x1b[5A\x1b[Jbar\n[j1 · exit 0 · 1.0s]"
    assert shown_result(result) == f"{REDUCED_SHELL_OUTPUT}\nbar\n[j1 · exit 0 · 1.0s]"


def test_a_bar_faster_than_the_preview_leaves_no_old_frames(tmp_path):
    from types import SimpleNamespace

    from pcode.shell_tools import _OutputStream

    log = tmp_path / "out.log"
    log.write_text("")
    emitted: list[str] = []

    async def emit(event):
        emitted.append(event.text)

    async def run():
        stream = _OutputStream(SimpleNamespace(output_path=log), SimpleNamespace(emit=emit))
        for start in range(0, 20_000, 4_000):
            with log.open("a") as out:
                out.write("".join(f"\r{step:05d} done" for step in range(start, start + 4_000)))
            await stream.emit()
        await stream.drain()

    asyncio.run(run())
    assert preview_text("".join(emitted)) == "19999 done"


def test_finished_result_keeps_its_marker_below_a_redrawn_bar():
    marker = "[j1 · exit 0 · 1.0s]"
    assert shown_result(f" 1%\r99%\n{marker}") == f"99%\n{marker}"
    assert shown_result({"not": "text"}) == {"not": "text"}


def test_preview_sanitizes_before_clipping_and_shows_an_unfinished_line():
    assert preview_text("unfinished") == "unfinished"
    # Half an escape sequence waits for the rest of it.
    for half in ("\x1b", "\x1b[", "\x1b[3", "\x1b]0;title", "\x1b]0;title\x1b"):
        assert preview_text("text" + half) == "text"
    assert preview_text("token=abc\n") == "token=abc"
    output = preview_text("\x1b[31m[bold]literal[/bold]\x1b[0m\n")
    assert "\x1b" not in output
    assert "[bold]literal[/bold]" in output
    assert "界" in preview_text("界\n")
    assert len(preview_text("x\n" * 100000)) <= 131072


@pytest.mark.parametrize("background", [False, True])
def test_wait_limit_returns_live_job_and_clears_preview(tmp_path, background):
    runtime = runtime_for(
        tmp_path,
        "import time; print('READY'); time.sleep(60)",
        # Long enough for a busy runner to start Python and print before it is over.
        timeout=0.5 if background else 3,
        background=background,
    )

    async def run():
        app = PreviewApp(runtime=runtime)
        saw_preview = False
        pid = None
        try:
            async for event in runtime.stream("run"):
                if isinstance(event, CommandOutput) and event.output:
                    saw_preview = True
                    app.present_events((event,))
                    assert app.activity.command_outputs
                if isinstance(event, ToolSummary):
                    pid = int(event.process_id)
                    app.present_events((event,))
                    assert not app.activity.command_outputs
                    assert not event.failed
                    assert "still running" in event.detail
                    # A running command is the one case that needs handles.
                    assert "[j1 · running · pid " in event.result
                    assert 'wait_for_job("j1")' in event.result
                    os.kill(pid, 0)  # The wait ended, not the command.
            assert saw_preview is not background
            assert [job.id for job in runtime.jobs.running()] == ["j1"]
        finally:
            if pid is not None:
                os.killpg(pid, signal.SIGTERM)

    asyncio.run(run())


def test_coder_registers_job_tools_and_isolates_run_state(tmp_path):
    async def run():
        shell = next(c for c in create_coder(tmp_path).capabilities if isinstance(c, Shell))
        assert type(shell) is JobShell
        assert shell.tools == ["shell"]
        assert shell.default_timeout == 270
        base = shell.get_toolset()
        first = await base.for_run(None)
        second = await base.for_run(None)
        assert type(first) is type(base)
        assert first is not second
        assert set(first.tools) == {
            "shell",
            "wait_for_job",
            "job_output",
            "stop_job",
            "list_jobs",
        }
        # The registry is the one thing that must not be per-run: a job is
        # meant to outlive exactly that scope.
        assert first._jobs is second._jobs is registry()

    asyncio.run(run())


def child_pid_of(runtime, tmp_path, policy):
    """Cancel a stream mid-command under `policy`; return the command's pid."""

    async def run():
        pid = None
        ready = asyncio.Event()

        async def consume():
            nonlocal pid
            async for event in runtime.stream("run"):
                if isinstance(event, CommandOutput) and "CHILD_PID=" in event.output:
                    pid = int(event.output.split("CHILD_PID=")[1].splitlines()[0])
                    ready.set()

        task = asyncio.create_task(consume())
        try:
            await asyncio.wait_for(ready.wait(), 10)
        finally:
            runtime.jobs.cancel_policy = policy
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        assert pid is not None
        return pid

    return asyncio.run(run())


def source_reporting_pid():
    return "import os, time; print(f'CHILD_PID={os.getpid()}'); time.sleep(60)"


def test_interrupting_a_wait_leaves_the_command_running(tmp_path):
    """A typed follow-up abandons the wait; the command is not its casualty."""
    runtime = runtime_for(tmp_path, source_reporting_pid())
    pid = child_pid_of(runtime, tmp_path, "detach")
    try:
        os.kill(pid, 0)
        job = runtime.jobs.get("j1")
        assert job.running and job.detached
        # Detaching is what makes the job worth announcing later: the model is
        # holding a handle it never asked for.
        assert runtime.jobs.take_announcements("model") == []
    finally:
        # The command's pid is not its group leader; the registry knows which
        # session to signal.
        runtime.jobs.stop_all()


def test_explicit_cancellation_stops_the_command(tmp_path):
    """Ctrl+C means stop working, so the command the turn waited on stops too."""
    runtime = runtime_for(tmp_path, source_reporting_pid())
    pid = child_pid_of(runtime, tmp_path, "stop")

    async def wait_for_exit():
        async with asyncio.timeout(10):
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    return
                await asyncio.sleep(0.02)

    asyncio.run(wait_for_exit())
    assert runtime.jobs.get("j1").stopped


def test_parallel_commands_keep_their_own_call_identity(tmp_path):
    calls = 0

    async def model(messages, info):
        nonlocal calls
        calls += 1
        if calls == 1:
            yield {
                i: DeltaToolCall(
                    name="shell",
                    tool_call_id=f"shell-{i}",
                    json_args=json.dumps(
                        {"command": command(f"import time; print('{name}'); time.sleep(.2)")}
                    ),
                )
                for i, name in enumerate(("ALPHA", "BETA"))
            }
        else:
            yield "Done."

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    )

    async def run():
        events = [event async for event in runtime.stream("run both")]
        previews = [event for event in events if isinstance(event, CommandOutput)]
        results = {event.call_id: event for event in events if isinstance(event, ToolSummary)}
        assert {event.call_id for event in previews} == {"shell-0", "shell-1"}
        for event in previews:
            result = results[event.call_id]
            assert event.command == result.command
            assert result.result.startswith(event.output.strip())
        assert calls == 2

    asyncio.run(run())


def test_preview_keeps_the_end_of_long_output_and_reports_a_nonzero_status(tmp_path):
    runtime = runtime_for(tmp_path, "import sys; print('x' * 20000 + 'END'); sys.exit(7)")

    async def run():
        events = [event async for event in runtime.stream("run")]
        result = next(e for e in events if isinstance(e, ToolSummary))
        # It ran and exited non-zero: marked apart from success, not a failure.
        assert not result.failed and result.exit_code == 7 and "exit 7" in result.detail
        assert "· exit 7 ·" in result.error
        previews = [e for e in events if isinstance(e, CommandOutput)]
        assert previews[-1].output.endswith("END")
        assert len(previews[-1].output) < 17000

    asyncio.run(run())


def test_result_marker_supersedes_an_earlier_running_event():
    """The event is a snapshot; the marker is written after the wait ended."""
    from pcode.tool_display import job_status

    running = "starting\n[j4 · running · pid 12 · 1.0s] Started in the background."
    assert job_status(running) == ("j4 · still running", False)
    # A command that exits between the event and the result must not be
    # reported as running just because the event said so.
    assert job_status("boom\n[j4 · exit 9 · 2.0s]") == ("j4 · exit 9", False)
    assert job_status("[j4 · exit 0 · 2.0s]") == ("", False)
    assert job_status("no marker here") == ("", False)


def test_wait_for_job_streams_tail_on_chatty_job(tmp_path):
    """Waiting on a job that already wrote >16 KB streams its fresh tail instead of freezing."""
    from types import SimpleNamespace

    from pcode.shell_tools import _EVENT_BUDGET_BYTES, _OutputStream

    log = tmp_path / "out.log"
    old_lines = [f"old-{i:04d} " + ("x" * 70) for i in range(400)]  # >30 KB
    log.write_text("\n".join(old_lines) + "\n")
    job = SimpleNamespace(output_path=log)
    emitted: list[str] = []

    async def fake_emit(event):
        emitted.append(event.text)

    ctx = SimpleNamespace(emit=fake_emit)

    async def run():
        stream = _OutputStream(job, ctx, from_tail=True)
        assert stream.start_offset > _EVENT_BUDGET_BYTES
        await stream.drain()
        # Append fresh live output after wait attaches.
        with log.open("a") as fh:
            fh.write("fresh-live-line\n")
        await stream.drain()
        joined = "".join(emitted)
        assert "old-0000" not in joined
        assert "fresh-live-line" in joined
        assert not stream.truncated

        # `until_output` (`matching=True`) still starts at byte 0 so it never misses early banners.
        match_stream = _OutputStream(job, ctx, matching=True, from_tail=True)
        assert match_stream.start_offset == 0

    asyncio.run(run())


def test_preview_keeps_rolling_after_its_first_16_kb(tmp_path, monkeypatch):
    """A long progress display goes on updating instead of freezing at a byte budget."""
    from types import SimpleNamespace

    from pcode import shell_tools

    monkeypatch.setattr(shell_tools, "_BUSY_EMIT_SECONDS", 0)
    log = tmp_path / "out.log"
    log.write_text("")
    emitted: list[str] = []

    async def fake_emit(event):
        emitted.append(event.text)

    async def run():
        stream = shell_tools._OutputStream(
            SimpleNamespace(output_path=log), SimpleNamespace(emit=fake_emit)
        )
        for step in range(3000):
            with log.open("a") as out:
                out.write(f"\r{step:04d} of 3000")
            await stream.emit()
        assert emitted[-1] == "\r2999 of 3000" and not stream.truncated
        # Far behind, it goes on from the end rather than through what it missed.
        with log.open("a") as out:
            out.write("\nmissed" * 20_000 + "\nlatest\n")
        await stream.emit()
        assert stream.truncated
        assert emitted[-1].endswith("missed\nlatest\n") and len(emitted[-1]) < 16_000

    asyncio.run(run())


def test_until_output_reads_what_the_preview_skips(tmp_path):
    from types import SimpleNamespace

    from pcode.shell_tools import _OutputStream

    log = tmp_path / "out.log"
    log.write_text("x\n" * 5_000 + "READY\n" + "y\n" * 20_000)

    async def emit(event):
        pass

    async def run():
        stream = _OutputStream(
            SimpleNamespace(output_path=log), SimpleNamespace(emit=emit), matching=True
        )
        await stream.emit()
        assert "READY" in stream.matchable

    asyncio.run(run())
