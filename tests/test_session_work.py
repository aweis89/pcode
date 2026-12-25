"""Exercise the same probe → review → finish boundary used by the native app."""

import json
import subprocess
from dataclasses import replace

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import review, review_local, worktree
from pcode.board_evidence import Evidence
from pcode.board_git import _Blocked, _Checks
from pcode.review_types import Work
from pcode.tasks import TaskStore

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
    root = repo.parent / "session-state"
    monkeypatch.setenv("PCODE_SESSION_DIR", str(root))
    for sid in result:
        (root / sid).mkdir(parents=True)
    monkeypatch.setattr(review, "evidence", lambda project, sid, *checkpoint: result.get(sid))
    return result


def test_native_batch_separates_delivery_from_attention(repo, sessions, capsys):
    assert review.main([str(repo), json.dumps(AUTO), "probe", *sessions, "unknown"]) == 0
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert [(item["sessionID"], item["status"]) for item in rows] == [
        ("session", "review"),
        ("read", "done"),
        ("edit", "unverified"),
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


def test_missing_receipt_is_not_a_blocker_unless_dirty_or_review_required(repo, sessions):
    row = review.perform(repo, AUTO, "probe", "edit")
    assert row["status"] == "unverified" and not row["canMerge"] and not row["canAccept"]
    with pytest.raises(_Blocked, match="not ready"):
        review.perform(repo, AUTO, "finish", "edit", row["revision"])
    assert review.perform(repo, LOCAL, "probe", "edit")["status"] == "blocked"
    (repo / "unfinished").write_text("new")
    assert review.perform(repo, AUTO, "probe", "edit")["status"] == "blocked"


@pytest.mark.parametrize("requirement", ["merged", "committed", "pushed"])
def test_incomplete_receipts_do_not_claim_unrelated_edits(repo, sessions, requirement):
    policy = AUTO | {"requirement": requirement}
    git(repo, "merge", "--ff-only", "topic")
    # A shell-only file is covered by the first commit. The later edit landed
    # too, but the session didn't capture that commit's ID.
    commit(repo, "later")
    sessions["session"] = replace(
        sessions["session"], workspace=repo, paths=["later"], unscoped=True
    )
    (repo / "unrelated").touch()
    row = review.perform(repo, policy, "probe", "session")
    assert row["status"] == "unverified" and "later" in row["reason"]
    assert not row["canMerge"] and not row["canAccept"]
    assert review.perform(repo, LOCAL, "probe", "session")["status"] == "blocked"

    for path in ("later", "change"):
        (repo / path).write_text("pending")
        assert review.perform(repo, policy, "probe", "session")["status"] == "blocked"
        git(repo, "restore", path)


@pytest.mark.parametrize("unscoped", [True, False])
def test_dirt_in_a_checkout_the_session_never_edited_is_not_a_warning(repo, sessions, unscoped):
    # All its edits were in another worktree, so it has a commit but no paths here.
    git(repo, "merge", "--ff-only", "topic")
    sessions["session"] = replace(sessions["session"], workspace=repo, paths=[], unscoped=unscoped)
    (repo / "unrelated").touch()
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and "tied to this session" in row["reason"]
    assert not row["canMerge"] and not row["canAccept"]
    assert review.perform(repo, LOCAL, "probe", "session")["status"] == "blocked"
    # A file its commit touched is still its own unfinished work.
    (repo / "change").write_text("pending")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "blocked"


def test_unattributed_tip_is_unverified_unless_review_is_required(repo, sessions):
    sessions["session"] = replace(sessions["session"], commits=[])
    card = review.perform(repo, AUTO, "probe", "session")
    assert card["status"] == "unverified" and "attributed" in card["reason"]
    assert not card["canMerge"] and not card["canAccept"]
    assert review.perform(repo, LOCAL, "probe", "session")["status"] == "blocked"
    git(repo, "merge", "--ff-only", "topic")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "unverified"


def test_exact_rewrite_counts_for_delivery_but_not_merge_authority(repo, sessions, monkeypatch):
    session = sessions["session"]
    commit(repo, "concurrent")
    git(repo, "cherry-pick", session.commits[0])
    landed = git(repo, "rev-parse", "HEAD")
    assert landed != session.commits[0]
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "done" and not row["canMerge"] and not row["canAccept"]
    git(session.workspace, "switch", "--detach", "main")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "done"
    push = review.perform(repo, AUTO | {"requirePush": True}, "probe", "session")
    assert push["status"] == "blocked" and not push["canMerge"]

    def pending(*args):
        raise review._Pending("CI running")

    monkeypatch.setattr(_Checks, "ci", pending)
    ci = review.perform(repo, AUTO | {"requireCI": True}, "probe", "session")
    assert ci["status"] == "waiting" and not ci["canMerge"]


def test_already_landed_tip_does_not_prove_other_receipts(repo, sessions):
    session = sessions["session"]
    commit(repo, "change", " x\n")  # Whitespace-only difference from the original patch.
    git(session.workspace, "switch", "--detach", "main")
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]
    assert review.perform(repo, LOCAL, "probe", "session")["status"] == "blocked"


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


