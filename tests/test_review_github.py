"""Exercise GitHub delivery without contacting a remote or invoking gh."""

import json
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from pcode.board_evidence import Evidence
from pcode.board_git import _Blocked, _Checks
from pcode.review_github import GitHubDelivery, NoPullRequest, github_project
from pcode.review_types import Change, Delivery

HEAD, BASE, SQUASH = "a" * 40, "b" * 40, "c" * 40
CHANGE = Change(
    "session", Evidence(Path("."), [HEAD], [], False, HEAD), "topic", HEAD, "main", BASE, BASE
)
DELIVERY: Delivery = GitHubDelivery()


class Fake(_Checks):
    def __init__(self):
        super().__init__(Path("."))
        self.origin = "git@github.com:example/repo.git"
        self.pr: dict[str, Any] = dict(
            number=42,
            title="Test",
            author={"login": "Reviewer"},
            state="OPEN",
            headRefName="topic",
            headRefOid=HEAD,
            baseRefName="main",
            baseRefOid=BASE,
            repository={"nameWithOwner": "example/repo", "viewerPermission": "WRITE"},
            headRepository={"nameWithOwner": "example/repo"},
            isDraft=False,
            mergeable="MERGEABLE",
            reviewDecision=None,
            mergeStateStatus="CLEAN",
            mergeCommit=None,
        )
        self.results: dict[str, Any] = {"nodes": [self.pr], "pageInfo": {"hasNextPage": False}}
        self.commit: dict[str, Any] = dict(
            oid=HEAD, statusCheckRollup={"state": "SUCCESS"}, associatedPullRequests=self.results
        )
        self.repo: dict[str, Any] = dict(
            nameWithOwner="example/repo",
            ref={"target": {"oid": BASE}},
            object=self.commit,
            pullRequests=self.results,
        )
        self.response: dict[str, Any] = {
            "data": {"viewer": {"login": "reviewer"}, "repository": self.repo}
        }
        self.runs = [dict(headSha=HEAD, status="completed", conclusion="success")]
        self.compare = "ahead"
        self.writes: list[tuple[str, ...]] = []
        self.merged = True
        self.pushed_head = HEAD

    def run(self, *args: str, cwd: Path | None = None, stdin: str = "") -> str:
        if args == ("git", "remote"):
            return "origin" if self.origin else ""
        if args == ("git", "remote", "get-url", "origin"):
            return self.origin
        if args[:3] == ("git", "ls-remote", "--heads"):
            return f"{self.pushed_head}\trefs/heads/topic"
        if args[:2] == ("git", "for-each-ref"):
            return ""
        if args[:2] == ("git", "rev-list"):
            return ""
        if args[:3] == ("gh", "run", "list"):
            tip = SQUASH if self.pr["state"] == "MERGED" else HEAD
            assert args[3:7] == ("--repo", "github.com/example/repo", "--commit", tip)
            return json.dumps(self.runs)
        assert args[:4] == ("gh", "api", "--hostname", "github.com")
        if args[4] == "graphql":
            assert "viewer { login }" in args[6]
            assert "author { login }" in args[6]
            assert ("known=true" if "branch=topic" in args else "known=false") in args
            assert {"owner=example", "name=repo", f"head={HEAD}", "base=refs/heads/main"} <= set(
                args
            )
            return json.dumps(self.response)
        if args[4] == f"repos/example/repo/compare/{SQUASH}...{BASE}":
            return json.dumps({"status": self.compare})
        assert args[4:6] == ("--method", "PUT")
        self.writes.append(args[4:])
        return json.dumps({"merged": self.merged})


@pytest.mark.parametrize(
    "origin, expected",
    [
        ("", False),
        ("https://github.com/example/repo", True),
        ("ssh://git@github.com/example/repo.git", True),
        ("https://github.com@example.test/example/repo", False),
        ("git@github.com:example/..", False),
    ],
)
def test_origin(origin: str, expected: bool):
    fake = Fake()
    fake.origin = origin
    assert github_project(fake) is expected


@pytest.mark.parametrize("viewer", [None, {}, {"login": None}, {"login": 42}, {"login": " "}])
def test_unverified_viewer_blocks_even_local_fallback(viewer):
    fake = Fake()
    fake.response["data"]["viewer"] = viewer
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"
    fake.results["nodes"] = []
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"
    del fake.response["data"]["viewer"]
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"


@pytest.mark.parametrize("state,draft", [("CLOSED", False), ("OPEN", True), ("MERGED", False)])
def test_pr_metadata_survives_blocked_reviews(state, draft):
    fake = Fake()
    fake.pr.update(state=state, isDraft=draft)
    work = DELIVERY.inspect(fake, CHANGE, {})
    assert (work.pr_author, work.pr_state, work.pr_draft, work.remote_base_oid) == (
        "Reviewer",
        state,
        draft,
        BASE,
    )


