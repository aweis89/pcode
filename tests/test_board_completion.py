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