@pytest.mark.parametrize("gate", [{"requirePush": True}, {"requirement": "pushed"}])
def test_unverified_post_merge_does_not_complete(repo, sessions, gate):
    policy = LOCAL | gate
    card = review.perform(repo, policy, "probe", "session")
    result = review.perform(repo, policy, "finish", "session", card["revision"])
    assert result["status"] == "blocked" and "Push" in result["reason"]
    assert result["deliveryID"] == card["deliveryID"]
    assert not result["canMerge"]


@pytest.mark.parametrize(
    "gate", [{"requirePush": True}, {"requirement": "pushed"}, {"requireCI": True}]
)
def test_local_receipt_cannot_transfer_to_another_origin(repo, sessions, monkeypatch, gate):
    policy = LOCAL | gate
    first = "https://github.com/example/first.git"
    second = "https://github.com/example/second.git"
    git(repo, "remote", "add", "origin", first)

    def check(checks, *args):
        if (repo / "change").exists() and git(repo, "remote", "get-url", "origin") == first:
            raise _Blocked("Not delivered")

    monkeypatch.setattr(_Checks, "pushed", check)
    monkeypatch.setattr(_Checks, "ci", check)
    card = review.perform(repo, policy, "probe", "session")
    assert first not in json.dumps(card)
    git(repo, "remote", "set-url", "origin", second)
    with pytest.raises(_Blocked, match="changed"):
        review.perform(repo, policy, "finish", "session", card["revision"])
    git(repo, "remote", "set-url", "origin", first)
    pending = review.perform(repo, policy, "finish", "session", card["revision"])
    assert pending["status"] == "blocked" and pending["deliveryID"] == card["deliveryID"]
    git(repo, "remote", "set-url", "origin", second)
    other = review.perform(repo, policy, "probe", "session")
    assert other["canAccept"] and other["deliveryID"] != pending["deliveryID"]


@pytest.mark.parametrize("target", ["committed", "pushed", "merged"])
def test_automatic_completion_rejects_origin_switch_after_push_check(
    repo, sessions, tmp_path, monkeypatch, target
):
    policy = AUTO | {"requirement": target, "requirePush": target != "pushed"}
    first, second = tmp_path / "first.git", tmp_path / "second.git"
    for path in first, second:
        git(repo, "init", "--bare", str(path))
    git(repo, "merge", "--ff-only", "topic")
    git(repo, "remote", "add", "origin", str(first))
    git(repo, "push", "origin", "main")
    pushed = _Checks.pushed

    def race(checks, commits, branch):
        pushed(checks, commits, branch)
        git(repo, "remote", "set-url", "origin", str(second))

    monkeypatch.setattr(_Checks, "pushed", race)
    result = review.perform(repo, policy, "probe", "session")
    assert result["status"] == "blocked" and "Origin changed" in result["reason"]
    assert not result.get("deliveryID")


def test_local_origin_revalidated_after_merge_preparation(repo, sessions, monkeypatch):
    policy = LOCAL | {"requirePush": True}
    card = review.perform(repo, policy, "probe", "session")

    def race(checks, change):
        git(repo, "remote", "add", "origin", "other")
        return change.head

    monkeypatch.setattr(review_local, "_target", race)
    with pytest.raises(_Blocked, match="Origin changed"):
        review.perform(repo, policy, "finish", "session", card["revision"])
    assert git(repo, "rev-parse", "HEAD") == card["baseOID"]


def test_origin_switch_during_post_merge_gate_cannot_authorize_delivery(
    repo, sessions, monkeypatch
):
    policy = LOCAL | {"requirePush": True}
    card = review.perform(repo, policy, "probe", "session")

    def race(*args):
        git(repo, "remote", "add", "origin", "other")

    monkeypatch.setattr(_Checks, "pushed", race)
    with pytest.raises(_Blocked, match="Merge submitted"):
        review.perform(repo, policy, "finish", "session", card["revision"])
    assert git(repo, "rev-parse", "HEAD") == card["head"]


@pytest.mark.parametrize("status", ["done", "waiting", "blocked", "missing"])
def test_automatic_pr_merge_rechecks_pr_even_when_baseline_advances(
    repo, sessions, monkeypatch, status
):
    policy = AUTO | {"requireCI": True}
    monkeypatch.setattr(review, "github_project", lambda checks: True)
    monkeypatch.setattr(_Checks, "ci", lambda *args: None)
    writes = []

    class Provider:
        def inspect(self, checks, change, policy):
            assert policy["requireCI"]
            if not writes:
                return Work("review", "Ready", "pullRequest", can_merge=True, number=12)
            assert change.base_oid == change.head
            if status == "missing":
                raise review.NoPullRequest()
            return Work(status, "PR result", "pullRequest", number=12)

        def merge(self, checks, change, reviewed, policy, validate):
            validate()
            writes.append(change.head)
            git(repo, "merge", "--ff-only", change.head)

    monkeypatch.setattr(review, "GitHubDelivery", Provider)
    card = review.perform(repo, policy, "probe", "session")
    if status == "missing":
        with pytest.raises(_Blocked, match="Merge submitted"):
            review.perform(repo, policy, "finish", "session", card["revision"])
    else:
        result = review.perform(repo, policy, "finish", "session", card["revision"])
        assert result["source"] == "pullRequest" and result["status"] == status
        assert result["deliveryID"] == card["deliveryID"] and not result["canMerge"]
    assert writes == [card["head"]]


