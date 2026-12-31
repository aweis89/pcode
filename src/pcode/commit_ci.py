"""What GitHub's checks say of the commit a session's work went out in, for Pcode.app.

A pull request already shows its checks (`review_github.branch_status`). Work pushed without
one, such as straight to the default branch, had only the agent's word: "CI is still running".
The commit comes from the session's own record (`session_changes`), or in a shared checkout
from what its commands were seen to commit (`session_commits`), never from the model.

CI runs on the commit that was pushed, which is often a merge made after the session's own
last commit. So this looks from that commit forward along the default branch, and takes the
first that has checks: the earliest to hold the work and be tested.
"""

import json
import re
from pathlib import Path
from typing import Any

from pcode import session_changes, session_commits
from pcode.board_git import _Blocked, _Checks
from pcode.review_github import _api, _select_account
from pcode.review_policy import project_policy
from pcode.sessions import session_root
from pcode.trust import is_folder_trusted

# How far forward to look for the pushed commit.
MAX_COMMITS = 12
# And how far back from the end of the branch for one that was rebased.
MAX_LATER = 200
MAX_NAMED = 3
_SHA = re.compile(r"[0-9a-f]{40}")
_FAILED = {"FAILURE", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"}
_PASSED = {"SUCCESS"}
_WAITING = {"PENDING", "EXPECTED"}

_CHECKS = """
fragment Checks on Commit {
  oid
  statusCheckRollup { contexts(first:100) { nodes {
    __typename
    ... on CheckRun {
      name status conclusion detailsUrl startedAt completedAt
      checkSuite { workflowRun { runNumber workflow { name } } }
    }
    ... on StatusContext { context state targetUrl createdAt }
  } } }
}
"""


def candidates(checks: _Checks, tree: dict[str, Any]) -> list[str]:
    """The commits CI may have run on for this worktree's work, the likeliest first."""
    commits = tree.get("commits") or []
    if not commits:
        return []
    # Asked of Git, not of the record: nobody writes that down when the user pushes later. And
    # only of the newest: CI on earlier work says nothing of what the last answer was about.
    newest = commits[-1]
    is_shared = bool(tree.get("shared"))

    def pushed(name: object) -> str:
        ref = f"refs/remotes/origin/{name}"
        held = checks.git("for-each-ref", "--contains", newest, "--format=%(refname)", ref)
        return ref if name and ref in held.split() else ""

    def forward(ref: str) -> list[str]:
        later = checks.git(
            "rev-list", "--reverse", "--ancestry-path", "--first-parent", f"{newest}..{ref}"
        )
        return [newest, *later.split()][:MAX_COMMITS]

    names = [tree.get("base"), tree.get("branch")]
    if is_shared and not any(map(pushed, names)):
        # No log says what became of it: `git pull --rebase` before a push makes it anew.
        newest = _copy(checks, newest, names) or newest
    if base := pushed(names[0]):
        return forward(base)
    if branch := pushed(names[1]):
        # Others' work goes to a shared checkout's branch too, so not from its end.
        return forward(branch) if is_shared else [checks.git("rev-parse", branch)]
    return []


def _copy(checks: _Checks, commit: str, names: list[object]) -> str:
    """The pushed commit that `commit` became when it was rebased or amended, if there is one:
    these keep who wrote it, when, and here also the subject."""
    form = "--format=%ct%x00%H%x00%an%x00%ae%x00%at%x00%s"
    made, _, written = checks.git("log", "-1", form, commit).split("\0", 2)
    for ref in (f"refs/remotes/origin/{name}" for name in names if name):
        if not checks.git("for-each-ref", "--format=%(refname)", ref):
            continue
        for line in checks.git("log", f"-{MAX_LATER}", form, f"{commit}..{ref}").split("\n"):
            if not line:
                break
            when, sha, same = line.split("\0", 2)
            if same == written and int(when) >= int(made):
                return sha
    return ""


def _made(checks: _Checks, tree: dict[str, Any]) -> int:
    """When the worktree's newest commit was made, 0 for one that is gone."""
    try:
        return int(checks.git("log", "-1", "--format=%ct", tree["commits"][-1]))
    except _Blocked, KeyError, IndexError, TypeError, ValueError:
        return 0


def _latest(nodes: list[dict[str, Any]]) -> list[dict[str, str]]:
    """Each check as it stands now: one that was run again replaces its earlier run."""
    found: dict[tuple[str, str], tuple[tuple[int, bool, str], dict[str, str]]] = {}
    for node in nodes:
        if node["__typename"] == "CheckRun":
            run = (node.get("checkSuite") or {}).get("workflowRun") or {}
            workflow, name = (run.get("workflow") or {}).get("name") or "", str(node["name"])
            done = node["status"] == "COMPLETED"
            # Failed jobs run again keep their run's number, and wait without a start time.
            order = (int(run.get("runNumber") or 0), not done, str(node.get("startedAt") or ""))
            result = str(node.get("conclusion") or "") if done else "PENDING"
            url, ended = node.get("detailsUrl"), node.get("completedAt") if done else ""
        else:
            workflow, name = "", str(node["context"])
            order = (0, False, str(node.get("createdAt") or ""))
            result, url, ended = str(node["state"]), node.get("targetUrl"), node.get("createdAt")
        label = f"{workflow} / {name}" if workflow and workflow != name else name
        row = {"name": label, "result": result, "url": str(url or ""), "ended": str(ended or "")}
        key = (workflow, name)
        if key not in found or order >= found[key][0]:
            found[key] = (order, row)
    return [row for _, row in found.values()]


def verdict(nodes: list[dict[str, Any]]) -> dict[str, Any] | None:
    """What the checks add up to; None when none of them says anything.

    One that was cancelled, usually for a newer push, is neither a pass nor a failure.
    """
    rows = _latest(nodes)
    failed = [row for row in rows if row["result"] in _FAILED]
    running = [row for row in rows if row["result"] in _WAITING]
    passed = [row for row in rows if row["result"] in _PASSED]
    cancelled = [row for row in rows if row["result"] == "CANCELLED"]
    counted = [*failed, *running, *passed, *cancelled]
    if not counted:
        return None
    state = (
        "failed" if failed else "running" if running else "passed" if passed else "cancelled"
    )  # fmt: skip
    return {
        "state": state,
        "passed": len(passed),
        "running": len(running),
        "cancelled": len(cancelled),
        "total": len(counted),
        "failing": [row["name"][:80] for row in failed[:MAX_NAMED]],
        "failed": len(failed),
        "failingURL": failed[0]["url"] if failed else "",
        "finishedAt": "" if running else max(row["ended"] for row in counted),
    }


def commit_status(args: list[str]) -> int:
    """`--commit-ci PROJECT SESSION`: print what CI says of the session's work, if anything.

    Prints `none` when GitHub has no checks for it (yet), nothing when there is nothing pushed
    or nobody to ask. Exits 1 when it could not tell.
    """
    if len(args) != 2 or not re.fullmatch(r"[\w-]{1,80}", args[1]):
        return 2
    project = Path(args[0])
    if not project.is_absolute():
        return 2
    try:
        if not Path.cwd().samefile(project) or not is_folder_trusted(project):
            return 1
        directory = session_root() / args[1]
        record = session_changes.load(directory) or {}
        checks = _Checks(project)
        origin = checks.github_origin(required=False)
        if not origin:
            return 0
        # Another repository's checks need that project's own trust and account.
        trees = [
            tree
            for tree in [record, *(record.get("worktrees") or [])]
            if (main := tree.get("main")) and Path(main).exists() and project.samefile(main)
        ]
        # Its own worktrees' logs know better what became of the commits made there.
        own = {tree["root"] for tree in trees if "root" in tree}
        made = session_commits.latest(directory, project, without=own)
        if made and _made(checks, made):
            trees.append(made)
        newest = max(reversed(trees), key=lambda tree: _made(checks, tree), default={})
        shas = [sha for sha in candidates(checks, newest) if _SHA.fullmatch(sha)]
        if not shas:
            return 0
        login = _select_account(checks, project_policy(project))
        owner, name = origin.split("/")
        aliases = " ".join(f'c{n}: object(oid:"{s}") {{ ...Checks }}' for n, s in enumerate(shas))
        query = (
            "query($owner:String!, $name:String!) { viewer { login } "
            f"repository(owner:$owner, name:$name) {{ nameWithOwner {aliases} }} }}{_CHECKS}"
        )
        fields = {"query": query, "owner": owner, "name": name}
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
        for index, sha in enumerate(shas):
            rollup = (found[f"c{index}"] or {}).get("statusCheckRollup")
            if rollup and (said := verdict(rollup["contexts"]["nodes"])):
                said["url"] = f"https://github.com/{origin}/commit/{sha}/checks"
                if not said["failingURL"].startswith(f"https://github.com/{origin}/"):
                    said["failingURL"] = said["url"]
                print(json.dumps({"sha": sha, **said}))
                return 0
        print(json.dumps({"none": shas[0]}))
    except _Blocked, OSError, KeyError, IndexError, TypeError, ValueError, AttributeError:
        return 1
    return 0
