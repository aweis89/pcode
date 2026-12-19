"""Read-only completion probe for a batch of native board cards."""

import json
import re
import subprocess
import time
from pathlib import Path

from pcode.board_evidence import evidence
from pcode.board_git import completion_reason


def check(project: Path, session_id: str, policy: dict[str, object]) -> str | None:
    if policy.get("requirement") not in ("committed", "pushed", "pr", "merged"):
        return None
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", session_id):
        return None
    session = evidence(project, session_id)
    if session is None:
        return None
    if not session.commits and not session.merge_candidates:
        if session.read_only and not session.paths and policy.get("readOnly") is True:
            return "Read-only session"
        return None
    return completion_reason(
        project,
        session.workspace,
        session.commits,
        session.paths,
        policy,
        unscoped=session.unscoped,
        session_id=session_id,
        merge_candidates=session.merge_candidates,
        withdrawn=session.withdrawn,
        start_commit=session.start_commit,
    )


def main(args: list[str]) -> int:
    project, raw_policy, *ids = args
    policy = json.loads(raw_policy)
    deadline = time.monotonic() + 20
    # Stream each decision so a slow remote cannot starve the rest of the queue.
    for sid in ids:
        try:
            reason = check(Path(project), sid, policy)
        except OSError, ValueError, subprocess.SubprocessError:
            reason = None
        print(json.dumps({sid: reason or ""}), flush=True)
        if time.monotonic() >= deadline:
            break
    return 0
