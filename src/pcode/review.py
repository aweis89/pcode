"""On-demand work projections and revision-bound actions for the native Inbox.

The app supplies a session ID, policy and (for actions) the revision it showed.
Never accept a checkout, target ref, PR number or executable action from a card.
"""

import hashlib
import json
import re
import subprocess
import time
from dataclasses import dataclass, replace
from pathlib import Path

from pcode import deliveries
from pcode.board_evidence import Evidence, evidence
from pcode.board_git import (
    _Blocked,
    _Checks,
    _LandedGate,
    _Pending,
    _Unverified,
    completion_reason,
)
from pcode.review_github import GitHubDelivery, NoPullRequest, check_viewer, github_project
from pcode.review_local import LocalDelivery, base_oid, origin_id, resolve_change
from pcode.review_policy import mode_for
from pcode.review_types import Change, Delivery, Work
from pcode.tasks import TaskStore

_MAX_PATCH = 512 * 1024


@dataclass(frozen=True)
class Projection:
    work: Work
    change: Change | None = None
    can_accept: bool = False
    # The baseline and its tip when delivery was verified without a reviewable range.
    landed: tuple[str, str] = ("", "")

    def snapshot(self, sid: str, policy: dict[str, object]) -> dict[str, object]:
        change, work = self.change, self.work
        row = {
            "sessionID": sid,
            "source": work.source,
            "status": work.status,
            "reason": work.reason,
            "canMerge": work.can_merge,
            "canAccept": self.can_accept,
            "branch": change.branch if change else "",
            "head": change.head if change else "",
            "base": change.base if change else self.landed[0],
            "baseOID": change.base_oid if change else "",
            "url": work.url,
            "number": work.number,
            "title": work.title,
            "checks": work.checks,
            "reviews": work.reviews,
            "viewer": work.viewer,
            "prAuthor": work.pr_author,
            "prState": work.pr_state,
            "prDraft": work.pr_draft,
            "remoteBaseOID": work.remote_base_oid,
        }
        if change:
            # Unlike the click revision this survives a moving baseline and CI
            # transitions. A receipt can clear a review hold, never a delivery gate.
            identity = [
                sid,
                change.evidence.revision,
                policy,
                change.head,
                change.diff_base,
                change.base,
                work.source,
                work.url,
                work.number,
                work.viewer,
            ]
            if work.origin_id:
                identity.append(work.origin_id)
            row["deliveryID"] = hashlib.sha256(
                json.dumps(identity, sort_keys=True).encode()
            ).hexdigest()
        # A stale-click guard, not a credential. Bind the user's decision to the
        # exact turn, policy, Git range, provider and available action.
        key = [
            row,
            policy,
            change.evidence.revision if change else "",
            change.diff_base if change else "",
        ]
        row["revision"] = hashlib.sha256(json.dumps(key, sort_keys=True).encode()).hexdigest()
        return row