def test_pin_requires_explicit_credential_and_verified_viewer_even_on_miss(monkeypatch):
    fake = Fake()
    policy = {"botLogin": "reviewer"}
    monkeypatch.setenv("GH_TOKEN", "ambient")
    monkeypatch.delenv("PCODE_BOT_GH_TOKEN", raising=False)
    assert "PCODE_BOT_GH_TOKEN" in DELIVERY.inspect(fake, CHANGE, policy).reason
    monkeypatch.setenv("PCODE_BOT_GH_TOKEN", "dedicated")
    fake.results["nodes"] = []
    fake.response["data"]["viewer"]["login"] = "someone-else"
    assert "account" in DELIVERY.inspect(fake, CHANGE, policy).reason
    assert fake.gh_token == "dedicated"
    assert not fake.writes


@pytest.mark.parametrize("author", [None, {"login": "someone-else"}, {"login": 12}])
def test_author_must_match_pin_before_completion_or_merge(monkeypatch, author):
    fake = Fake()
    monkeypatch.setenv("PCODE_BOT_GH_TOKEN", "dedicated")
    policy = {"botLogin": "REVIEWER"}
    reviewed = DELIVERY.inspect(fake, CHANGE, policy)
    assert reviewed.can_merge

    def switch():
        fake.pr["author"] = author

    with pytest.raises(_Blocked, match="author"):
        DELIVERY.merge(fake, CHANGE, reviewed, policy, switch)
    assert not fake.writes
    automatic = dict(policy, review="automatic", requirement="pr")
    assert DELIVERY.inspect(fake, CHANGE, automatic).status == "blocked"


def test_other_repository_cannot_authorize_local_fallback():
    fake = Fake()
    fake.repo["nameWithOwner"] = "other/repo"
    fake.results["nodes"] = []
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"


def test_only_clean_miss_allows_fallback():
    fake = Fake()
    fake.results["nodes"] = []
    with pytest.raises(NoPullRequest):
        DELIVERY.inspect(fake, CHANGE, {})
    fake.results["pageInfo"]["hasNextPage"] = True
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"
    fake.results["pageInfo"]["hasNextPage"] = False
    fake.response["errors"] = [{"message": "denied"}]
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"


@pytest.mark.parametrize(
    "fields",
    [
        dict(headRefOid=BASE),
        dict(baseRefOid=HEAD),
        dict(baseRefName="other"),
        dict(headRefName="other"),
        dict(headRepository={"nameWithOwner": "fork/repo"}),
        dict(repository={"nameWithOwner": "other/repo"}),
        dict(repository={"nameWithOwner": "example/repo", "viewerPermission": "READ"}),
        dict(isDraft=True),
        dict(mergeable="CONFLICTING"),
        dict(mergeStateStatus="BLOCKED"),
        dict(state="CLOSED"),
        dict(number=True),
        dict(number="../../other"),
    ],
)
def test_rejects_stale_or_unsafe_pr(fields: dict[str, Any]):
    fake = Fake()
    fake.pr.update(fields)
    work = DELIVERY.inspect(fake, CHANGE, {"review": "pullRequest"})
    assert work.status == "blocked" and not work.can_merge


@pytest.mark.parametrize(
    "decision,reason",
    [
        ("CHANGES_REQUESTED", "changes requested on GitHub"),
        ("REVIEW_REQUIRED", "approval on GitHub"),
    ],
)
def test_github_review_blockers_explain_the_next_step(decision, reason):
    fake = Fake()
    fake.pr["reviewDecision"] = decision
    work = DELIVERY.inspect(fake, CHANGE, {"review": "pullRequest"})
    assert work.status == "blocked" and not work.can_merge
    assert reason in work.reason


def test_ambiguous_or_changed_head_blocks_even_in_automatic_mode():
    fake = Fake()
    fake.results["nodes"].append(dict(fake.pr, number=3))
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"
    fake.commit["associatedPullRequests"] = dict(fake.results, nodes=[])
    fake.results["nodes"] = [dict(fake.pr, headRefOid=SQUASH)]
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"


@pytest.mark.parametrize(
    "mergeable,state", [("UNKNOWN", "UNKNOWN"), ("MERGEABLE", "UNKNOWN"), ("UNKNOWN", "CLEAN")]
)
def test_github_computing_mergeability_needs_no_human(mergeable, state):
    fake = Fake()
    fake.pr.update(mergeable=mergeable, mergeStateStatus=state)
    work = DELIVERY.inspect(fake, CHANGE, {})
    assert work.status == "waiting" and not work.can_merge
    fake.pr.update(mergeable="CONFLICTING", mergeStateStatus="UNKNOWN")
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"


@pytest.mark.parametrize("state", ["PENDING", "EXPECTED"])
def test_rollup_pending_before_actions_are_indexed(state):
    fake = Fake()
    fake.runs.clear()
    fake.commit["statusCheckRollup"] = {"state": state}
    policy: dict[str, object] = {"requireCI": True}
    assert DELIVERY.inspect(fake, CHANGE, policy).status == "waiting"
    policy.update(review="automatic", requirement="pr")
    assert DELIVERY.inspect(fake, CHANGE, policy).status == "waiting"