def test_automatic_local_fallback_keeps_post_merge_push_gate(repo, sessions, monkeypatch):
    policy = AUTO | {"requirePush": True}
    monkeypatch.setattr(review, "github_project", lambda checks: True)

    def missing(self, checks, change, policy):
        assert change.base_oid != change.head  # No rerouting after the local merge.
        raise review.NoPullRequest()

    monkeypatch.setattr(review.GitHubDelivery, "inspect", missing)
    card = review.perform(repo, policy, "probe", "session")
    result = review.perform(repo, policy, "finish", "session", card["revision"])
    assert result["source"] == "local" and result["status"] == "blocked"
    assert result["deliveryID"] == card["deliveryID"] and not result["canMerge"]


def test_pr_flow_cannot_fall_through_to_a_local_merge(repo, sessions, monkeypatch, capsys):
    policy = AUTO | {"review": "pullRequest"}
    missing = review.perform(repo, policy, "probe", "session")
    assert missing["status"] == "blocked" and not missing["canMerge"]
    calls = []
    account = "reviewer"

    class Provider:
        def inspect(self, checks, change, policy):
            if calls:
                return Work("done", "Merged #12", "pullRequest", number=12, viewer=account)
            return Work("review", "Ready", "pullRequest", can_merge=True, number=12, viewer=account)

        def merge(self, checks, change, reviewed, policy, validate):
            validate()
            calls.append((change.head, reviewed.number))

    monkeypatch.setattr(review, "GitHubDelivery", Provider)
    card = review.perform(repo, policy, "probe", "session")
    assert card["source"] == "pullRequest" and card["canMerge"] and card["viewer"] == account
    account = "someone-else"
    command = [str(repo), json.dumps(policy), "finish", "session", card["revision"]]
    assert review.main([*command, card["viewer"]]) == 0
    assert "GitHub account changed to @someone-else" in json.loads(capsys.readouterr().out)["error"]
    # Omitting or substituting the viewer hint must not defeat the revision guard.
    for viewer in ("", account):
        with pytest.raises(_Blocked, match="work changed"):
            review.perform(repo, policy, "finish", "session", card["revision"], viewer=viewer)
    assert not calls
    account = "reviewer"
    assert review.main([*command, card["viewer"]]) == 0
    result = json.loads(capsys.readouterr().out)
    assert result["status"] == "done" and calls == [(card["head"], 12)]
    assert not (repo / "change").exists()


