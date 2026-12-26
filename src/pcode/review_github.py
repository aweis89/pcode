"""GitHub.com delivery for session reviews. All requests are pinned to origin."""

import json
import os
import re
from collections.abc import Callable
from dataclasses import replace
from pathlib import Path
from typing import Any, NamedTuple

from pcode.board_git import _Blocked, _Checks, _Pending, github_repo
from pcode.review_bot import bot_token
from pcode.review_policy import bot_login, project_policy
from pcode.review_types import Change, Work
from pcode.trust import is_folder_trusted


class NoPullRequest(_Blocked):
    """Only a successful, exhaustive lookup can permit local fallback."""


def github_project(checks: _Checks) -> bool:
    return bool(checks.github_origin(required=False))


# Look up both associations: a force-push may have removed our commit from
# the branch, and a deleted checkout may no longer give us a branch name.
_QUERY = """
query($owner:String!, $name:String!, $head:String!,
      $branch:String!, $known:Boolean!, $base:String!) {
  viewer { login }
  repository(owner:$owner, name:$name) {
    nameWithOwner
    ref(qualifiedName:$base) { target { oid } }
    pullRequests(headRefName:$branch, first:100) @include(if:$known) { ...Results }
    object(expression:$head) {
      ... on Commit {
        oid
        statusCheckRollup { state }
        associatedPullRequests(first:100) { ...Results }
      }
    }
  }
}
fragment Results on PullRequestConnection {
  pageInfo { hasNextPage }
  nodes {
    number title author { login } repository { nameWithOwner viewerPermission }
    headRefName headRefOid headRepository { nameWithOwner }
    baseRefName baseRefOid state isDraft mergeable mergeStateStatus reviewDecision
    mergeCommit { oid }
  }
}
"""


_RESULTS = " reviewDecision commits(last:1) { nodes { commit { statusCheckRollup { state } } } }"


def _select_account(checks: _Checks, policy: dict[str, object]) -> str:
    try:
        login = bot_login(policy)
        checks.gh_token = bot_token(os.environ) if login else None
        return login
    except ValueError as exc:
        raise _Blocked(str(exc)) from exc


def _api(checks: _Checks, *args: str) -> dict[str, Any]:
    data = json.loads(checks.run("gh", "api", "--hostname", "github.com", *args))
    if not isinstance(data, dict) or "errors" in data:
        raise _Blocked("Invalid GitHub response")
    return data


def history_status(args: list[str]) -> int:
    """Enrich saved links in one trusted checkout. Never confer review eligibility."""
    return _saved_status(args)


def session_pr_status(args: list[str]) -> int:
    """The same for pull requests a session created, in any repository.

    Asked from the session's own trusted project, whose environment picks the account.
    Nothing is run in, or read from, a checkout of the other repository.
    """
    return _saved_status(args, elsewhere=True)