def _inspect(checks: _Checks, sid: str, session: Evidence, policy: dict[str, object]) -> Projection:
    requirement = policy.get("requirement")
    mode = policy["review"]
    if requirement == "manual" and mode == "automatic":
        return Projection(Work("manual", "Manual completion"))
    if not session.commits and not session.merge_candidates and not session.integrations:
        if session.read_only and not session.paths and policy.get("readOnly") is True:
            return Projection(Work("done", "Read-only session"))
        if session.paths:
            if mode == "automatic" and requirement == "merged":
                # Resolve for its dirty/undelivered checks only. Without any receipt
                # it cannot yield an actionable range.
                resolve_change(checks, sid, session, policy)
            elif mode == "automatic":
                paths = set(session.paths)
                if any(not p or Path(p).is_absolute() or ".." in Path(p).parts for p in paths):
                    raise _Blocked("Invalid session path")
                checks.verify_workspace(session.workspace, [], paths, session.unscoped)
            return Projection(Work("blocked", "Commit the session changes before review"))
        # An unknown tool isn't proof of either a clean investigation or a change.
        # Keep the manual Board decision without generating a spurious alert.
        return Projection(Work("manual", "No verified session commits"))

    if mode == "automatic" and requirement in ("committed", "pushed"):
        # A failed push/CI gate is not a request to merge into the baseline.
        origin = origin_id(checks, policy)
        try:
            commits = session.commits + [
                c for c in checks.integrated(session.integrations) if c not in session.commits
            ]
            if not commits:
                raise _Blocked("No verified session commits")
            checks.clean_others(session.others)
            reason = checks.check(
                session.workspace, commits, set(session.paths), policy, session.unscoped
            )
            work = Work("done", reason, "local")
        except _Unverified:
            raise
        except _Pending as exc:
            work = Work("waiting", str(exc), "local")
        except _Blocked as exc:
            work = Work("blocked", str(exc), "local")
        return _with_range(checks, sid, session, policy, work, origin)
    if mode == "automatic" and requirement == "merged":
        origin = origin_id(checks, policy)
        reason = completion_reason(
            checks.project,
            session.workspace,
            session.commits,
            session.paths,
            policy,
            unscoped=session.unscoped,
            session_id=sid,
            merge_candidates=session.merge_candidates,
            withdrawn=session.withdrawn,
            start_commit=session.start_commit,
            report_gates=True,
            integrations=session.integrations,
            others=session.others,
        )
        if reason:
            return _with_range(checks, sid, session, policy, Work("done", reason, "local"), origin)

    change = resolve_change(checks, sid, session, policy)
    if requirement == "pr" and mode == "local":
        return Projection(
            Work("blocked", "Select PR review or change the PR completion target"), change
        )
    requires_pr = mode == "pullRequest" or requirement == "pr"
    if requires_pr or (mode == "automatic" and github_project(checks)):
        try:
            work = GitHubDelivery().inspect(checks, change, policy)
        except NoPullRequest:
            if requires_pr:
                return Projection(
                    Work("blocked", f"No matching PR into {change.base}", "pullRequest"), change
                )
        except _Blocked as exc:
            return Projection(Work("blocked", str(exc), "pullRequest"), change)
        else:
            return _gate(change, work, mode)
    work = LocalDelivery().inspect(checks, change, policy)
    return _gate(change, work, mode)


def _inspect_landed(
    checks: _Checks, sid: str, session: Evidence, policy: dict[str, object]
) -> Projection:
    """Fall back to the baseline's record of merging the session's branch."""
    unverified: _Unverified | None = None
    projection = None
    try:
        projection = _inspect(checks, sid, session, policy)
        if projection.work.status != "manual":
            return projection
    except _Unverified as exc:
        unverified = exc
    if policy["review"] == "automatic" and policy.get("requirement") == "merged":
        origin = origin_id(checks, policy)
        try:
            reason = checks.session_landed(sid, session, policy)
        except _LandedGate as exc:
            if isinstance(exc.__cause__, _Pending):
                raise _Pending(str(exc)) from exc
            raise
        if reason:
            return _with_range(checks, sid, session, policy, Work("done", reason, "local"), origin)
    if projection is None:
        assert unverified is not None
        raise unverified
    return projection


def _with_range(
    checks: _Checks, sid: str, session: Evidence, policy: dict[str, object], work: Work, origin: str
) -> Projection:
    # An already verified target doesn't depend on being able to reconstruct
    # the full review diff (e.g. a shared checkout with interleaved commits).
    try:
        change = resolve_change(checks, sid, session, policy)
    except _Blocked:
        change = None
    # Even without a reviewable diff, never attest to a different remote than
    # the one that passed the push or CI check.
    if origin != origin_id(checks, policy):
        raise _Blocked("Origin changed while verifying delivery; refresh before completing")
    landed = ("", "")
    if change is None and policy.get("requirement") == "merged":
        base = checks.baseline(str(policy.get("baseline", "auto")), session.workspace)
        landed = base, base_oid(checks, base)
    return Projection(replace(work, origin_id=origin), change, landed=landed)