@pytest.fixture
def policy_file(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    directory = TaskStore(repo).directory
    directory.mkdir(parents=True)
    path = directory / ".review-policy.json"
    path.write_text(json.dumps(AUTO | {"overrides": {"session": "local"}}))
    return path


def test_old_client_cannot_finish_after_persisted_policy_change(repo, sessions, policy_file):
    card = review.perform(repo, LOCAL, "probe", "session")
    policy_file.write_text(json.dumps(LOCAL | {"requireCI": True}))
    with pytest.raises(_Blocked, match="policy changed"):
        review.perform(repo, LOCAL, "finish", "session", card["revision"])
    assert not (repo / "change").exists()


@pytest.mark.parametrize("mutation", ["turn", "unsettled", "override", "removed", "corrupt"])
def test_revalidate_inside_local_locks(repo, sessions, policy_file, monkeypatch, mutation):
    card = review.perform(repo, LOCAL, "probe", "session")
    original = review_local._target

    def race(checks, change):
        target = original(checks, change)
        if mutation == "turn":
            sessions["session"] = replace(sessions["session"], revision="next")
        elif mutation == "unsettled":
            sessions.pop("session")
        elif mutation == "override":
            policy_file.write_text(json.dumps(LOCAL | {"overrides": {"session": "pullRequest"}}))
        elif mutation == "removed":
            policy_file.unlink()
        else:
            policy_file.write_text("{")
        return target

    monkeypatch.setattr(review_local, "_target", race)
    with pytest.raises(_Blocked, match="Session changed|policy"):
        review.perform(repo, LOCAL, "finish", "session", card["revision"])
    assert git(repo, "rev-parse", "HEAD") == card["baseOID"]


def test_interleaved_landed_receipts_cannot_offer_empty_review(repo, sessions):
    commit(repo, "first")
    first = git(repo, "rev-parse", "HEAD")
    commit(repo, "unrelated")
    commit(repo, "last")
    last = git(repo, "rev-parse", "HEAD")
    sessions["session"] = Evidence(repo, [first, last], ["first", "last"], False, "turn")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "done"
    card = review.perform(repo, LOCAL, "probe", "session")
    assert card["status"] == "blocked" and not card["canAccept"]
    assert "diff" in card["reason"]
    with pytest.raises(_Blocked):
        review.perform(repo, LOCAL, "finish", "session", card["revision"])


def test_completed_review_receipt_after_baseline_moves(repo, sessions):
    card = review.perform(repo, LOCAL, "probe", "session")
    done = review.perform(repo, LOCAL, "finish", "session", card["revision"])
    commit(repo, "later")
    detail = review.perform(repo, LOCAL, "receipt", "session", done["head"])
    assert "a/change" in detail["patch"] and "a/later" not in detail["patch"]
    with pytest.raises(_Blocked, match="changed"):
        review.perform(repo, LOCAL, "receipt", "session", git(repo, "rev-parse", "HEAD"))


@pytest.mark.parametrize("kind", ["binary", "submodule"])
def test_mixed_patch_cannot_hide_unreviewable_changes(repo, sessions, kind):
    session = sessions["session"]
    tree = session.workspace
    if kind == "binary":
        (tree / "blob").write_bytes(b"\0\1\2")
        git(tree, "add", "blob")
    else:
        git(repo, "config", "diff.ignoreSubmodules", "all")
        git(tree, "update-index", "--add", "--cacheinfo", f"160000,{session.commits[0]},module")
        (tree / "module").mkdir()
    git(tree, "commit", "-qm", "extra")
    sessions["session"] = replace(
        session, commits=session.commits + [git(tree, "rev-parse", "HEAD")]
    )
    card = review.perform(repo, LOCAL, "probe", "session")
    assert card["canMerge"]
    for action in ("detail", "finish"):
        with pytest.raises(_Blocked, match=kind):
            review.perform(repo, LOCAL, action, "session", card["revision"])
    assert not (repo / "change").exists()


def test_pending_delivery_identity_does_not_transfer_to_another_turn_or_policy(
    repo, sessions, monkeypatch
):
    monkeypatch.setattr(_Checks, "pushed", lambda *args: None)
    card = review.perform(repo, LOCAL, "probe", "session")
    result = review.perform(repo, LOCAL, "finish", "session", card["revision"])
    assert card["revision"] != result["revision"]
    assert card["deliveryID"] == result["deliveryID"]
    commit(repo, "later")
    verified = review.perform(repo, LOCAL, "probe", "session")
    assert verified["canAccept"] and verified["deliveryID"] == result["deliveryID"]
    changed = review.perform(repo, LOCAL | {"requirePush": True}, "probe", "session")
    assert verified["deliveryID"] != changed["deliveryID"]
    sessions["session"] = replace(sessions["session"], revision="second")
    assert review.perform(repo, LOCAL, "probe", "session")["deliveryID"] != verified["deliveryID"]


def test_accept_requires_full_patch(repo, sessions, monkeypatch):
    git(repo, "merge", "--ff-only", "topic")
    card = review.perform(repo, LOCAL, "probe", "session")
    assert card["canAccept"]
    monkeypatch.setattr(review, "_MAX_PATCH", 1)
    with pytest.raises(_Blocked, match="full change"):
        review.perform(repo, LOCAL, "finish", "session", card["revision"])


def test_inflight_ci_not_an_inbox_request(repo, sessions, monkeypatch):
    git(repo, "remote", "add", "origin", "https://github.com/example/repo.git")
    run = {"status": "in_progress", "headSha": sessions["session"].commits[0]}
    monkeypatch.setattr(_Checks, "gh", lambda *args: [run])
    policy = LOCAL | {"requireCI": True}
    assert review.perform(repo, policy, "probe", "session")["status"] == "waiting"
    run.update(status="completed", conclusion="failure")
    assert review.perform(repo, policy, "probe", "session")["status"] == "blocked"
    run["conclusion"] = "success"
    assert review.perform(repo, policy, "probe", "session")["canMerge"]


def test_delivered_change_stays_done_and_next_edit_starts_a_new_change(repo, sessions):
    git(repo, "merge", "--ff-only", "topic")
    first = review.perform(repo, AUTO, "probe", "session")
    assert first["status"] == "done" and first["changes"] == []
    # A follow-up question after delivery: nothing new to verify or reopen.
    session = sessions["session"]
    sessions["session"] = replace(
        session, commits=[], paths=[], read_only=True, revision="question"
    )
    again = review.perform(repo, AUTO, "probe", "session")
    assert again["status"] == "done" and again["changeID"] == first["changeID"]
    assert not again["canMerge"] and not again["revision"]
    with pytest.raises(_Blocked, match="not ready"):
        review.perform(repo, AUTO, "finish", "session", again["revision"])
    # New work in the same session is a separate change; the first stays delivered.
    commit(session.workspace, "next")
    head = git(session.workspace, "rev-parse", "HEAD")
    sessions["session"] = replace(session, commits=[head], paths=["next"], revision="next")
    second = review.perform(repo, AUTO, "probe", "session")
    assert second["changeID"] != first["changeID"] and second["status"] == "review"
    assert [c["changeID"] for c in second["changes"]] == [first["changeID"]]
    assert second["changes"][0]["status"] == "done" and second["paths"] == ["next"]


def test_follow_up_tool_turns_and_policy_changes_reverify_the_delivered_change(
    repo, sessions, monkeypatch
):
    git(repo, "merge", "--ff-only", "topic")
    first = review.perform(repo, AUTO, "probe", "session")
    assert first["status"] == "done"
    whole = sessions["session"]
    later = {"since": replace(whole, commits=[], paths=[], read_only=False, revision="sh")}

    def scoped(project, sid, since="", start=None):
        if sid != "session":
            return sessions.get(sid)
        return later["since"] if since else replace(whole, revision=later["since"].revision)

    monkeypatch.setattr(review, "evidence", scoped)
    # A shell turn after delivery: verify the same change again, not a stale receipt.
    again = review.perform(repo, AUTO, "probe", "session")
    assert again["status"] == "done" and again["changeID"] == first["changeID"]
    assert again["changes"] == []
    # A stricter policy is checked for real, then remembered once it passes.
    stricter = review.perform(repo, AUTO | {"requirePush": True}, "probe", "session")
    assert stricter["status"] == "blocked" and stricter["changeID"] == first["changeID"]
    later["since"] = replace(later["since"], read_only=True, revision="q")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "done"
    # A rewound baseline: the change is no longer delivered.
    git(repo, "reset", "-q", "--hard", "HEAD~1")
    rewound = review.perform(repo, AUTO, "probe", "session")
    assert rewound["status"] != "done" and rewound["changeID"] == first["changeID"]


def test_a_stale_probe_cannot_rewind_the_delivery_checkpoint(repo, sessions):
    from pcode import deliveries

    row = {"sessionID": "session", "status": "done", "changeID": "a"}
    deliveries.record("session", row, since="", revision="r2", landed="", policy={})
    deliveries.record(
        "session", row | {"changeID": "b"}, since="", revision="r1", landed="", policy={}
    )
    assert [e["revision"] for e in deliveries.load("session")] == ["r2"]
    deliveries.record(
        "session", row | {"changeID": "c"}, since="r2", revision="r3", landed="", policy={}
    )
    assert deliveries.checkpoint(deliveries.load("session"))[0] == "r3"


def test_accepted_change_is_not_sent_back_for_review_when_rechecked(repo, sessions, monkeypatch):
    card = review.perform(repo, LOCAL, "probe", "session")
    merged = review.perform(repo, LOCAL, "finish", "session", card["revision"])
    assert merged["status"] == "done"
    whole = sessions["session"]
    shell = replace(whole, commits=[], paths=[], read_only=False, revision="sh")

    def scoped(project, sid, since="", start=None):
        return shell if since else replace(whole, revision="sh")

    monkeypatch.setattr(review, "evidence", scoped)
    for _ in range(2):  # Rechecked once, then the remembered receipt holds.
        again = review.perform(repo, LOCAL, "probe", "session")
        assert again["status"] == "done" and not again["canAccept"] and not again["canMerge"]
        assert again["changeID"] == merged["changeID"]


NOW = 1_800_000_000


@pytest.fixture
def owned(repo, sessions, monkeypatch):
    """A session whose commits were made by something other than a recorded `git commit`."""
    tree = worktree.create(repo, "own")
    worktree.claim(tree, "session")
    sessions["session"] = Evidence(
        tree.path, [], ["change"], False, "first", turns=((NOW + 0.7, NOW + 60.0),)
    )

    def make(name, when=NOW, text="x\n"):
        monkeypatch.setenv("GIT_COMMITTER_DATE", f"{when} +0000")
        commit(tree.path, name, text)
        return git(tree.path, "rev-parse", "HEAD")

    return tree.path, make


def test_owned_worktree_commits_count_however_they_were_made(repo, owned):
    tree, make = owned
    head = make("change")
    row = review.perform(repo, AUTO, "probe", "session")
    assert (row["status"], row["head"]) == ("review", head)
    git(tree, "commit", "--amend", "-m", "again")  # The first version is no longer the work.
    row = review.perform(repo, AUTO, "probe", "session")
    assert (row["status"], row["head"]) == ("review", git(tree, "rev-parse", "HEAD"))
    done = review.perform(repo, AUTO, "finish", "session", row["revision"])
    assert done["status"] == "done"


@pytest.mark.parametrize("case", ["between turns", "not the owner", "only moved"])
def test_other_commits_in_a_worktree_are_not_claimed(repo, sessions, owned, case):
    tree, make = owned
    if case == "only moved":
        commit(repo, "change")
        git(tree, "merge", "--ff-only", "main")
    else:
        make("change", NOW + 61 if case == "between turns" else NOW)
    if case == "not the owner":
        path = git(tree, "rev-parse", "--path-format=absolute", "--git-path", "pcode-owner")
        with open(path, "w") as file:
            file.write("someone-else\n")
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]