def _saved_status(args: list[str], *, elsewhere: bool = False) -> int:
    if not 3 <= len(args) <= 52:
        return 2
    root, repo, *ids = args
    project = Path(root)
    # Only validated GraphQL Int literals can enter the query. Names are variables.
    if not project.is_absolute() or not all(
        re.fullmatch(r"[1-9][0-9]{0,9}", raw) and int(raw) <= 2**31 - 1 for raw in ids
    ):
        return 2
    numbers = list(dict.fromkeys(map(int, ids)))
    try:
        if not Path.cwd().samefile(project) or not is_folder_trusted(project):
            return 1
        checks = _Checks(project)
        login = _select_account(checks, project_policy(project))
        origin = repo if elsewhere else checks.github_origin()
        if origin.lower() != repo.lower() or github_repo(f"https://github.com/{origin}") != origin:
            return 1
        owner, name = origin.split("/")
        # Query exactly these PRs, including old or closed ones on deleted branches.
        aliases = " ".join(f"pr{n}: pullRequest(number:{n}) {{ ...Saved }}" for n in numbers)
        query = (
            "query($owner:String!, $name:String!) { viewer { login } "
            "repository(owner:$owner, name:$name) { "
            f"nameWithOwner {aliases}"
            " } } fragment Saved on PullRequest { number title state isDraft createdAt "
            "branch: headRefName base: baseRefName"
            f"{_RESULTS if elsewhere else ''} }}"
        )
        data = _api(
            checks, "graphql", "-f", f"query={query}", "-f", f"owner={owner}", "-f", f"name={name}"
        )["data"]
        if login and data["viewer"]["login"].lower() != login.lower():
            return 1
        result = data["repository"]
        if (
            result["nameWithOwner"].lower() != origin.lower()
            or not is_folder_trusted(project)
            or (not elsewhere and checks.github_origin() != origin)
        ):
            return 1
    except _Blocked, OSError, KeyError, TypeError, ValueError, AttributeError:
        return 1
    text_fields = ("title", "branch", "base", "createdAt")
    for n in numbers:
        row = result.get(f"pr{n}")
        if (
            isinstance(row, dict)
            and type(row.get("number")) is int
            and row["number"] == n
            and row.get("state") in ("OPEN", "MERGED", "CLOSED")
            and isinstance(row.get("isDraft"), bool)
            and all(isinstance(row.get(k), str) for k in text_fields)
        ):
            fields = ("number", "state", "isDraft", *text_fields)
            found = {"repo": origin, **{k: row[k] for k in fields}}
            if elsewhere:
                try:
                    results = {"checks": _rollup(row), "reviews": row["reviewDecision"] or "NONE"}
                except KeyError, IndexError, TypeError:
                    continue
                found |= results
            print(json.dumps(found))
    return 0


def _rollup(row: dict[str, Any]) -> str:
    """The state of the last commit's checks."""
    commits = row["commits"]["nodes"]
    rollup = commits[0]["commit"]["statusCheckRollup"] if commits else None
    return str(rollup["state"]) if rollup else "NONE"


_BRANCH_QUERY = """
query($owner:String!, $name:String!, $branch:String!, $head:String!) {
  viewer { login }
  repository(owner:$owner, name:$name) {
    nameWithOwner isFork
    pullRequests(headRefName:$branch, first:20, orderBy:{field:CREATED_AT, direction:DESC}) {
      nodes {
        number title state isDraft isCrossRepository reviewDecision headRefOid baseRefName
        commits(last:1) { nodes { commit { statusCheckRollup { state } } } }
      }
    }
    object(expression:$head) {
      ... on Commit { associatedPullRequests(first:20) { nodes { number } } }
    }
  }
}
"""


def branch_status(args: list[str]) -> int:
    """Print the pull request a checkout's branch is in, if any, for display.

    What the user sees in the title bar and on a session's result, whatever its plan or
    evidence says: `inspect` decides whether work may be completed or merged, this never does.
    Prints `none` and the branch and commit when GitHub has none, nothing when there is
    nobody to ask. Exits 1 when it could not tell.
    """
    if len(args) != 2:
        return 2
    project, workspace = map(Path, args)
    if not project.is_absolute() or not workspace.is_absolute():
        return 2
    try:
        if not Path.cwd().samefile(project) or not is_folder_trusted(project):
            return 1
        checks = _Checks(project)
        origin = checks.github_origin(required=False)
        common = ("rev-parse", "--path-format=absolute", "--git-common-dir")
        if not origin or checks.git(*common, cwd=workspace) != checks.git(*common):
            return 0
        ref = checks.git("rev-parse", "--symbolic-full-name", "HEAD", cwd=workspace)
        if not ref.startswith("refs/heads/"):
            return 0
        branch = ref.removeprefix("refs/heads/")
        head = checks.git("rev-parse", "HEAD", cwd=workspace)
        login = _select_account(checks, project_policy(project))
        owner, name = origin.split("/")
        fields = {"query": _BRANCH_QUERY, "owner": owner, "name": name}
        fields |= {"branch": branch, "head": head}
        flags = [part for key, value in fields.items() for part in ("-f", f"{key}={value}")]
        data = _api(checks, "graphql", *flags)["data"]
        if login and data["viewer"]["login"].lower() != login.lower():
            return 1
        found = data["repository"]
        if (
            found["nameWithOwner"].lower() != origin.lower()
            or not is_folder_trusted(project)
            or checks.github_origin() != origin
        ):
            return 1
        commit = found["object"] or {"associatedPullRequests": {"nodes": []}}
        holding = {row["number"] for row in commit["associatedPullRequests"]["nodes"]}
        # A finished PR only speaks for this checkout if it had the commit checked out
        # now. Otherwise the branch moved on, or an old one had the same name.
        rows = [
            row
            for row in found["pullRequests"]["nodes"]
            if not row["isCrossRepository"]
            and (row["state"] == "OPEN" or row["headRefOid"] == head or row["number"] in holding)
        ]
        row = next((r for r in rows if r["state"] == "OPEN"), rows[0] if rows else None)
        if row is None:
            # Said outright, for this branch and commit: no output also means that nobody
            # was asked. A fork's pull requests are usually in the repository above it.
            if not found.get("isFork"):
                print(json.dumps({"none": f"refs/heads/{branch} {head}"}))
            return 0
        print(
            json.dumps(
                {
                    "number": int(row["number"]),
                    "title": str(row["title"]),
                    "url": f"https://github.com/{origin}/pull/{int(row['number'])}",
                    "state": str(row["state"]),
                    "isDraft": bool(row["isDraft"]),
                    "branch": branch,
                    "base": str(row["baseRefName"]),
                    "checks": _rollup(row),
                    "reviews": str(row["reviewDecision"] or "NONE"),
                }
            )
        )
    except _Blocked, OSError, KeyError, IndexError, TypeError, ValueError, AttributeError:
        return 1
    return 0