def _gate(change: Change, work: Work, mode: object) -> Projection:
    if mode != "automatic" and work.status == "done":
        # Someone may have shipped externally. Never merge it a second time or
        # represent an external delivery as the human's review.
        if change.diff_base == change.head:
            return Projection(
                replace(
                    work,
                    status="blocked",
                    reason="Cannot isolate the session diff; review manually",
                ),
                change,
            )
        return Projection(replace(work, status="review", can_merge=False), change, can_accept=True)
    return Projection(work, change)


def _policy(raw: dict[str, object], sid: str) -> dict[str, object]:
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", sid):
        raise _Blocked("Invalid session")
    policy = dict(raw, review=mode_for(raw, sid))
    policy.pop("overrides", None)
    if policy["review"] == "invalid":
        raise _Blocked("Check the saved review policy before completing")
    if policy.get("requirement") not in ("committed", "pushed", "merged", "pr", "manual"):
        raise _Blocked("Unknown completion policy")
    if any(
        not isinstance(policy.get(k, False), bool) for k in ("requirePush", "requireCI", "readOnly")
    ):
        raise _Blocked("Invalid completion policy")
    return policy


def _check_policy(path: Path, sid: str, policy: dict[str, object], *, required: bool) -> bool:
    """The client snapshot alone cannot authorize a stale action after a policy edit."""
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        if not required:  # Legacy projects may never have written a policy.
            return False
        raise _Blocked("Review policy disappeared; refresh before completing") from None
    except OSError, ValueError, RecursionError:
        raise _Blocked("Could not verify the saved review policy") from None
    if not isinstance(raw, dict) or _policy(raw, sid) != policy:
        raise _Blocked("Review policy changed; refresh before completing")
    return True


def _delivered_since(session: Evidence) -> bool:
    """Nothing new since the last delivered change: follow-up questions, not work."""
    return not (
        session.commits or session.paths or session.merge_candidates or session.integrations
    )


def _follow_up_only(session: Evidence) -> bool:
    """Later turns only read and talked: shell or unknown tools may have changed files."""
    return _delivered_since(session) and session.read_only and not session.unscoped


def _still_delivered(entry: dict, policy: dict[str, object], checks: _Checks) -> bool:
    """Cheap recheck of a receipt: same policy, and local work still on its baseline."""
    if entry.get("policy", policy) != policy:
        return False
    row = entry["row"]
    if policy.get("requirement", "merged") != "merged" or row.get("source") != "local":
        return True
    try:
        base = checks.git("rev-parse", "--verify", f"refs/heads/{row.get('base')}^{{commit}}")
        # A squash never puts the session's own head on the baseline. The baseline
        # it was verified against outlives the worktree and its reflog.
        known = [str(oid) for oid in (row.get("head"), entry["landed"]) if oid]
        return any(checks.contains(base, [oid]) for oid in known)
    except _Blocked:
        return False


def _evidence(checks: _Checks, sid: str, since: str, start: str | None) -> Evidence | None:
    session = evidence(checks.project, sid, since, start)
    if session is None:
        return None
    commits = checks.own_commits(sid, session.workspace, session.commits, session.turns)
    return replace(session, commits=commits)


def _current(checks: _Checks, sid: str, entries: list[dict]) -> tuple[Evidence | None, str]:
    since, start = deliveries.checkpoint(entries)
    return _evidence(checks, sid, since, start), since


def inspect(
    checks: _Checks, sid: str, policy: dict[str, object], session: Evidence | None
) -> Projection:
    """Inspect evidence the caller read, from the right delivery checkpoint."""
    if session is None:
        return Projection(Work("manual", "Session not ready or evidence unavailable"))
    try:
        return _inspect_landed(checks, sid, session, policy)
    except _Unverified as exc:
        # An explicit human review hold must remain visible and fail closed.
        if policy["review"] == "automatic":
            return Projection(Work("unverified", str(exc), "local"))
        return Projection(Work("blocked", str(exc)))
    except _Pending as exc:
        return Projection(Work("waiting", str(exc), "local"))
    except _Blocked as exc:
        return Projection(Work("blocked", str(exc)))