@pytest.mark.parametrize("state", ["FAILURE", "ERROR"])
def test_pr_opened_requires_passing_rollup_even_with_green_actions(state):
    fake = Fake()
    fake.commit["statusCheckRollup"] = {"state": state}
    policy: dict[str, object] = {"review": "automatic", "requirement": "pr"}
    assert DELIVERY.inspect(fake, CHANGE, policy).status == "done"
    work = DELIVERY.inspect(fake, CHANGE, policy | {"requireCI": True})
    assert work.status == "blocked" and "checks did not pass" in work.reason


def test_gates():
    fake = Fake()
    fake.commit["statusCheckRollup"] = {"state": "PENDING"}
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "waiting"
    fake.commit["statusCheckRollup"] = {"state": "FAILURE"}
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "blocked"
    fake.commit["statusCheckRollup"] = None
    policy: dict[str, object] = {"requireCI": True}
    fake.runs[0]["status"] = "queued"
    assert DELIVERY.inspect(fake, CHANGE, policy).status == "waiting"
    fake.runs.clear()
    assert DELIVERY.inspect(fake, CHANGE, policy).status == "blocked"
    fake.pushed_head = BASE
    assert DELIVERY.inspect(fake, CHANGE, {"requirePush": True}).status == "blocked"


def test_squash_with_deleted_checkout_requires_live_baseline_and_ci():
    fake = Fake()
    fake.pr.update(state="MERGED", mergeCommit={"oid": SQUASH})
    change = replace(CHANGE, branch="")
    fake.runs[0]["headSha"] = SQUASH
    policy: dict[str, object] = {"requirePush": True, "requireCI": True}
    assert DELIVERY.inspect(fake, change, policy).status == "done"
    fake.compare = "diverged"
    assert DELIVERY.inspect(fake, change, policy).status == "blocked"
    fake.compare = "ahead"
    fake.runs[0]["conclusion"] = "failure"
    assert DELIVERY.inspect(fake, change, policy).status == "blocked"


def test_merge_rechecks_identity_and_pins_write_without_claiming_delivery():
    fake = Fake()
    policy: dict[str, object] = {"requirePush": True}
    reviewed = DELIVERY.inspect(fake, CHANGE, policy)
    assert reviewed.status == "review" and reviewed.can_merge
    assert reviewed.reason == "Ready to merge into main"
    assert reviewed.url == "https://github.com/example/repo/pull/42"
    assert reviewed.viewer == "reviewer"
    assert reviewed.title == "Test" and reviewed.checks == "SUCCESS"
    with pytest.raises(_Blocked):
        DELIVERY.merge(
            fake, CHANGE, replace(reviewed, url="https://example.org"), policy, lambda: None
        )
    fake.repo["ref"]["target"]["oid"] = SQUASH
    with pytest.raises(_Blocked):
        DELIVERY.merge(fake, CHANGE, reviewed, policy, lambda: None)
    assert not fake.writes
    fake.repo["ref"]["target"]["oid"] = BASE
    DELIVERY.merge(fake, CHANGE, reviewed, policy, lambda: None)
    assert fake.writes == [
        ("--method", "PUT", "repos/example/repo/pulls/42/merge", "-f", f"sha={HEAD}")
    ]
    assert DELIVERY.inspect(fake, CHANGE, {}).status == "review"
    fake.merged = False
    with pytest.raises(_Blocked):
        DELIVERY.merge(fake, CHANGE, reviewed, policy, lambda: None)


@pytest.mark.parametrize("mutation", ["viewer", "retarget", "base", "origin", "permissions"])
def test_recheck_after_validation(mutation):
    fake = Fake()
    reviewed = DELIVERY.inspect(fake, CHANGE, {})
    assert reviewed.can_merge

    def validate():
        if mutation == "viewer":
            fake.response["data"]["viewer"]["login"] = "different-user"
        elif mutation == "retarget":
            fake.pr["baseRefName"] = "release"
        elif mutation == "base":
            fake.pr["baseRefOid"] = SQUASH
            fake.repo["ref"]["target"]["oid"] = SQUASH
        elif mutation == "origin":
            fake.origin = "git@github.com:other/repo.git"
        else:
            fake.pr["repository"]["viewerPermission"] = "READ"

    with pytest.raises(_Blocked, match="GitHub account changed" if mutation == "viewer" else None):
        DELIVERY.merge(fake, CHANGE, reviewed, {}, validate)
    assert not fake.writes


@pytest.mark.parametrize("mutation", ["ci", "push", "session", "title", "viewer"])
def test_merge_rechecks_all_gates_before_put(mutation):
    fake = Fake()
    policy: dict[str, object] = {"requirePush": True, "requireCI": True}
    reviewed = DELIVERY.inspect(fake, CHANGE, policy)
    assert reviewed.can_merge
    if mutation == "ci":
        fake.runs.clear()
    elif mutation == "push":
        fake.pushed_head = BASE
    elif mutation == "title":
        fake.pr["title"] = "Changed"
    elif mutation == "viewer":
        fake.response["data"]["viewer"]["login"] = "different-user"

    def validate():
        if mutation == "session":
            raise _Blocked("New turn")

    with pytest.raises(_Blocked, match="GitHub account changed" if mutation == "viewer" else None):
        DELIVERY.merge(fake, CHANGE, reviewed, policy, validate)
    assert not fake.writes
