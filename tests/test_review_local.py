from dataclasses import replace
from pathlib import Path

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import worktree
from pcode.board_evidence import Evidence
from pcode.board_git import _Blocked, _Checks
from pcode.review_local import LocalDelivery, resolve_change
from pcode.task_worktrees import TaskWorktrees


def head(path):
    return git(path, "rev-parse", "HEAD")


@pytest.fixture
def session(repo):
    tree = worktree.create(repo, "topic")
    commit(tree.path, "edited")
    return Evidence(tree.path, [head(tree.path)[:10]], ["edited"], False, "turn")


def resolve(repo, session, **policy):
    return resolve_change(_Checks(repo), "deadbeef", session, policy)


@pytest.mark.parametrize("diverged", [False, True])
def test_merge_only_exact_reviewed_change_and_keep_source(repo, session, diverged):
    git(repo, "branch", "-m", "stable")
    original = head(repo)
    if diverged:
        commit(repo, "concurrent")
    change = resolve(repo, session, baseline="stable")
    assert change.diff_base == original
    assert git(repo, "diff", "--name-only", change.diff_base, change.head) == "edited"
    delivery = LocalDelivery()
    review = delivery.inspect(_Checks(repo), change, {})
    assert review.status == "review" and review.can_merge and review.source == "local"
    assert head(repo) == change.base_oid
    delivery.merge(_Checks(repo), change, review, {}, lambda: None)
    assert head(session.workspace) == change.head
    assert (repo / "edited").exists()
    if diverged:
        assert git(repo, "show", "-s", "--format=%P") == f"{change.base_oid} {change.head}"
        assert (repo / "concurrent").exists()
    else:
        assert head(repo) == change.head
    landed = resolve(repo, session, baseline="stable")
    assert delivery.inspect(_Checks(repo), landed, {}).status == "done"
    assert delivery.inspect(_Checks(repo), landed, {"requirePush": True}).status == "blocked"


@pytest.mark.parametrize("mutation", ["head", "base", "branch", "target", "dirty", "owner", "task"])
def test_refuse_changed_review(repo, session, mutation):
    delivery = LocalDelivery()
    change = resolve(repo, session)
    review = delivery.inspect(_Checks(repo), change, {})
    assert review.can_merge
    tree = session.workspace
    match mutation:
        case "head":
            commit(tree, "later")
        case "base":
            commit(repo, "later")
        case "branch":
            git(tree, "switch", "-c", "other")
        case "target":
            git(repo, "switch", "-c", "other")
        case "dirty":
            (repo / "scratch").write_text("mine")
        case "owner":
            worktree.claim(worktree.describe(tree), "someone-else")
        case "task":
            TaskWorktrees(tree).create()
    before = head(repo), git(repo, "status", "--porcelain")
    with pytest.raises(_Blocked):
        delivery.merge(_Checks(repo), change, review, {}, lambda: None)
    assert (head(repo), git(repo, "status", "--porcelain")) == before
    assert not (repo / "edited").exists()


def test_conflict_never_touches_either_checkout(repo, session):
    commit(repo, "edited", "other\n")
    change = resolve(repo, session)
    delivery = LocalDelivery()
    review = delivery.inspect(_Checks(repo), change, {})
    with pytest.raises(_Blocked, match="conflicts"):
        delivery.merge(_Checks(repo), change, review, {}, lambda: None)
    assert head(repo) == change.base_oid and head(session.workspace) == change.head
    for path in (repo, session.workspace):
        assert not git(path, "status", "--porcelain")
        gitdir = Path(git(path, "rev-parse", "--absolute-git-dir"))
        assert not (gitdir / "MERGE_HEAD").exists()


def test_no_extra_commits_even_when_tip_has_a_receipt(repo, session):
    commit(session.workspace, "extra")
    with pytest.raises(_Blocked, match="HEAD"):
        resolve(repo, session)
    commit(session.workspace, "another")
    session.commits.append(head(session.workspace))
    with pytest.raises(_Blocked, match="outside this session"):
        resolve(repo, session)
    commit(repo, "unrelated")
    session.commits.insert(0, head(repo))
    with pytest.raises(_Blocked, match="not all included"):
        resolve(repo, session)


