"""Resolve a session's Git range and land an explicitly reviewed local change."""

import hashlib
import os
import re
from collections.abc import Callable
from dataclasses import replace
from pathlib import Path

from pcode import task_worktrees as tasks
from pcode import worktree
from pcode.board_evidence import Evidence
from pcode.board_git import _Blocked, _Checks, _Pending, _Unverified
from pcode.review_types import Change, Work
from pcode.session_paths import workspace_present


def _branch(checks: _Checks, cwd: Path) -> str:
    ref = checks.git("rev-parse", "--symbolic-full-name", "HEAD", cwd=cwd)
    return ref.removeprefix("refs/heads/") if ref.startswith("refs/heads/") else ""


def base_oid(checks: _Checks, base: str) -> str:
    try:
        return checks.git("rev-parse", "--verify", f"refs/heads/{base}^{{commit}}")
    except _Blocked as exc:
        raise _Blocked(f"Check that baseline branch {base} exists locally") from exc


def _landed_base(checks: _Checks, verified: list[str]) -> str:
    # A session may span unrelated commits in a shared checkout. Never present
    # those commits as the session's patch, even when all its receipts landed.
    parents = checks.git("show", "-s", "--format=%P", verified[0], "--").split()
    head = verified[-1]
    if not parents:
        return head
    extra = checks.git("rev-list", f"--max-count={len(verified) + 1}", head, "^" + parents[0])
    return parents[0] if set(extra.splitlines()) <= set(verified) else head


def _remote_start(checks: _Checks, evidence: Evidence, base: str) -> list[str]:
    """The commit the session started from, if the remote's `base` already had it.

    A worktree starts from the remote's copy, which the local baseline may not
    have pulled. That much is not the session's work. Whatever reached the
    remote later still is: it would land locally, so the review must show it.
    """
    start = evidence.start_commit
    if not start or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", start):
        return []
    tracked = worktree.tracking_ref(checks.project, base)
    try:
        return [start] if tracked and checks.contains(tracked[1], [start]) else []
    except _Blocked:
        return []  # The commit is gone.


def resolve_change(
    checks: _Checks, session_id: str, evidence: Evidence, policy: dict[str, object]
) -> Change:
    name = policy.get("baseline", "auto")
    if not isinstance(name, str):
        raise _Blocked("Invalid baseline branch")
    if any(not isinstance(policy.get(k, False), bool) for k in ("requireCI", "requirePush")):
        raise _Blocked("Invalid delivery gates")
    workspace = evidence.workspace
    base = checks.baseline(name, workspace)
    tip = base_oid(checks, base)
    paths = set(evidence.paths)
    if any(not p or Path(p).is_absolute() or ".." in Path(p).parts for p in paths):
        raise _Blocked("Invalid session path")
    checks.clean_others(evidence.others)
    commits = evidence.commits.copy()
    commits += [c for c in checks.integrated(evidence.integrations) if c not in commits]
    if paths and evidence.merge_candidates and not workspace_present(workspace):
        merges = checks.session_merges(session_id, evidence.merge_candidates)
        if merges:
            paths.difference_update(evidence.withdrawn)
            if paths:
                commits.extend(merges)
    verified, dedicated = checks.verify_workspace(workspace, commits, paths, evidence.unscoped)
    head = verified[-1]
    if dedicated and dedicated != head:
        if checks.contains(tip, [dedicated]):
            raise _Unverified(
                f"Worktree tip reached {base}, but not all session commits could be verified"
            )
        raise _Unverified("Worktree HEAD differs from the last session commit; review it manually")
    if not checks.contains(head, verified):
        raise _Unverified("Session commits are not all included in the latest session commit")
    branch = ""
    if dedicated or (
        workspace_present(workspace) and checks.git("rev-parse", "HEAD", cwd=workspace) == head
    ):
        branch = _branch(checks, workspace)
    if checks.contains(tip, [head]):
        diff_base = _landed_base(checks, verified)
    else:
        landed = [tip, *_remote_start(checks, evidence, base)]
        try:
            bases = checks.git("merge-base", "--all", head, *landed).splitlines()
        except _Blocked as exc:
            raise _Blocked(f"Cannot verify common history with {base}; check the baseline") from exc
        if len(bases) != 1:
            raise _Blocked("Ambiguous merge base; reconcile the branch manually")
        diff_base = bases[0]
        # Include side parents: a receipt for a merge does not authorize the
        # other branch's outstanding commits. Bound output on long histories.
        pending = checks.git(
            "rev-list", f"--max-count={len(verified) + 1}", head, *("^" + oid for oid in landed)
        )
        if set(pending.splitlines()) - set(verified):
            raise _Unverified("Branch contains commits outside this session; review them manually")
    return Change(session_id, evidence, branch, head, base, tip, diff_base)