def _detail(checks: _Checks, change: Change, since: str) -> dict[str, object]:
    start = change.diff_base
    if re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", since) and since != change.head:
        try:
            if checks.contains(change.head, [since]) and checks.contains(since, [start]):
                start = since
        except _Blocked:
            pass  # Checkpoint was rewritten or garbage collected: show the whole change.
    args = (
        "--no-ext-diff",
        "--no-textconv",
        "--no-color",
        "--no-renames",
        "--ignore-submodules=none",
        start,
        change.head,
        "--",
    )
    # Binary placeholders and gitlink OIDs aren't reviewable contents. Inspect
    # machine-readable metadata, not localized messages in a rendered patch.
    stat = checks.git("diff", "--raw", "--numstat", "-z", *args).split("\0")
    i = 0
    while i < len(stat) and stat[i].startswith(":"):
        if "160000" in stat[i][1:].split()[:2]:
            raise _Blocked("Review submodule changes outside Pcode.")
        i += 2  # --no-renames: one raw record and one NUL-terminated path.
    if any(record.startswith("-\t-\t") for record in stat[i:]):
        raise _Blocked("Review binary changes outside Pcode.")
    patch = checks.git("diff", "--src-prefix=a/", "--dst-prefix=b/", *args)
    return {
        "patch": patch[:_MAX_PATCH],
        "truncated": len(patch) > _MAX_PATCH,
        "since": since if start == since and start != change.diff_base else "",
    }


def perform(
    project: Path,
    raw: dict[str, object],
    action: str,
    sid: str,
    expected: str = "",
    since: str = "",
    *,
    viewer: str = "",
    facts: dict[tuple[object, ...], str] | None = None,
) -> dict[str, object]:
    policy = _policy(raw, sid)
    checks = _Checks(project, facts)
    entries = deliveries.load(sid)
    if action == "receipt":
        # A completed review is a historical receipt. The baseline may have
        # advanced, and a fresh probe would ask for human review all over again.
        # Reconstruct only the recorded session head, never a client-supplied ref.
        session, _ = _current(checks, sid, entries)
        for index, entry in enumerate(entries):
            if entry["row"].get("head") == expected:
                start = deliveries.checkpoint(entries[:index])[1]
                session = _evidence(checks, sid, entry["since"], start)
                break
        if session is None:
            raise _Blocked("This session is no longer available for inspection.")
        change = resolve_change(checks, sid, session, policy)
        if change.head != expected:
            raise _Blocked("The session has changed since this delivery.")
        return _detail(checks, change, since)
    session, mark = _current(checks, sid, entries)
    if entries and session is not None and _delivered_since(session):
        last = entries[-1]
        quiet = _follow_up_only(session) or last.get("through") == session.revision
        if quiet and _still_delivered(last, policy, checks):
            # The last change stays delivered. There is nothing to act on.
            if action != "probe":
                raise _Blocked("This work is not ready to complete")
            row = dict(entries[-1]["row"])
            row["changes"] = deliveries.history(entries[:-1])
            return row
        # Later turns ran tools, or the policy or baseline moved: verify the
        # delivered change again, including everything since, from its start.
        entries = entries[:-1]
        session, mark = _current(checks, sid, entries)
        reinspected = True
    else:
        reinspected = False
    current = inspect(checks, sid, policy, session)
    if reinspected and current.can_accept and current.work.status == "review":
        # Already accepted when it was delivered: a review hold doesn't apply twice.
        current = replace(current, work=replace(current.work, status="done"), can_accept=False)
    row = _annotate(current.snapshot(sid, policy), sid, session, mark, entries)
    if action == "probe":
        return _remember(row, sid, current, session, mark, policy)
    if action == "finish":
        check_viewer(viewer, current.work.viewer)
    if expected != row["revision"]:
        raise _Blocked("This work changed. Refresh and review the latest revision.")
    change, work = current.change, current.work
    if action == "detail":
        if change is None:
            return {"patch": "", "truncated": False, "since": ""}
        return _detail(checks, change, since)
    if action != "finish" or change is None or work.status != "review":
        raise _Blocked("This work is not ready to complete")
    policy_path = TaskStore(project).directory / ".review-policy.json"
    persisted = _check_policy(policy_path, sid, policy, required=False)

    def validate() -> None:
        # Run after the provider's potentially slow checks, under the local
        # operation locks where applicable, immediately before the write.
        if _current(_Checks(project), sid, entries)[0] != change.evidence:
            raise _Blocked("Session changed; refresh before completing")
        _check_policy(policy_path, sid, policy, required=persisted)

    detail = _detail(checks, change, "")
    if not detail["patch"] or detail["truncated"]:
        raise _Blocked("The full change is unavailable. Review outside Pcode.")
    if current.can_accept:
        validate()
        if work.source == "local" and work.origin_id != origin_id(checks, policy):
            raise _Blocked("Origin changed; refresh before completing")
        return Projection(replace(work, status="done"), change).snapshot(sid, policy)
    if not work.can_merge or work.source not in ("local", "pullRequest"):
        raise _Blocked("This work is not ready to merge")
    provider: Delivery = GitHubDelivery() if work.source == "pullRequest" else LocalDelivery()
    provider.merge(checks, change, work, policy, validate)
    # Re-read the same provider, not automatic routing: a concurrent local
    # fast-forward must not replace the PR receipt or skip its post-merge CI.
    submitted = "Merge submitted. Refresh to verify delivery before taking another action."
    try:
        validate()
        fresh = _Checks(project)
        landed = resolve_change(fresh, sid, change.evidence, policy)
        result = provider.inspect(fresh, landed, policy)
        updated = _annotate(
            Projection(result, landed).snapshot(sid, policy), sid, session, mark, entries
        )
    except _Blocked, OSError, ValueError, TypeError, subprocess.SubprocessError:
        raise _Blocked(submitted) from None
    if (
        updated.get("deliveryID") != row["deliveryID"]
        or result.can_merge
        or result.status not in ("done", "waiting", "blocked")
    ):
        raise _Blocked(submitted)
    return _remember(updated, sid, Projection(result, landed), session, mark, policy)