def test_shared_checkout_never_includes_unrelated_work(repo):
    before = head(repo)
    commit(repo, "edited")
    session = Evidence(repo, [head(repo)], ["edited"], False, "turn")
    commit(repo, "unrelated")
    (repo / "scratch").write_text("mine")
    change = resolve(repo, session)
    assert change.head == session.commits[0] and change.diff_base == before
    assert LocalDelivery().inspect(_Checks(repo), change, {}).status == "done"
    (repo / "edited").write_text("dirty")
    with pytest.raises(_Blocked, match="Uncommitted"):
        resolve(repo, session)


def test_shared_outstanding_change_is_reviewable_but_not_mergeable(repo):
    git(repo, "switch", "-c", "feature")
    commit(repo, "edited")
    session = Evidence(repo, [head(repo)], ["edited"], False, "turn")
    change = resolve(repo, session)
    assert change.branch == "feature" and change.head == head(repo)
    review = LocalDelivery().inspect(_Checks(repo), change, {})
    assert review.status == "blocked" and not review.can_merge


def test_required_push_checks_live_origin_without_pushing(repo, session, tmp_path):
    remote = tmp_path / "remote.git"
    git(repo, "init", "--bare", str(remote))
    git(repo, "remote", "add", "origin", str(remote))
    git(repo, "push", "origin", "main")
    policy = {"requirePush": True}
    change = resolve(repo, session)
    delivery = LocalDelivery()
    review = delivery.inspect(_Checks(repo), change, policy)
    delivery.merge(_Checks(repo), change, review, policy, lambda: None)
    landed = resolve(repo, session)
    git(repo, "update-ref", "refs/remotes/origin/main", change.head)
    assert git(remote, "rev-parse", "main") == change.base_oid
    assert delivery.inspect(_Checks(repo), landed, policy).status == "blocked"
    git(repo, "push", "origin", "main")
    assert delivery.inspect(_Checks(repo), landed, policy).status == "done"


def test_removed_worktree_verifies_but_cannot_merge(repo, session):
    git(repo, "worktree", "remove", str(session.workspace))
    change = resolve(repo, session)
    assert change.head == git(repo, "rev-parse", "topic")
    review = LocalDelivery().inspect(_Checks(repo), change, {})
    assert review.status == "blocked" and not review.can_merge
    git(repo, "merge", "--ff-only", change.head)
    assert LocalDelivery().inspect(_Checks(repo), resolve(repo, session), {}).status == "done"


def test_ci_gate_uses_session_then_merged_tip(repo, session, monkeypatch):
    commit(repo, "concurrent")
    change = resolve(repo, session)
    delivery = LocalDelivery()
    policy = {"requireCI": True}
    checks = _Checks(repo)
    run = {"headSha": change.head, "status": "queued", "conclusion": ""}

    def gh(*args):
        assert args[:4] == ("run", "list", "--repo", "github.com/example/repo")
        return [run.copy()]

    monkeypatch.setattr(checks, "gh", gh)
    git(repo, "remote", "add", "upstream", "git@github.com:upstream/repo.git")
    assert delivery.inspect(checks, change, policy).status == "blocked"
    git(repo, "remote", "add", "origin", "git@github.com:example/repo.git")
    assert delivery.inspect(checks, change, policy).status == "waiting"
    run.update(status="completed", conclusion="failure")
    blocked = delivery.inspect(checks, change, policy)
    assert blocked.status == "blocked" and not blocked.can_merge
    run.update(conclusion="success")
    reviewed = delivery.inspect(checks, change, policy)
    run.update(conclusion="failure")
    with pytest.raises(_Blocked, match="CI not verified"):
        delivery.merge(checks, change, reviewed, policy, lambda: None)
    assert head(repo) == change.base_oid
    run.update(conclusion="success")
    delivery.merge(checks, change, reviewed, policy, lambda: None)
    landed = resolve(repo, session)
    assert delivery.inspect(checks, landed, policy).status == "blocked"
    run.update(headSha=head(repo))
    assert delivery.inspect(checks, landed, policy).status == "done"