def _source(checks: _Checks, change: Change) -> worktree.Worktree:
    workspace = change.evidence.workspace
    if not workspace_present(workspace):
        raise _Blocked(
            "Session worktree was removed; send the session a message to recreate it, then merge"
        )
    # Unlike _Checks, the worktree/task helpers run Git in the ambient environment.
    if any(
        k in os.environ for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
    ):
        raise _Blocked("Unset Git checkout overrides before merging")
    tree = worktree.describe(workspace)
    if not tree or tree.main != Path(checks.git("rev-parse", "--show-toplevel")).resolve():
        raise _Blocked("Local merge requires a dedicated session worktree and the main checkout")
    if not change.branch or tree.branch != change.branch or tree.branch == change.base:
        raise _Blocked("Check out the reviewed session branch before merging")
    owners = worktree.owners_of(tree)
    if owners and change.session_id not in owners:
        raise _Blocked("Worktree belongs to another session")
    if re.fullmatch(r"pcode-[0-9a-f]{8}", tree.branch) and not owners:
        if tree.branch != f"pcode-{change.session_id[:8]}":
            raise _Blocked("Branch belongs to another session")
    return tree


def _ready(checks: _Checks, tree: worktree.Worktree, change: Change) -> None:
    # The task manager creates its storage on construction; keep inspection
    # read-only in repositories where it has never been used.
    common = Path(checks.git("rev-parse", "--path-format=absolute", "--git-common-dir"))
    has_tasks = (common / "pcode-tasks").exists()
    for checkout in (tree, worktree.Worktree(tree.main, change.base, tree.main)):
        tasks._idle(checkout.path)
        if has_tasks:
            if reason := tasks.children_reason(checkout.path):
                raise _Blocked(f"{checkout.branch} {reason}")
            if tasks.task_for(checkout):
                raise _Blocked("Use task integration for an isolated task worktree")
    if _branch(checks, tree.main) != change.base:
        raise _Blocked(f"Check out {change.base} in the main checkout first")
    if checks.git(
        "status",
        "--porcelain",
        "-z",
        "--untracked-files=all",
        "--ignore-submodules=none",
        cwd=tree.main,
    ):
        raise _Blocked("Main checkout has uncommitted changes; commit them first")


def origin_id(checks: _Checks, policy: dict[str, object]) -> str:
    if not (
        policy.get("requirePush")
        or policy.get("requireCI")
        or policy.get("requirement") == "pushed"
    ):
        return ""
    # Resolve the same fetch URL as ls-remote (including insteadOf), without
    # contacting the server. An unconfigured remote resolves to the literal name.
    url = checks.git("ls-remote", "--get-url", "origin")
    return hashlib.sha256(url.encode()).hexdigest()