class _Observation(NamedTuple):
    repo: str
    pr: dict[str, Any]
    base: str
    status: str
    viewer: str


def _lookup(checks: _Checks, repo: str, change: Change, login: str) -> _Observation:
    owner, name = repo.split("/")
    data = _api(
        checks,
        "graphql",
        "-f",
        f"query={_QUERY}",
        "-f",
        f"owner={owner}",
        "-f",
        f"name={name}",
        "-f",
        f"head={change.head}",
        "-f",
        f"branch={change.branch}",
        "-F",
        f"known={str(bool(change.branch)).lower()}",
        "-f",
        f"base=refs/heads/{change.base}",
    )["data"]
    viewer = data["viewer"]["login"]
    if not isinstance(viewer, str) or not viewer or any(c.isspace() for c in viewer):
        raise _Blocked("Could not verify the GitHub account")
    if login and viewer.lower() != login.lower():
        raise _Blocked(f"GitHub account does not match project bot @{login}")
    result = data["repository"]
    if result["nameWithOwner"].lower() != repo.lower():
        raise _Blocked("GitHub repository does not match origin")
    base = result["ref"]["target"]["oid"]
    if not re.fullmatch("[0-9a-f]{40}", base):
        raise _Blocked("Invalid baseline on GitHub")
    connections = [result["pullRequests"]] if change.branch else []
    commit = result["object"]
    if commit is not None:
        if commit["oid"] != change.head:
            raise _Blocked("GitHub returned a different revision")
        connections.append(commit["associatedPullRequests"])
    candidates = {}
    for connection in connections:
        if connection["pageInfo"]["hasNextPage"] is not False or not isinstance(
            connection["nodes"], list
        ):
            raise _Blocked("Incomplete pull request results")
        for pr in connection["nodes"]:
            number = pr["number"]
            if type(number) is not int or number <= 0 or candidates.setdefault(number, pr) != pr:
                raise _Blocked("Inconsistent pull request results")
    if not candidates:
        raise NoPullRequest(f"No GitHub pull request for {change.head[:10]}")
    if len(candidates) != 1:
        raise _Blocked("Multiple GitHub pull requests for this work")
    pr = next(iter(candidates.values()))
    if (
        commit is None
        or pr["repository"]["nameWithOwner"].lower() != repo.lower()
        or not isinstance(pr["headRefName"], str)
        or not pr["headRefName"]
        or pr["headRefOid"] != change.head
        or pr["baseRefName"] != change.base
        or (change.branch and pr["headRefName"] != change.branch)
        or not pr["headRepository"]
        or pr["headRepository"]["nameWithOwner"].lower() != repo.lower()
    ):
        raise _Blocked("Pull request repository, revision or branch does not match this review")
    if login and _author(pr).lower() != login.lower():
        raise _Blocked(f"Pull request author does not match project bot @{login}")
    rollup = commit["statusCheckRollup"]
    return _Observation(repo, pr, base, "NONE" if rollup is None else rollup["state"], viewer)


