import json

from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import board_completion
from pcode.board_evidence import Evidence


def test_batch_positive_evidence_only(repo, monkeypatch, capsys):
    commit(repo, "edited")
    sha = git(repo, "rev-parse", "HEAD")
    sessions = {
        "qa": Evidence(repo, [], [], True, "1"),
        "unknown": Evidence(repo, [], [], False, "1"),
        "merged": Evidence(repo, [sha], ["edited"], False, "1"),
        "missing": Evidence(repo, [sha], ["other"], False, "1"),
    }
    monkeypatch.setattr(board_completion, "evidence", lambda project, sid: sessions.get(sid))
    policy = {"requirement": "merged", "readOnly": True}
    assert board_completion.main([str(repo), json.dumps(policy), *sessions]) == 0
    assert [json.loads(line) for line in capsys.readouterr().out.splitlines()] == [
        {"qa": "Read-only session"},
        {"unknown": ""},
        {"merged": "Merged into main"},
        {"missing": ""},
    ]
    assert board_completion.check(repo, "qa", policy | {"readOnly": False}) is None
    for sid in sessions:
        assert board_completion.check(repo, sid, policy | {"requirement": "manual"}) is None


def test_quiet_merge_requires_session_branch_and_baseline(repo, tmp_path, monkeypatch):
    tree = tmp_path / "pcode-deadbeef"
    git(repo, "worktree", "add", "-b", tree.name, str(tree))
    commit(tree, "edited")
    git(repo, "branch", "before")
    git(repo, "merge", "--no-ff", "--no-edit", tree.name)
    sha = git(repo, "rev-parse", "--short", "HEAD")
    session = Evidence(tree, [], ["edited", "scratch"], False, "turn", True, (sha,), ("scratch",))
    monkeypatch.setattr(board_completion, "evidence", lambda project, sid: session)
    policy = {"requirement": "merged"}
    assert board_completion.check(repo, "deadbeef", policy) is None
    git(repo, "worktree", "remove", str(tree))
    assert board_completion.check(repo, "deadbeef", policy) == "Merged into main"
    assert board_completion.check(repo, "abcdef01", policy) is None
    assert board_completion.check(repo, "deadbeef", policy | {"baseline": "before"}) is None
    assert board_completion.check(repo, "deadbeef", {"requirement": "pr"}) is None


def test_quiet_fast_forwards_need_baseline_reflog_and_range_coverage(repo, tmp_path, monkeypatch):
    tree = tmp_path / "pcode-deadbeef"
    start = git(repo, "rev-parse", "HEAD")
    git(repo, "worktree", "add", "-b", tree.name, str(tree))
    commit(tree, "first")
    git(repo, "merge", "--no-edit", tree.name)
    middle = git(repo, "rev-parse", "HEAD")
    commit(tree, "second")
    commit(tree, "third")
    git(repo, "merge", "--no-edit", tree.name)
    sha = git(repo, "rev-parse", "--short", "HEAD")
    git(repo, "branch", "copy")
    git(repo, "worktree", "remove", str(tree))
    git(repo, "branch", "-d", tree.name)
    commit(repo, "later")
    policy = {"requirement": "merged"}

    def check(sid="deadbeef", anchor=start, paths=("first", "second", "third"), **extra):
        session = Evidence(tree, [], list(paths), False, "turn", True, (sha,), start_commit=anchor)
        monkeypatch.setattr(board_completion, "evidence", lambda project, session_id: session)
        return board_completion.check(repo, sid, policy | extra)

    assert check() == "Merged into main"
    assert check("abcdef01") is None
    assert check(anchor=None) is None
    assert check(anchor=middle) is None
    assert check(paths=("later",)) is None
    assert check(paths=("README",)) is None
    assert check(baseline="copy") is None
    assert check(requirement="committed") is None
    assert check(requirePush=True) is None
    assert check(requireCI=True) is None
    git(repo, "reflog", "expire", "--expire=now", "refs/heads/main")
    assert check() is None


def test_fast_forward_does_not_claim_intervening_mainline_work(repo, tmp_path, monkeypatch):
    tree = tmp_path / "pcode-deadbeef"
    start = git(repo, "rev-parse", "HEAD")
    commit(repo, "other")
    git(repo, "worktree", "add", "-b", tree.name, str(tree))
    commit(tree, "edited")
    git(repo, "merge", "--no-edit", tree.name)
    sha = git(repo, "rev-parse", "--short", "HEAD")
    git(repo, "worktree", "remove", str(tree))
    session = Evidence(
        tree, [], ["other", "edited"], False, "turn", True, (sha,), start_commit=start
    )
    monkeypatch.setattr(board_completion, "evidence", lambda project, sid: session)
    assert board_completion.check(repo, "deadbeef", {"requirement": "merged"}) is None
    git(repo, "reflog", "delete", "main@{1}")
    assert board_completion.check(repo, "deadbeef", {"requirement": "merged"}) is None


def test_newer_worktree_commit_prevents_early_completion(repo, tmp_path, monkeypatch):
    tree = tmp_path / "topic"
    git(repo, "worktree", "add", "-b", "topic", str(tree))
    commit(tree, "first")
    sha = git(tree, "rev-parse", "HEAD")
    git(repo, "merge", "--ff-only", "topic")
    commit(tree, "later")
    session = Evidence(tree, [sha], ["first"], False, "turn")
    monkeypatch.setattr(board_completion, "evidence", lambda project, sid: session)
    assert board_completion.check(repo, "session", {"requirement": "merged"}) is None
