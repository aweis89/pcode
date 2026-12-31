"""The commits a session's own commands made, saved with it as those commands finish.

A session's own worktree has a HEAD log that names its commits (`session_changes`). In a
shared checkout the log has everyone's: other sessions', and the user's. So a commit is only
saved here when the log says that it was made while one of the session's commands ran, and
that command shows that it made it:

- the log has the random action that only this command was given (`change_events`), or
- it runs `git commit` or the like, and printed it as that does: `[main 1a2b3c4] Fix it`, or
- it runs `git commit` with a message that has just this subject.

Anything else is left out, such as a commit made by a script. For CI on pushed work
(`commit_ci`), where nothing is better than what CI says of somebody else's commit.
"""

import json
import logging
import re
import subprocess
import threading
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
_GIT = re.compile(r"\bgit\b")
_VERB = re.compile(r"\b(?:commit|cherry-pick|revert|push)\b")
_ARGUMENT = r"""(?:"(?:\\.|[^"\\])*"|'[^']*'|\\.|[^\s"'\\;&|<>()])+"""
_OPTIONS = rf"(?:\s+-[cC]\s+{_ARGUMENT}|\s+-(?![cC]\s){_ARGUMENT})*"
_COMMITS = re.compile(rf"\bgit{_OPTIONS}\s+commit(?![\w-])", re.S)
_MAKES = re.compile(rf"\bgit{_OPTIONS}\s+(?:commit|cherry-pick|revert)(?![\w-])", re.S)
_PUSHES = re.compile(rf"\bgit{_OPTIONS}\s+push(?![\w-])", re.S)
_NEXT = re.compile(rf"(?:[ \t]|\\\n)+({_ARGUMENT})", re.S)
_MESSAGE = re.compile(r"(?:-[a-zA-Z]*m|--message(?:=|$))(.*)", re.S)
_STDIN = re.compile(r"-|-[a-zA-Z]*F-|--file=-")
_HEREDOC = re.compile(r"""\s*<<-?\s*(["']?)(\w+)\1[^\n]*\n(.*?)\n\s*\2\b""", re.S)
_QUOTED = re.compile(r"""\"((?:\\.|[^"\\])*)\"|'([^']*)'|\\(.)|([^"'\\]+)""", re.S)
_PRINTED = re.compile(r"^\[[^\]\n]+ ([0-9a-f]{4,64})\] ", re.M)
_ERRORS = (OSError, ValueError, subprocess.SubprocessError, worktree.WorktreeError)
_log = logging.getLogger(__name__)


def owner(command: str) -> Path | None:
    """The session directory to save to if `command` could commit or push."""
    git = _GIT.search(command)
    return session_prs.session_directory() if git and _VERB.search(command, git.end()) else None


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
        if job.ended_at is None:
            return  # Killed with nobody there to see when: later commits could be anyone's.
        rows = _made(job)
        # Says nothing of what was pushed, only that it is time to look again.
        if _PUSHES.search(job.command) and (rows or (directory / FILE).exists()):
            rows.append({"pushed": job.ended_at})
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
    newest, at = None, -1
    # Saved as commands end, and one that went on to watch CI ends long after its commit.
    for line in lines:
        try:
            row = json.loads(line)
            found = {key: str(row[key]) for key in ("root", "main", "branch", "base")}
            found |= {"commits": [str(row["commit"])], "shared": True}
            made = int(row["at"])
            if made < at or found["root"] in without or not project.samefile(found["main"]):
                continue
        except OSError, ValueError, KeyError, TypeError:
            continue
        newest, at = found, made
    return newest


def _subjects(command: str) -> set[str]:
    """The subjects of the messages that the command's own `git commit`s are given."""
    found = set()
    for commit in _COMMITS.finditer(command):
        at, wanted, text, message = commit.end(), False, "", None
        while argument := _NEXT.match(command, at):
            start, at, text = argument.start(1), argument.end(), argument[1]
            if wanted:
                message = text
                break
            if given := _MESSAGE.fullmatch(text):
                message, wanted = given[1] or None, not given[1]
                if message:
                    break
        if message and '"$(cat <<' in text:
            # Its quotes don't end where they seem to.
            heredoc = _HEREDOC.match(command, command.index("<<", start))
        elif message is None and _STDIN.fullmatch(text):
            heredoc = _HEREDOC.match(command, at)
        else:
            heredoc = None
        if heredoc:
            message = heredoc[3]
        elif message is None:
            continue
        else:
            message = _QUOTED.sub(_unquoted, message)
        # As Git has it: the first paragraph, in one line.
        paragraph = re.split(r"\n\s*\n", message.strip(), maxsplit=1)[0]
        found.add(" ".join(line.strip() for line in paragraph.split("\n")))
    return found


def _unquoted(part: re.Match[str]) -> str:
    double, single, escaped, plain = part.groups()
    if double is not None:
        return re.sub(r'\\(["$`\\])', r"\1", double)
    return next(text for text in (single, escaped, plain) if text is not None)


def _made(job: Job) -> list[dict]:
    from pcode.own_worktrees import _ELSEWHERE  # Not at startup: these need the session store.
    from pcode.session_changes import _git

    if job.cwd is None:
        return []
    marker = job.receipt.marker if job.receipt else ""
    # Another command can print somebody else's, such as their log.
    printed = (
        _PRINTED.findall(session_prs._output(job.output_path)) if _MAKES.search(job.command) else []
    )
    said = _subjects(job.command)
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
            rows += [{"commit": commit, "at": at, **where} for commit, at in commits]
        except _ERRORS as error:
            _log.debug("commits in %s not read: %s", top if seen else cwd, error)
    return rows


def _proven(
    top: Path, job: Job, marker: str, printed: list[str], said: set[str]
) -> list[tuple[str, int]]:
    """The commits made in the checkout `top` while `job` ran that it shows to be its own, and
    when each was."""
    from pcode.session_changes import _CREATES, _entries, _git, _head_log

    log = _head_log(top)
    if log is None or not log.is_file():
        return []
    with log.open("rb") as stream:
        stream.seek(max(0, log.stat().st_size - MAX_LOG))
        text = stream.read().decode("utf-8", "replace")
    # A reflog's time has whole seconds only.
    meanwhile = {
        new: (when, action)
        for _, new, when, action in _entries(text)
        if int(job.started_at) <= when <= job.ended_at and _CREATES.match(action)
    }
    by_subject: dict[str, set[str]] = {}
    subjects: dict[str, str] = {}
    for commit in meanwhile if said else ():
        shown = _git(top, "show", "-s", "--format=%an%x00%ae%x00%at%x00%s", commit, check=False)
        author, _, subject = shown.decode("utf-8", "replace").strip().rpartition("\0")
        if len(subject) >= MIN_SUBJECT and subject in said:
            subjects[commit] = subject
            by_subject.setdefault(subject, set()).add(author)
    return [
        (new, when)
        for new, (when, action) in meanwhile.items()
        if (marker and action.startswith(marker + ": "))
        or any(new.startswith(short) for short in printed)
        # Two with one subject: another session's too, unless one is the other, amended.
        or len(by_subject.get(subjects.get(new, ""), ())) == 1
    ]
