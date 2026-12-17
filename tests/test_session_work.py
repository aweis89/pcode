"""Exercise the same probe → review → finish boundary used by the native app."""

import json
from dataclasses import replace

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import review, worktree
from pcode.board_evidence import Evidence
from pcode.board_git import _Blocked, _Checks
from pcode.review_types import Work

AUTO = {"requirement": "merged", "readOnly": True}
LOCAL = AUTO | {"review": "local"}


@pytest.fixture
def sessions(repo, monkeypatch):
    tree = worktree.create(repo, "topic").path
    commit(tree, "change")
    result = {
        "session": Evidence(tree, [git(tree, "rev-parse", "HEAD")], ["change"], False, "first"),
        "read": Evidence(repo, [], [], True, "first"),
        "edit": Evidence(repo, [], ["unfinished"], False, "first"),
    }
    monkeypatch.setattr(review, "evidence", lambda project, sid: result.get(sid))
    return result


def test_native_batch_separates_delivery_from_attention(repo, sessions, capsys):
    assert review.main([str(repo), json.dumps(AUTO), "probe", *sessions, "unknown"]) == 0
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert [(item["sessionID"], item["status"]) for item in rows] == [
        ("session", "review"),
        ("read", "done"),
        ("edit", "blocked"),
        ("unknown", "manual"),
    ]
    assert rows[0]["head"] == sessions["session"].commits[0]
    assert not (repo / "change").exists()  # Probes never merge.
    for policy in (AUTO | {"readOnly": False}, {"requirement": "manual"}):
        assert review.perform(repo, policy, "probe", "read")["status"] == "manual"
    committed = {"requirement": "committed"}
    assert review.perform(repo, committed, "probe", "session")["status"] == "done"
    held = committed | {"overrides": {"session": "local"}}
    assert review.perform(repo, held, "probe", "session")["status"] == "review"


def test_one_click_merge_and_later_acknowledgement_are_distinct(repo, sessions):
    card = review.perform(repo, LOCAL, "probe", "session")
    assert card["canMerge"] and not card["canAccept"]
    detail = review.perform(repo, LOCAL, "detail", "session", card["revision"])
    assert "+x" in detail["patch"] and not detail["truncated"]
    delivered = review.perform(repo, LOCAL, "finish", "session", card["revision"])
    assert delivered["status"] == "done" and not delivered["canMerge"]
    assert git(repo, "rev-parse", "HEAD") == card["head"]
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "done"
    # An explicit hold set *after* an external merge must never attempt a second merge.
    landed = review.perform(repo, LOCAL, "probe", "session")
    assert landed["canAccept"] and not landed["canMerge"]
    assert review.perform(repo, LOCAL, "finish", "session", landed["revision"])["status"] == "done"
    with pytest.raises(_Blocked, match="changed"):
        review.perform(repo, LOCAL, "finish", "session", card["revision"])


def test_rebase_checkpoint_fallback_and_stale_turn_policy_guard(repo, sessions):
    old = review.perform(repo, LOCAL, "probe", "session")
    session = sessions["session"]
    sessions["session"] = replace(session, revision="second")
    with pytest.raises(_Blocked, match="changed"):
        review.perform(repo, LOCAL, "finish", "session", old["revision"])
    commit(session.workspace, "second")
    sessions["session"] = replace(
        session, commits=[old["head"], git(session.workspace, "rev-parse", "HEAD")]
    )
    latest = review.perform(repo, LOCAL, "probe", "session")
    delta = review.perform(repo, LOCAL, "detail", "session", latest["revision"], old["head"])
    assert (
        delta["since"] == old["head"]
        and "a/second" in delta["patch"]
        and "a/change" not in delta["patch"]
    )
    full = review.perform(repo, LOCAL, "detail", "session", latest["revision"], "e" * 40)
    assert not full["since"] and "a/change" in full["patch"]
    with pytest.raises(_Blocked, match="changed"):
        review.perform(repo, AUTO, "finish", "session", latest["revision"])
    assert not (repo / "change").exists()


def test_unverified_post_merge_does_not_complete(repo, sessions):
    policy = LOCAL | {"requirePush": True}
    card = review.perform(repo, policy, "probe", "session")
    result = review.perform(repo, policy, "finish", "session", card["revision"])
    assert result["status"] == "blocked" and "Push" in result["reason"]
    assert not result["canMerge"]


def test_pr_flow_cannot_fall_through_to_a_local_merge(repo, sessions, monkeypatch):
    policy = AUTO | {"review": "pullRequest"}
    missing = review.perform(repo, policy, "probe", "session")
    assert missing["status"] == "blocked" and not missing["canMerge"]
    calls = []

    class Provider:
        def inspect(self, checks, change, policy):
            if calls:
                return Work("done", "Merged #12", "pullRequest", number=12)
            return Work("review", "Ready", "pullRequest", can_merge=True, number=12)

        def merge(self, checks, change, reviewed):
            calls.append((change.head, reviewed.number))

    monkeypatch.setattr(review, "GitHubDelivery", Provider)
    card = review.perform(repo, policy, "probe", "session")
    assert card["source"] == "pullRequest" and card["canMerge"]
    result = review.perform(repo, policy, "finish", "session", card["revision"])
    assert result["status"] == "done" and calls == [(card["head"], 12)]
    assert not (repo / "change").exists()


def test_inflight_ci_not_an_inbox_request(repo, sessions, monkeypatch):
    run = {"status": "in_progress", "headSha": sessions["session"].commits[0]}
    monkeypatch.setattr(_Checks, "gh", lambda *args: [run])
    policy = LOCAL | {"requireCI": True}
    assert review.perform(repo, policy, "probe", "session")["status"] == "waiting"
    run.update(status="completed", conclusion="failure")
    assert review.perform(repo, policy, "probe", "session")["status"] == "blocked"
    run["conclusion"] = "success"
    assert review.perform(repo, policy, "probe", "session")["canMerge"]