class LocalDelivery:
    def inspect(self, checks: _Checks, change: Change, policy: dict[str, object]) -> Work:
        origin = origin_id(checks, policy)
        work = self._inspect(checks, change, policy)
        if work.status == "done" and origin != origin_id(checks, policy):
            raise _Blocked("Origin changed while verifying delivery; refresh before completing")
        return replace(work, origin_id=origin)

    def _inspect(self, checks: _Checks, change: Change, policy: dict[str, object]) -> Work:
        landed = False
        try:
            landed = checks.contains(change.base_oid, [change.head])
            if landed and (policy.get("requirePush") or policy.get("requirement") == "pushed"):
                try:
                    checks.pushed([change.head], change.base)
                except _Blocked as exc:
                    raise _Blocked(
                        f"Push to origin/{change.base} not verified. Push or fetch, then refresh."
                    ) from exc
            if policy.get("requireCI"):
                checks.ci(change.base_oid if landed else change.head)
            if landed:
                return Work("done", f"Merged into {change.base}", "local")
            _ready(checks, _source(checks, change), change)
        except _Pending as exc:
            reason = f"Merged into {change.base}; {exc}" if landed else str(exc)
            return Work("waiting", reason, "local")
        except (_Blocked, worktree.WorktreeError, OSError) as exc:
            reason = f"Merged into {change.base}; {exc}" if landed else str(exc)
            return Work("blocked", reason, "local")
        if _changes_nothing(checks, change):
            raise _Unverified(f"Merging into {change.base} would change nothing; review manually")
        if _partly_squashed(checks, change):
            raise _Unverified(
                f"Part of this branch may be squashed into {change.base}; review manually"
            )
        return Work("review", f"Ready to merge into {change.base}", "local", can_merge=True)

    def merge(
        self,
        checks: _Checks,
        change: Change,
        reviewed: Work,
        policy: dict[str, object],
        validate: Callable[[], None],
    ) -> None:
        if reviewed.status != "review" or reviewed.source != "local" or not reviewed.can_merge:
            raise _Blocked("Review the local change before merging")
        try:
            tree = _source(checks, change)
            with (
                tasks.parent_operation(tree.path, tree.main),
                tasks.parent_operation(tree.main, tree.main),
            ):
                current = resolve_change(
                    checks, change.session_id, change.evidence, {"baseline": change.base}
                )
                if current != change or checks.contains(change.base_oid, [change.head]):
                    raise _Blocked("Review target changed; refresh before merging")
                if policy.get("requireCI"):
                    checks.ci(change.head)
                _ready(checks, tree, change)
                target = _target(checks, change)
                if (
                    _branch(checks, tree.path) != change.branch
                    or checks.git("rev-parse", "HEAD", cwd=tree.path) != change.head
                    or _branch(checks, tree.main) != change.base
                    or base_oid(checks, change.base) != change.base_oid
                ):
                    raise _Blocked("Branch changed; refresh the review before merging")
                validate()
                if reviewed.origin_id != origin_id(checks, policy):
                    raise _Blocked("Origin changed; refresh before merging")
                try:
                    checks.git(
                        "merge",
                        "--ff-only",
                        "--no-autostash",
                        "--no-overwrite-ignore",
                        "--no-squash",
                        target,
                        cwd=tree.main,
                    )
                except _Blocked as exc:
                    raise _Blocked(
                        "Merge not confirmed; check the baseline before retrying"
                    ) from exc
        except (worktree.WorktreeError, OSError) as exc:
            raise _Blocked(str(exc)) from exc


def _changes_nothing(checks: _Checks, change: Change) -> bool:
    """Whether a merge would leave the baseline's files alone, e.g. undoing squashed work.

    Merging that would report the undo as delivered without applying it.
    """
    try:
        merged = checks.git(
            "merge-tree", "--write-tree", "--no-messages", change.base_oid, change.head
        )
    except _Blocked:
        return False  # Conflicts are reported when merging.
    return merged == checks.git("rev-parse", f"{change.base_oid}^{{tree}}")


def _partly_squashed(checks: _Checks, change: Change) -> bool:
    """Whether the baseline may have a squash of this branch's earlier commits.

    Git would merge from before that squash, so anything the branch has since
    undone would silently stay, and the review diff could not show it. A squash
    the branch has merged back in is fine. Too much to compare counts as maybe.
    """
    earlier = checks.git(
        "rev-list", "--skip=1", "--max-count=65", change.head, "--not", change.base_oid
    ).splitlines()
    if not earlier:
        return False
    paths = sorted(checks.touched([change.head, *earlier]))
    candidates = checks.git(
        "--literal-pathspecs",
        "log",
        "--max-count=65",
        "--no-merges",
        "--format=%T %P",
        change.base_oid,
        "--not",
        change.head,
        "--",
        *(paths if len(paths) <= 512 else ()),
    ).splitlines()
    if len(candidates) * len(earlier) > 64:
        return True
    return any(checks.squashes(*line.split(), oid) for line in candidates for oid in earlier)


def _target(checks: _Checks, change: Change) -> str:
    """Build a divergent merge off-index. Only ever fast-forward a checkout."""
    if checks.contains(change.head, [change.base_oid]):
        return change.head
    # commit-tree does not run commit hooks. Don't silently skip repository policy.
    hooks = Path(checks.git("rev-parse", "--path-format=absolute", "--git-path", "hooks"))
    for name in ("pre-merge-commit", "prepare-commit-msg", "commit-msg"):
        if os.access(hooks / name, os.X_OK):
            raise _Blocked(f"Merge manually to run the repository's {name} hook")
    try:
        tree = checks.git("merge-tree", "--write-tree", change.base_oid, change.head)
    except _Blocked as exc:
        raise _Blocked("Could not merge cleanly; resolve conflicts in the session first") from exc
    return checks.git(
        "commit-tree",
        tree,
        "-p",
        change.base_oid,
        "-p",
        change.head,
        "-m",
        f"Merge branch '{change.branch}' into {change.base}",
    )
