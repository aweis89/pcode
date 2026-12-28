import json
from pathlib import Path

import pytest

from pcode.board_evidence import Evidence, _cleanup, evidence
from pcode.sessions import SessionInfo, write_info


@pytest.fixture
def project(tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    monkeypatch.setenv("PCODE_SESSION_DIR", str(root))
    directory = root / "session"
    directory.mkdir(parents=True)
    repo = tmp_path / "repo"
    (repo / ".git").mkdir(parents=True)
    return repo


def save(project: Path, /, *events, **metadata):
    directory = project.parent / "sessions" / "session"
    values = dict(
        id="session",
        model="test",
        created="",
        updated="",
        turns=1,
        packages={},
        project=str(project),
        workspace=str(project),
        status="complete",
    )
    write_info(directory, SessionInfo(**(values | metadata)))
    with (directory / "transcript.jsonl").open("w") as stream:
        for event in events:
            print(json.dumps(event), file=stream)
    return directory


def turn(*events, run="first", answer="Done."):
    return [
        dict(kind="turn_started", run_id=run, prompt="Private prompt"),
        *events,
        dict(kind="Message", markdown=answer, run_id=run),
        dict(kind="turn_completed", run_id=run),
    ]


def shell(command, result, **extra):
    return (
        dict(kind="ToolSummary", name="shell", command=command, result=result, exit_code=0) | extra
    )


def test_nested_fork_only_credits_its_own_work(project):
    save(
        project,
        *turn(run="original"),
        dict(kind="forked", source="original", run_id="original"),
        *turn(shell("git commit -m old", "[parent 1122334] old"), run="inherited"),
        dict(kind="forked", source="parent", run_id="inherited"),
        *turn(shell("git commit -m new", "[child 5566778] new"), run="own"),
        forked_from="parent",
    )
    result = evidence(project, "session")
    assert result and result.commits == ["5566778"] and result.revision == "own"


@pytest.mark.parametrize("source", [None, "other", "parent"])
def test_fork_without_attributable_turns_is_not_delivered(project, source):
    marker = [dict(kind="forked", source=source, run_id="first")] if source else []
    save(project, *turn(), *marker, forked_from="parent")
    assert evidence(project, "session") is None


@pytest.mark.parametrize("legacy", [True, False])
def test_removed_worktree(project, legacy):
    workspace = project / ".worktrees" / "gone"
    save(
        project,
        *turn(
            dict(kind="EditCompleted", path="src/b", patch="private patch"),
            dict(kind="EditCompleted", path=str(workspace / "src/b")),
            dict(kind="EditCompleted", path="../outside"),
            dict(kind="EditCompleted", path="/outside"),
            dict(kind="ToolSummary", name="write_file", detail="src/a → Write finished"),
            shell("git add . && git commit -m message", "[topic 1234567] private subject\n"),
        ),
        *turn(
            shell("git commit -qm 'a; b\n\nbody' && git log --oneline -1", "abcdef12 msg"),
            run="last",
        ),
        workspace=str(workspace),
        project=None if legacy else str(project),
    )
    assert evidence(project, "session") == Evidence(
        workspace,
        ["1234567", "abcdef12"],
        ["src/b", "src/a"],
        False,
        "last",
        True,
        changed_at=float("inf"),
    )


def test_merge_output_and_reverted_paths(project):
    save(
        project,
        *turn(
            dict(kind="EditCompleted", path="config"),
            dict(kind="EditCompleted", path="scratch"),
            shell("git checkout config && pytest", ""),
            shell("pytest tests; rm -f scratch", ""),
            shell("git merge old && git rev-parse HEAD", "abcdabcd"),
            dict(kind="EditCompleted", path="config"),
            shell("git log -1", "badcafe"),
            shell("git merge topic && git rev-parse HEAD", "deadbeef"),
            shell("touch unfinished", ""),
        ),
        start_commit="a" * 40,
    )
    session = evidence(project, "session")
    assert session.start_commit == "a" * 40
    assert session.merge_candidates == ("deadbeef",)
    assert session.withdrawn == ("scratch",)
    assert session.unscoped


@pytest.mark.parametrize(
    "command",
    [
        "false && rm config; true",
        "cd subdir && rm -f config",
        "git checkout config",
        "git restore config; true",
    ],
)
def test_ambiguous_cleanup_is_not_evidence(command):
    assert _cleanup(command, "") is None


def test_chained_commit_queries(project):
    save(
        project,
        *turn(
            shell("git commit -qm a && git log --oneline -1 && git status", "abcdef0 a\nclean"),
            shell("git commit -qm b && git status\ngit log --oneline -1", "clean\n1234567 b"),
            shell("git commit -m c && git push", "[main abcdef1] c\nfailed", exit_code=1),
            shell(
                "git rev-parse HEAD && git commit -qm d && git rev-parse HEAD", "aaaaaaa\nbbbbbbb"
            ),
            shell("git commit -qm e && cd .. && git rev-parse HEAD", "ccccccc"),
        ),
    )
    assert evidence(project, "session").commits == ["abcdef0", "abcdef1"]


def test_failed_commit_cannot_claim_head(project):
    save(project, *turn(shell("git commit -m fix; git rev-parse HEAD", "deadbeef")))
    assert evidence(project, "session").commits == []


def test_shell_write_after_receipt_requires_full_status(project):
    save(
        project,
        *turn(shell("git commit -m fix", "[main abcdef0] fix"), shell("touch outstanding", "")),
    )
    assert evidence(project, "session").unscoped


def test_shared_checkout_does_not_claim_unrelated_commits(project):
    receipt = "[main abcdef0] subject"
    save(
        project,
        *turn(
            shell("git log", receipt),
            shell("git commit", receipt, failed=True),
            shell("git commit", receipt, exit_code=1),
            shell("git commit --dry-run && git rev-parse HEAD", "badcafe"),
            shell("git commit", "[main (root-commit) 1234abc] message"),
            answer="Also inspected abcdef0.",
        ),
    )
    assert evidence(project, "session") == Evidence(project, ["1234abc"], [], False, "first")


@pytest.mark.parametrize("tool", ["shell", "run_code", "delegate_task", "unknown"])
def test_unknown_writes_are_not_qa(project, tool):
    save(project, *turn(dict(kind="ToolStarted", name=tool)))
    assert evidence(project, "session") == Evidence(project, [], [], False, "first")


def test_read_only_and_side_question(project):
    save(
        project,
        *turn(dict(kind="ToolSummary", name="read_file"), answer="42."),
        dict(kind="turn_started", run_id="side", side={"id": "s"}),
        dict(kind="Message", run_id="side", markdown="Another answer."),
        dict(kind="turn_completed", run_id="side"),
    )
    assert evidence(project, "session") == Evidence(project, [], [], True, "first")


@pytest.mark.parametrize("status", ["running", "new", "failed", "cancelled", "interrupted"])
def test_unsettled_metadata(project, status):
    save(project, *turn(), status=status)
    assert evidence(project, "session") is None


@pytest.mark.parametrize(
    "events",
    [
        turn()[:-1],
        turn(answer=""),
        turn(answer="Proceed?"),
        turn(dict(kind="PlanUpdated", items=[dict(status="blocked")])),
        [*turn(), dict(kind="turn_started", run_id="new")],
        [*turn(), dict(kind="turn_failed", run_id="first")],
    ],
)
def test_unsettled_transcript(project, events):
    save(project, *events)
    assert evidence(project, "session") is None


def test_private_or_blocked_session(project):
    directory = save(project, *turn())
    assert evidence(project.parent, "session") is None
    assert evidence(project, "../sessions/session") is None
    (directory / "attention.json").write_text('{"kind":"question"}')
    assert evidence(project, "session") is None


def test_structured_receipts_follow_other_worktrees_and_checkpoints(tmp_path):
    from pcode.board_evidence import _extract
    from pcode.change_events import ChangeEvent

    repo = tmp_path / "repo"
    other = repo / ".worktrees" / "feature"
    head, base = "a" * 40, "b" * 40
    events = [
        ChangeEvent("one", "edit", other, repo / ".git", ("src/x.py",), call_id="e1"),
        ChangeEvent("one", "commit", other, repo / ".git", base=base, head=head),
        ChangeEvent("one", "integration", other, repo / ".git", base=base, head="c" * 40),
    ]
    edit = dict(kind="EditCompleted", call_id="e1", path=str(other / "src/x.py"), run_id="one")
    found = _extract(repo, turn(edit, run="one"), None, events=events)
    assert found.paths == ["src/x.py"] and found.commits == [head]
    assert found.integrations == ((base, "c" * 40),) and not found.read_only
    # Delivered through "one": only the later question counts, so nothing is pending.
    later = _extract(
        repo, turn(edit, run="one") + turn(run="two"), None, events=events, since="one"
    )
    assert later.paths == [] and later.commits == [] and later.integrations == ()
    assert later.revision == "two" and later.read_only


def test_legacy_edit_through_sibling_worktree_maps_to_repository_path(tmp_path):
    from pcode.board_evidence import _extract

    repo = tmp_path / "repo"
    edit = dict(kind="EditCompleted", call_id="e", path=str(repo / ".worktrees/x/app/a.swift"))
    assert _extract(repo, turn(edit), None).paths == ["app/a.swift"]


def test_missing_checkpoint_turn_and_run_scoped_edits(tmp_path):
    from pcode.board_evidence import _extract
    from pcode.change_events import ChangeEvent

    repo = tmp_path / "repo"
    other = repo / ".worktrees" / "b"
    edit = dict(kind="EditCompleted", call_id="e", path=str(other / "x.py"), run_id="one")
    # A delivered turn that's no longer on this branch: don't mix old and new work.
    assert _extract(repo, turn(edit, run="one"), None, since="gone") is None
    # The same call ID in another run doesn't borrow this run's mapping.
    wrong = ChangeEvent("two", "edit", other, repo / ".git", ("elsewhere.py",), call_id="e")
    found = _extract(repo, turn(edit, run="one"), None, events=[wrong])
    assert found.paths == ["x.py"] and found.others == ((str(other), ("x.py",)),)


def test_turn_times_restart_after_a_delivered_change(project):
    def timed(run, start, end, **extra):
        events = turn(run=run)
        events[0] |= {"time": f"2026-01-01T00:00:{start}+00:00"} | extra
        events[-1]["time"] = f"2026-01-01T00:00:{end}+00:00"
        return events

    first, second = timed("first", "00", "10"), timed("second", "20", "30")
    # An automatic continuation is still the same stretch of work.
    interrupted = [first[0], *timed("rest", "05", "10", continuation=True)]
    zero = 1767225600.0
    save(project, *interrupted, *second)
    assert evidence(project, "session").turns == ((zero, zero + 10), (zero + 20, zero + 30))
    assert evidence(project, "session", "rest").turns == ((zero + 20, zero + 30),)


def test_last_edit_time_restarts_with_each_delivered_change(project):
    def edit(time, path="a.py"):
        return dict(kind="EditCompleted", path=path, time=f"2026-12-20T10:00:{time:02}+00:00")

    save(project, *turn(edit(5), edit(3)), *turn(edit(9, "/elsewhere"), run="second"))
    first = evidence(project, "session")
    assert first.changed_at == 1797760805.0  # The edit outside the workspace isn't its work.
    assert evidence(project, "session", since="first").changed_at is None
    save(project, *turn(edit(5), dict(kind="EditCompleted", path="b.py")))
    assert evidence(project, "session").changed_at == float("inf")


def test_a_commit_command_counts_as_a_change_from_when_it_starts(project):
    start = dict(kind="ToolStarted", name="shell", command="git commit -qm x && git push")
    wait = start | dict(name="wait_for_job", time="2026-12-20T11:00:00+00:00")
    save(project, *turn(start | dict(time="2026-12-20T10:00:00+00:00"), wait))
    assert evidence(project, "session").changed_at == 1797760800.0
