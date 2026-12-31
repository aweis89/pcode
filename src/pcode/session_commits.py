"""The commits a session's own commands made, saved with it as those commands finish.

A session's own worktree has a HEAD log that names its commits (`session_changes`). In a
shared checkout the log has everyone's: other sessions', and the user's. So a commit is only
saved here when the log says that it was made while one of the session's commands ran, and
that command shows that it made it:

- the log has the random action that only this command was given (`change_events`), or
- the command printed it, as `git commit` does: `[main 1a2b3c4] Fix the thing`, or
- it runs `git commit`, and has the commit's subject in it.

Anything else is left out, such as a commit made by a script. For CI on pushed work
(`commit_ci`), where nothing is better than what CI says of somebody else's commit.
"""

import json
import logging
import re
import subprocess
import threading
import time
from pathlib import Path
from typing import TYPE_CHECKING

from pcode import session_prs, worktree

if TYPE_CHECKING:
    from pcode.jobs import Job

FILE = "commits.jsonl"
MAX_LOG = 256 * 1024
# "wip" is anyone's: a subject this short does not tell whose commit it is.
MIN_SUBJECT = 10

# Cheap, and only to leave most commands alone.
_COULD_COMMIT = re.compile(r"\bgit\b.*\b(?:commit|cherry-pick|revert|push)\b", re.S)
_ARGUMENT = r"""(?:"[^"]*"|'[^']*'|[^\s"';&|])+"""
_OPTIONS = rf"(?:\s+-[cC]\s+{_ARGUMENT}|\s+-{_ARGUMENT})*"
_COMMITS = re.compile(rf"\bgit{_OPTIONS}\s+commit(?![\w-])")
_PUSHES = re.compile(rf"\bgit{_OPTIONS}\s+push(?![\w-])")
_PRINTED = re.compile(r"^\[[^\]\n]+ ([0-9a-f]{4,64})\] ", re.M)
_ERRORS = (OSError, ValueError, subprocess.SubprocessError, worktree.WorktreeError)
_log = logging.getLogger(__name__)


def owner(command: str) -> Path | None:
    """The session directory to save to if `command` could commit or push."""
    return session_prs.session_directory() if _COULD_COMMIT.search(command) else None


def record_in_background(job: Job) -> threading.Thread:
    """Not a daemon: a one-shot run can exit right after its last command."""
    thread = threading.Thread(target=record, args=(job,), name="session-commits")
    thread.start()
    return thread


def record(job: Job) -> None:
    """Save the commits a finished job made, and that it pushed. Best effort."""
    directory = job.commits
    try:
        if directory is None or directory.is_symlink() or not directory.is_dir():
            return
        rows = _made(job)
        # Says nothing of what was pushed, only that it is time to look again.
        if _PUSHES.search(job.command) and (rows or (directory / FILE).exists()):
            rows.append({"pushed": job.ended_at or time.time()})
        for row in rows:
            session_prs.append(directory / FILE, row)
    except Exception as error:  # noqa: BLE001 - a finished command must not fail over this.
        _log.debug("commits not recorded: %s", error)


def latest(directory: Path, project: Path, *, without: set[str]) -> dict | None:
    """The newest commit saved for a session in `project`, as a record of the checkout it was
    made in. Not one made in the checkouts `without`, which have records of their own."""
    try:
        lines = (directory / FILE).read_text().splitlines()
    except OSError, ValueError:
        return None
    for line in reversed(lines):
        try:
            row = json.loads(line)
            found = {key: str(row[key]) for key in ("root", "main", "branch", "base")}
            commits = [str(row["commit"])]
            if found["root"] in without or not project.samefile(found["main"]):
                continue
        except OSError, ValueError, KeyError, TypeError:
            continue
        return found | {"commits": commits, "shared": True}
    return None


def _made(job: Job) -> list[dict]:
    from pcode.own_worktrees import _ELSEWHERE  # Not at startup: these need the session store.
    from pcode.session_changes import _git

    if job.cwd is None:
        return []
    marker = job.receipt.marker if job.receipt else ""
    printed = _PRINTED.findall(session_prs._output(job.output_path))
    # As the shell reads it: `\"` and `\$` are a quote and a dollar sign in the subject.
    said = job.command.replace("\\", "") if _COMMITS.search(job.command) else ""
    if not (marker or printed or said):
        return []
    rows = []
    seen = set()
    for place in dict.fromkeys([".", *_ELSEWHERE.findall(job.command)]):
        cwd = job.cwd / Path(place).expanduser()
        if not cwd.is_dir():
            continue
        try:
            top = Path(_git(cwd, "rev-parse", "--show-toplevel").decode().rstrip("\n")).resolve()
            if top in seen:
                continue
            seen.add(top)
            commits = _proven(top, job, marker, printed, said)
            if not commits:
                continue
            linked = worktree.describe(top)
            main = linked.main if linked else top
            branch = _git(top, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
            base = _git(main, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
            where = {
                "root": str(top),
                "main": str(main),
                "branch": branch.decode().strip(),
                "base": base.decode().strip(),
            }
            rows += [{"commit": commit, **where} for commit in commits]
        except _ERRORS as error:
            _log.debug("commits in %s not read: %s", top if seen else cwd, error)
    return rows


def _proven(top: Path, job: Job, marker: str, printed: list[str], said: str) -> list[str]:
    """The commits made in the checkout `top` while `job` ran that it shows to be its own."""
    from pcode.session_changes import _CREATES, _entries, _git, _head_log

    log = _head_log(top)
    if log is None or not log.is_file():
        return []
    with log.open("rb") as stream:
        stream.seek(max(0, log.stat().st_size - MAX_LOG))
        text = stream.read().decode("utf-8", "replace")
    ended = job.ended_at or time.time()
    # A reflog's time has whole seconds only.
    meanwhile = [
        (new, action)
        for _, new, when, action in _entries(text)
        if int(job.started_at) <= when <= ended and _CREATES.match(action)
    ]
    by_subject: dict[str, set[str]] = {}
    subjects: dict[str, str] = {}
    for commit in dict.fromkeys(new for new, _ in meanwhile) if said else ():
        shown = _git(top, "show", "-s", "--format=%an%x00%ae%x00%at%x00%s", commit, check=False)
        author, _, subject = shown.decode("utf-8", "replace").strip().rpartition("\0")
        if len(subject) >= MIN_SUBJECT and subject.replace("\\", "") in said:
            subjects[commit] = subject
            by_subject.setdefault(subject, set()).add(author)
    return [
        new
        for new, action in dict(meanwhile).items()
        if (marker and action.startswith(marker + ": "))
        or any(new.startswith(short) for short in printed)
        # Two with one subject: another session's too, unless one is the other, amended.
        or len(by_subject.get(subjects.get(new, ""), ())) == 1
    ]