def _annotate(
    row: dict[str, object], sid: str, session: Evidence | None, since: str, entries: list[dict]
) -> dict[str, object]:
    """Identify the change within its session, after the click revision is bound."""
    row["changeID"] = deliveries.change_id(sid, since)
    row["paths"] = list(session.paths[:200]) if session else []
    row["changes"] = deliveries.history(entries)
    return row


def _remember(
    row: dict[str, object],
    sid: str,
    current: Projection,
    session: Evidence | None,
    since: str,
    policy: dict[str, object],
) -> dict[str, object]:
    # Only a delivered change is a checkpoint; a read-only result depends on policy.
    if row["status"] == "done" and session is not None and not _delivered_since(session):
        change = current.change
        deliveries.reverify(sid, since, policy, row, through=session.revision)
        deliveries.record(
            sid,
            row,
            since=since,
            revision=session.revision,
            landed=change.base_oid if change else current.landed[1],
            policy=policy,
        )
    return row


def main(args: list[str]) -> int:
    if len(args) < 4:
        return 2
    root, raw, action, *items = args
    try:
        policy = json.loads(raw)
    except ValueError:
        return 2
    if not isinstance(policy, dict) or (action != "probe" and len(items) not in (2, 3)):
        return 2
    deadline = time.monotonic() + 20
    facts: dict[tuple[object, ...], str] = {}
    for sid in items if action == "probe" else items[:1]:
        try:
            if action == "probe":
                result = perform(Path(root), policy, action, sid, facts=facts)
            elif action == "finish":
                viewer = items[2] if len(items) == 3 else ""
                result = perform(Path(root), policy, action, sid, items[1], viewer=viewer)
            else:
                result = perform(Path(root), policy, action, sid, *items[1:])
        except _Blocked as exc:
            result = {"error": str(exc)}
        except OSError, ValueError, TypeError, subprocess.SubprocessError:
            result = {"error": "Could not verify session work. Refresh to try again."}
        print(json.dumps(result), flush=True)
        if time.monotonic() >= deadline:
            break
    return 0