def test_dedicated_worktree_requires_matching_paths_and_session(repo, session):
    with pytest.raises(_Blocked, match="do not cover"):
        resolve(repo, replace(session, paths=["wrong"]))
    git(session.workspace, "branch", "-m", "pcode-aaaaaaaa")
    result = LocalDelivery().inspect(_Checks(repo), resolve(repo, session), {})
    assert result.status == "blocked" and "another session" in result.reason


def test_worker_integration_expands_only_its_recorded_range(repo):
    base = head(repo)
    commit(repo, "one")
    commit(repo, "two")
    tip = head(repo)
    checks = _Checks(repo)
    found = checks.integrated(((base, tip),))
    assert found == git(repo, "rev-list", "--reverse", f"{base}..{tip}").splitlines()
    assert checks.integrated(((tip, base),)) == []  # Rewritten or reversed: no proof.
    assert checks.integrated((("x" * 40, tip),)) == []


def test_uncommitted_edit_in_a_sibling_worktree_blocks_delivery(repo):
    tree = worktree.create(repo, "sibling").path
    commit(tree, "x.py")
    checks = _Checks(repo)
    checks.clean_others(((str(tree), ("x.py",)),))
    (tree / "x.py").write_text("again\n")
    with pytest.raises(_Blocked, match="Uncommitted changes remain in sibling"):
        checks.clean_others(((str(tree), ("x.py",)),))
    checks.clean_others(((str(tree / "removed"), ("x.py",)),))


@pytest.fixture
def behind(repo, tmp_path):
    """A session worktree started from an origin that the local baseline is behind."""
    origin = tmp_path / "origin.git"
    git(tmp_path, "clone", "-q", "--bare", str(repo), str(origin))
    git(repo, "remote", "add", "origin", str(origin))
    git(repo, "checkout", "-q", "-b", "theirs")
    commit(repo, "theirs")
    git(repo, "push", "-q", "origin", "theirs:main")
    git(repo, "checkout", "-q", "main")
    tree = worktree.create(repo, "topic")
    assert (tree.path / "theirs").exists()
    return tree


def started(tree, start, *names):
    commits = []
    for name in names:
        commit(tree.path, name)
        commits.append(head(tree.path))
    return Evidence(tree.path, commits, list(names), False, "turn", start_commit=start)


def test_what_the_session_started_from_is_not_its_work(repo, behind):
    change = resolve(repo, started(behind, head(behind.path), "edited"))
    assert git(repo, "diff", "--name-only", change.diff_base, change.head) == "edited"
    delivery = LocalDelivery()
    review = delivery.inspect(_Checks(repo), change, {})
    assert review.can_merge
    delivery.merge(_Checks(repo), change, review, {}, lambda: None)
    assert head(repo) == change.head


def test_work_pushed_to_the_remote_baseline_still_shows_in_review(repo, behind):
    session = started(behind, head(behind.path), "one", "two")
    git(behind.path, "push", "-q", "origin", "HEAD~1:main")
    change = resolve(repo, session)
    assert git(repo, "diff", "--name-only", change.diff_base, change.head) == "one\ntwo"


def test_pushing_a_commit_does_not_make_it_reviewed(repo, behind):
    start = head(behind.path)
    commit(behind.path, "sneaky")
    git(behind.path, "push", "-q", "origin", "HEAD:main")
    with pytest.raises(_Blocked, match="outside this session"):
        resolve(repo, started(behind, start, "mine"))


def test_a_start_only_a_similarly_named_branch_has_is_not_landed(repo, behind):
    git(repo, "branch", "release", "main")
    git(behind.path, "push", "-q", "origin", "HEAD:release/1.0")
    with pytest.raises(_Blocked, match="outside this session"):
        resolve(repo, started(behind, head(behind.path), "mine"), baseline="release")