def test_squashed_branches_are_done_even_after_the_baseline_moves(repo, sessions, owned):
    tree, make = owned
    commit(repo, "shared", "".join(f"{n}\n" for n in range(30)))
    git(tree, "merge", "--ff-only", "main")
    make("change")
    make("shared", text="".join(f"{n}\n" for n in range(29)) + "session\n")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "review"
    # Someone else edits the same file before the squash, and rewrites its lines after.
    commit(repo, "shared", "other\n" + "".join(f"{n}\n" for n in range(1, 30)))
    git(repo, "merge", "--squash", "own")
    git(repo, "commit", "-m", "Squashed (#1)")
    commit(repo, "shared", "rewritten\n")
    # A second branch in the same session, squashed on its own.
    git(tree, "switch", "-c", "followup", "main")
    make("more")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "unverified"
    git(repo, "merge", "--squash", "followup")
    git(repo, "commit", "-m", "Squashed (#2)")
    assert review.perform(repo, AUTO, "probe", "session")["status"] == "done"


def test_auto_baseline_is_the_branch_the_worktree_was_made_from(repo, sessions, owned):
    tree, make = owned
    git(repo, "branch", "-m", "dev")
    git(repo, "branch", "main", "dev")
    path = git(tree, "rev-parse", "--path-format=absolute", "--git-path", "pcode-base")
    with open(path, "w") as file:
        file.write("dev\n")
    make("change")
    git(repo, "merge", "--ff-only", "own")
    assert review.perform(repo, AUTO, "probe", "session")["reason"] == "Merged into dev"
    explicit = AUTO | {"baseline": "main"}
    assert review.perform(repo, explicit, "probe", "session")["base"] == "main"
    with open(path, "w") as file:
        file.write("deleted\n")
    assert review.perform(repo, AUTO | {"readOnly": False}, "probe", "session")["base"] == "main"