def _author(pr: dict[str, Any]) -> str:
    # Deleted authors are nullable. A missing login can never satisfy a pin.
    author = pr.get("author")
    name = author.get("login") if isinstance(author, dict) else None
    return name if isinstance(name, str) else ""


def _observe(
    checks: _Checks, change: Change, policy: dict[str, object], *, expected_repo: str = ""
) -> _Observation:
    if any(not isinstance(policy.get(k, False), bool) for k in ("requirePush", "requireCI")):
        raise _Blocked("Invalid completion policy")
    repo = checks.github_origin()
    if expected_repo and repo != expected_repo:
        raise _Blocked("GitHub origin changed; refresh before merging")
    try:
        return _lookup(checks, repo, change, _select_account(checks, policy))
    except (KeyError, TypeError, ValueError, AttributeError) as exc:
        raise _Blocked("Could not verify GitHub pull request") from exc


def check_viewer(expected: str, actual: str) -> None:
    # The revision already binds the viewer. Report account switches separately
    # so the user can fix the project credentials before refreshing the review.
    if expected and actual and expected != actual:
        raise _Blocked(
            f"GitHub account changed to @{actual}. Check the project account and refresh."
        )


class GitHubDelivery:
    def inspect(self, checks: _Checks, change: Change, policy: dict[str, object]) -> Work:
        try:
            observed = _observe(checks, change, policy)
        except NoPullRequest:
            raise
        except _Blocked as exc:
            return Work("blocked", str(exc), "pullRequest")
        return self._evaluate(checks, change, policy, observed)

    def _evaluate(
        self,
        checks: _Checks,
        change: Change,
        policy: dict[str, object],
        observed: _Observation,
    ) -> Work:
        work = Work("blocked", "Could not verify GitHub pull request", "pullRequest")
        try:
            repo, pr, base, status, viewer = observed
            number = pr["number"]
            decision = pr["reviewDecision"]
            if (
                not isinstance(pr["title"], str)
                or pr["state"] not in ("OPEN", "MERGED", "CLOSED")
                or type(pr["isDraft"]) is not bool
                or not isinstance(status, str)
                or decision not in (None, "APPROVED", "REVIEW_REQUIRED", "CHANGES_REQUESTED")
            ):
                raise _Blocked("Invalid GitHub pull request details")
            work = replace(
                work,
                number=number,
                title=pr["title"],
                url=f"https://github.com/{repo}/pull/{number}",
                checks=status,
                reviews=decision or "NONE",
                viewer=viewer,
                pr_author=_author(pr),
                pr_state=pr["state"],
                pr_draft=pr["isDraft"],
                remote_base_oid=base,
            )
            merged = pr["state"] == "MERGED"
            # For an automatic PR-opened target the PR is the deliverable, not
            # a merge request for this user. Still honor explicit push/CI gates.
            opened = policy.get("review") == "automatic" and policy.get("requirement") == "pr"
            if (not opened or policy.get("requireCI")) and status not in (
                "NONE",
                "SUCCESS",
                "PENDING",
                "EXPECTED",
            ):
                raise _Blocked("GitHub checks did not pass")
            if opened:
                if not merged and pr["state"] != "OPEN":
                    raise _Blocked("Pull request closed without merging")
                if policy.get("requirePush"):
                    checks.pushed([change.head], None)
                if policy.get("requireCI"):
                    if status in ("PENDING", "EXPECTED"):
                        return replace(work, status="waiting", reason="Waiting for GitHub checks")
                    checks.ci(change.head, repo=f"github.com/{repo}")
                return replace(
                    work, status="done", reason=f"PR #{number} opened into {change.base}"
                )
            if not merged:
                if pr["state"] != "OPEN":
                    raise _Blocked("Pull request closed without merging")
                if base != change.base_oid or pr["baseRefOid"] != base:
                    raise _Blocked("GitHub baseline changed; refresh the review")
                if pr["isDraft"] is not False:
                    raise _Blocked("Pull request is a draft")
                if decision == "REVIEW_REQUIRED":
                    raise _Blocked("Get the required approval on GitHub before merging")
                if decision == "CHANGES_REQUESTED":
                    raise _Blocked("Address the changes requested on GitHub")
            oid = change.head
            if merged:
                # The merge commit, not necessarily the original head (squash),
                # must be present on the live origin baseline. This also proves push.
                oid = pr["mergeCommit"]["oid"]
                if not re.fullmatch("[0-9a-f]{40}", oid) or (
                    oid != base
                    and _api(checks, f"repos/{repo}/compare/{oid}...{base}")["status"] != "ahead"
                ):
                    raise _Blocked("Merge not verified on the live GitHub baseline")
            # The rollup can be pending before the first Actions run is indexed.
            if status in ("PENDING", "EXPECTED"):
                return replace(work, status="waiting", reason="Waiting for GitHub checks")
            if policy.get("requireCI"):
                checks.ci(oid, repo=f"github.com/{repo}")
                work = replace(work, checks=f"{status} · Actions: SUCCESS")
            if merged:
                return replace(work, status="done", reason=f"Merged #{number} into {change.base}")
            if pr["repository"]["viewerPermission"] not in ("WRITE", "MAINTAIN", "ADMIN"):
                raise _Blocked("Write access required to merge this pull request")
            # A same-repo open PR proves a pushed head; verify the actual ref too
            # when project policy requires it (a branch may have been deleted).
            if policy.get("requirePush") or policy.get("requirement") == "pushed":
                checks.pushed([change.head], pr["headRefName"])
            mergeable, state = pr["mergeable"], pr["mergeStateStatus"]
            if (
                mergeable in ("UNKNOWN", "MERGEABLE")
                and state in ("UNKNOWN", "CLEAN")
                and "UNKNOWN" in (mergeable, state)
            ):
                return replace(work, status="waiting", reason="GitHub is checking mergeability")
            if mergeable != "MERGEABLE" or state != "CLEAN":
                raise _Blocked("GitHub does not report a clean, mergeable pull request")
            return replace(
                work, status="review", reason=f"Ready to merge into {change.base}", can_merge=True
            )
        except _Pending as exc:
            return replace(work, status="waiting", reason=str(exc), checks="Actions: PENDING")
        except _Blocked as exc:
            return replace(work, reason=str(exc))
        except KeyError, TypeError, ValueError, AttributeError:
            return work

    def merge(
        self,
        checks: _Checks,
        change: Change,
        reviewed: Work,
        policy: dict[str, object],
        validate: Callable[[], None],
    ) -> None:
        # The caller rechecks project policy at click time. Recheck live PR
        # identity and mergeability here, then pin the write itself to the head.
        observed = _observe(checks, change, policy)
        check_viewer(reviewed.viewer, observed.viewer)
        current = self._evaluate(checks, change, policy, observed)
        if (
            not reviewed.can_merge
            or reviewed.status != "review"
            or reviewed.source != "pullRequest"
            or not current.can_merge
            or current != reviewed
        ):
            raise _Blocked("Pull request changed; refresh before merging")
        validate()
        # REST pins only the head. After slow gates and local validation,
        # reread the viewer, base and PR together as close to PUT as possible.
        latest = _observe(checks, change, policy, expected_repo=observed.repo)
        check_viewer(reviewed.viewer, latest.viewer)
        if latest != observed:
            raise _Blocked("Pull request changed; refresh before merging")
        try:
            result = _api(
                checks,
                "--method",
                "PUT",
                f"repos/{observed.repo}/pulls/{current.number}/merge",
                "-f",
                f"sha={change.head}",
            )
            if result.get("merged") is not True:
                raise _Blocked("GitHub did not confirm the merge")
        except ValueError as exc:
            raise _Blocked("Invalid GitHub merge response; refresh before retrying") from exc