def status(repo, **policy):
    return review.perform(repo, AUTO | policy, "probe", "session")["status"]


def test_partly_undone_squash_is_not_delivered(repo, owned):
    tree, make = owned
    make("change")
    make("kept")
    git(repo, "merge", "--squash", "own")
    git(repo, "commit", "-m", "Squashed (#1)")
    assert status(repo) == "done"
    git(tree, "rm", "-q", "change")
    git(tree, "commit", "-m", "undo")
    assert status(repo) != "done"


def test_a_merge_driver_cannot_make_work_look_landed(repo, owned):
    tree, make = owned
    commit(repo, ".gitattributes", "change merge=ours\n")
    commit(repo, "change", "base\n")
    git(repo, "config", "merge.ours.driver", "true")
    git(tree, "merge", "--ff-only", "main")
    make("change", text="session\n")
    commit(repo, "change", "unrelated\n")
    assert status(repo) != "done"


@pytest.mark.parametrize("copy", ["rebase", "cherry-pick"])
def test_copies_of_foreign_commits_are_not_claimed(repo, owned, monkeypatch, copy):
    tree, make = owned
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW - 500} +0000")
    if copy == "rebase":
        make("foreign", NOW - 500)
        monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + 5} +0000")
        make("change", NOW + 5)
        commit(repo, "moved")
        git(tree, "rebase", "main")
    else:
        git(repo, "switch", "-q", "-c", "colleague")
        commit(repo, "change")
        git(repo, "switch", "-q", "main")
        monkeypatch.setenv("GIT_COMMITTER_DATE", f"{NOW + 5} +0000")
        git(tree, "cherry-pick", "--ff", "colleague")
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]


def test_pull_with_rebase_keeps_the_sessions_commits(repo, sessions, owned, monkeypatch):
    tree, make = owned
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + 5} +0000")
    receipt = make("change", NOW + 5)[:10]
    sessions["session"] = replace(sessions["session"], commits=[receipt])
    commit(repo, "moved")
    git(tree, "pull", "-q", "--rebase", str(repo), "main")
    row = review.perform(repo, AUTO, "probe", "session")
    assert (row["status"], row["head"]) == ("review", git(tree, "rev-parse", "HEAD"))
    git(repo, "merge", "--ff-only", "own")
    assert status(repo) == "done"


def test_only_replaced_commits_are_dropped(repo, owned, monkeypatch):
    tree, make = owned

    def stamped(name, second, text="x\n"):
        monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + second} +0000")
        return make(name, NOW + second, text)

    stamped("change", 1, "mistake\n")
    git(tree, "reset", "--hard", "HEAD~1")
    stamped("change", 2)
    assert status(repo) == "review"  # Redone, so the first attempt is gone.
    git(tree, "switch", "-q", "--detach")
    stamped("detached", 3)
    git(tree, "switch", "-q", "own")
    git(repo, "merge", "--ff-only", "own")
    assert status(repo) == "unverified"  # The detached commit never landed.


def test_work_reset_away_but_never_redone_is_not_done(repo, owned, monkeypatch):
    tree, make = owned
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + 1} +0000")
    make("pushed-by-url", NOW + 1)
    git(tree, "reset", "--hard", "HEAD~1")
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + 2} +0000")
    make("change", NOW + 2)
    git(repo, "merge", "--ff-only", "own")
    assert status(repo) == "unverified"


@pytest.mark.parametrize("foreign", [True, False])
def test_conflicts_resolved_with_commit_during_a_rebase(
    repo, sessions, owned, monkeypatch, foreign
):
    tree, make = owned
    first = NOW - 500 if foreign else NOW + 5
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{first} +0000")
    make("change", first)
    commit(repo, "change", "conflict\n")
    monkeypatch.setenv("GIT_COMMITTER_DATE", f"{NOW + 9} +0000")
    monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + 9} +0000")
    with pytest.raises(subprocess.CalledProcessError):
        git(tree, "rebase", "main")
    (tree / "change").write_text("resolved\n")
    git(tree, "add", "change")
    git(tree, "commit", "--no-edit", "-m", "resolved")
    # The transcript has a receipt for it either way.
    receipt = git(tree, "rev-parse", "--short", "HEAD")
    sessions["session"] = replace(sessions["session"], commits=[receipt])
    git(tree, "rebase", "--continue")
    assert status(repo) == "unverified"


def test_undoing_an_earlier_squash_is_not_done_and_offers_no_empty_merge(repo, owned):
    tree, make = owned
    for number, name in enumerate(("change", "two")):
        make(name, NOW + number)
        git(repo, "merge", "--squash", "own")
        git(repo, "commit", "-m", f"Squashed (#{number})")
        assert status(repo) == "done"
    git(tree, "rm", "-q", "change")
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("GIT_COMMITTER_DATE", f"{NOW + 9} +0000")
        git(tree, "commit", "-m", "undo")
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]
    assert "change nothing" in row["reason"]
    assert (repo / "change").exists()
    make("three", NOW + 10)  # Now a merge changes something, but still not the undo.
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]


def test_branch_that_merged_its_squash_back_in_can_continue(repo, owned):
    tree, make = owned
    make("change")
    git(repo, "merge", "--squash", "own")
    git(repo, "commit", "-m", "Squashed (#1)")
    git(tree, "merge", "--no-edit", "main")
    head = make("more")
    row = review.perform(repo, AUTO, "probe", "session")
    assert (row["status"], row["head"], row["canMerge"]) == ("review", head, True)


def test_long_branches_stay_mergeable_until_the_baseline_overlaps(repo, owned):
    tree, make = owned
    for number in range(20):
        make("change", text=f"{number}\n")
    commit(repo, "elsewhere")
    assert status(repo) == "review"
    for number in range(4):
        commit(repo, "change", f"other {number}\n")
    # Too many pairs to compare within a probe: uncertain, never blocked.
    assert status(repo) == "unverified"


def test_rebasing_someone_elses_branch_does_not_claim_it(repo, sessions, owned, monkeypatch):
    tree, make = owned
    git(repo, "switch", "-q", "-c", "colleague")
    commit(repo, "change")
    git(repo, "switch", "-q", "main")
    commit(repo, "moved")
    monkeypatch.setenv("GIT_COMMITTER_DATE", f"{NOW + 5} +0000")
    git(tree, "rebase", "main", "colleague")
    row = review.perform(repo, AUTO, "probe", "session")
    assert row["status"] == "unverified" and not row["canMerge"]


def test_discarding_a_second_edit_is_not_redoing_it(repo, owned, monkeypatch):
    tree, make = owned
    for second in (1, 2):
        monkeypatch.setenv("GIT_AUTHOR_DATE", f"{NOW + second} +0000")
        make("change", NOW + second, f"{second}\n")
    git(tree, "reset", "--hard", "HEAD~1")
    git(repo, "merge", "--ff-only", "own")
    assert status(repo) == "unverified"


@pytest.mark.parametrize("branches", [1, 2])
def test_squash_delivery_survives_worktree_cleanup(repo, sessions, owned, branches):
    tree, make = owned
    for number in range(branches):
        if number:
            git(tree, "switch", "-q", "-c", "followup", "main")
        make("change" if not number else "more")
        git(repo, "merge", "--squash", "followup" if number else "own")
        git(repo, "commit", "-m", f"Squashed (#{number})")
    git(repo, "branch", "-f", "elsewhere", "main")
    assert status(repo) == "done"
    git(repo, "worktree", "remove", "--force", str(tree))
    git(repo, "branch", "-D", "own")
    # The next turn only answers a question.
    delivered = sessions["session"]
    quiet = replace(delivered, commits=[], paths=[], read_only=True, revision="later", turns=())

    def after(project, sid, since="", start=None):
        return quiet if since else delivered

    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(review, "evidence", after)
        assert status(repo) == "done"
        git(repo, "reset", "--hard", "HEAD~1")
        assert status(repo) != "done"


SID = "0123abcd-0000-4000-8000-000000000000"


@pytest.fixture
def branch(repo, sessions, monkeypatch):
    """A session's own Pcode worktree whose commits nothing recorded."""
    tree = worktree.create(repo, "pcode-0123abcd").path
    (repo.parent / "session-state" / SID).mkdir()

    def make(name, when=NOW, text="x\n"):
        monkeypatch.setenv("GIT_COMMITTER_DATE", f"{when} +0000")
        commit(tree, name, text)

    def land(*args, when=NOW + 10):
        monkeypatch.setenv("GIT_COMMITTER_DATE", f"{when} +0000")
        git(repo, "merge", *args, "pcode-0123abcd")

    def work():
        return review.perform(repo, AUTO, "probe", SID)["status"]

    def evidence(**changes):
        base = Evidence(
            tree,
            [],
            ["change", "tmp/scratch"],
            False,
            "first",
            unscoped=True,
            turns=((NOW - 5.0, NOW + 60.0),),
            changed_at=NOW + 0.7,
        )
        sessions[SID] = replace(base, **changes)

    evidence()
    (repo / ".git" / "info").mkdir(exist_ok=True)
    (repo / ".git" / "info" / "exclude").write_text("tmp/\n")
    return tree, make, land, work, evidence


@pytest.mark.parametrize("merge", ["--ff-only", "--no-ff"])
@pytest.mark.parametrize("removed", [True, False])
def test_merging_the_sessions_branch_counts_without_commit_receipts(repo, branch, merge, removed):
    tree, make, land, work, _ = branch
    make("change")
    assert work() == "unverified"
    land(merge)
    if removed:
        git(repo, "worktree", "remove", str(tree))
        git(repo, "branch", "-d", "pcode-0123abcd")
    assert work() == "done"
    # Later baseline work changes nothing; losing the merge does.
    commit(repo, "later")
    assert work() == "done"
    git(repo, "reset", "--hard", "HEAD~2")
    assert work() != "done"


@pytest.mark.parametrize(
    "case", ["edited later", "unknown edit time", "earlier turn", "commit left", "lost commit"]
)
def test_a_branch_merge_does_not_cover_work_outside_it(repo, branch, case):
    tree, make, land, work, evidence = branch
    make("change")
    land("--ff-only")
    if case == "edited later":
        evidence(changed_at=NOW + 11.0)
    elif case == "unknown edit time":
        evidence(changed_at=float("inf"))
    elif case == "earlier turn":
        evidence(turns=((NOW + 20.0, NOW + 60.0),), changed_at=NOW + 5.0)
    elif case == "commit left":
        make("more", NOW + 20)
    else:
        make("more", NOW + 20)
        evidence(commits=[git(tree, "rev-parse", "HEAD")])
        git(tree, "reset", "--hard", "HEAD~1")
    assert work() != "done"


@pytest.mark.parametrize("case", ["edit", "other worktree", "commit"])
def test_work_discarded_with_its_worktree_is_not_done(repo, branch, case):
    tree, make, land, work, evidence = branch
    make("change")
    if case == "edit":
        evidence(paths=["change", "never-committed"])
    elif case == "other worktree":
        gone = str(repo / ".worktrees" / "gone")
        evidence(paths=["change", "sibling"], others=((gone, ("sibling",)),))
    land("--ff-only")
    if case == "commit":
        make("more", NOW + 20)
        evidence(paths=[], changed_at=NOW + 20.0)
    git(repo, "worktree", "remove", "--force", str(tree))
    git(repo, "branch", "-D", "pcode-0123abcd")
    assert work() != "done"


def test_unverifiable_repositories_do_not_turn_quiet_sessions_into_requests(repo, branch):
    evidence = branch[-1]
    evidence(paths=[], changed_at=None)
    for policy in (AUTO, AUTO | {"baseline": "missing"}):
        assert review.perform(repo, policy, "probe", SID)["status"] == "manual"


def test_a_merged_branch_with_a_dirty_worktree_is_not_done(repo, branch):
    tree, make, land, work, _ = branch
    make("change")
    land("--ff-only")
    (tree / "shell-made").write_text("x")
    assert work() == "blocked"


def test_a_branch_merge_still_waits_for_its_push(repo, branch):
    _, make, land, _, _ = branch
    make("change")
    land("--ff-only")
    row = review.perform(repo, AUTO | {"requirePush": True}, "probe", SID)
    assert row["status"] == "blocked" and row["reason"].startswith("Merged into main; ")
