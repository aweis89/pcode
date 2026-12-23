"""Recover saved PR links, not merge evidence or authorization to act on a PR."""

import json
import os
import re
import shlex
import stat
import sys
from datetime import datetime
from itertools import chain
from pathlib import Path
from typing import NamedTuple

from pcode.board_git import github_repo
from pcode.conversation_tree import side_record
from pcode.sessions import read_info, session_root
from pcode.tasks import parse_task, project_key, task_root
from pcode.tool_display import command_exit_code

_URL = re.compile(
    r"^https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]{0,9})$", re.M
)
_PUSH = re.compile(r"^[ \t]*(?:\*[ \t]+)?\[new branch\][ \t]+\S+ -> \S+[ \t]*$", re.M)
_KEYWORDS = frozenset({"if", "then", "else", "do", "{", "!", "time"})
_HEREDOC = re.compile(r"<<-?\s*(['\"]?)([\w-]+)\1(?=\s|$)")


def _origin(project: Path) -> str | None:
    # Never ask git (or gh) to interpret a project's config. Only accept a
    # direct checkout, one simple origin and no includes or URL rewrites.
    if project.resolve(strict=True) != project:
        return None
    git = os.open(project / ".git", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open("config", os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=git)
    finally:
        os.close(git)
    with os.fdopen(fd, encoding="utf-8") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        config = stream.read(65537)
    if len(config) > 65536 or "\x00" in config:
        return None
    origin = False
    url = None
    for line in config.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line.endswith("\\"):
            return None
        if line.startswith("["):
            if not line.endswith("]") or re.match(r"\[\s*(?:include(?:if)?|url)\b", line, re.I):
                return None
            origin = bool(re.fullmatch(r'\[(?i:remote)\s+"origin"\]', line))
        elif origin:
            key, _, value = line.partition("=")
            if key.strip().lower() == "url":
                if url is not None:
                    return None
                url = value.strip()
    return github_repo(url) if url else None


def _archived(project: Path) -> set[str]:
    # TaskStore resolves the project via Git. Here we already know its key.
    directory = task_root() / project_key(str(project))
    archived = set()
    if directory.is_symlink() or not directory.is_dir():
        return archived
    for path in directory.glob("*.md"):
        if path.is_symlink() or not path.is_file():
            continue
        try:
            task = parse_task(path.read_text(encoding="utf-8"), fallback_id=path.stem)
        except OSError, ValueError:
            continue
        if task.archived:
            archived.add(task.session_id)
    return archived


def _publishes(words: list[str], endpoints: set[str], pushed: bool) -> bool:
    if len(words) < 2 or any(
        w.split("=")[0] in ("--dry-run", "--help", "-h", "--web", "-w") for w in words
    ):
        return False
    if words[:3] == ["gh", "pr", "create"]:
        return True
    if words[:2] == ["gh", "api"] and len(words) > 2:
        if words[2:4] in (["-X", "POST"], ["--method", "POST"]):
            words = words[:2] + words[4:]
        if len(words) < 3:
            return False
        endpoint = words[2]
        if (endpoint if endpoint.startswith("$") else endpoint.lower()) not in endpoints:
            return False
        fields = {
            v.partition("=")[0]
            for k, v in zip(words, words[1:])
            if k in ("-f", "-F", "--field", "--raw-field") and "=" in v
        }
        return {"title", "head", "base"} <= fields and not any(
            w.startswith(("-X", "--method")) for w in words
        )
    if words[1] != "publish":
        return False
    helper = words[0]
    if re.fullmatch(r"\$[A-Za-z_]\w*", helper):
        return pushed or helper.upper() == "$PR"
    return "/" in helper and (pushed or bool(re.search(r"(?:^|[-_/])pr(?:$|[-_./])", helper)))


def _lexer(command: str) -> shlex.shlex | None:
    # Don't mistake heredoc bodies or quoted prose for commands. Parse only
    # simple command boundaries, including a captured result like pr=$(gh ...).
    lines = iter(command.replace("\\\n", "").splitlines())
    script = []
    for line in lines:
        script.append(line)
        if match := _HEREDOC.search(line):
            if not any(body.lstrip("\t") == match[2] for body in lines):
                return None
    # A stderr merge is not a background job or a separate command.
    source = re.sub(r"(?<!\S)2>&1(?=\s|\||$)", " ", "\n".join(script))
    lexer = shlex.shlex(source, posix=True, punctuation_chars=";&|()\n")
    lexer.whitespace_split = True
    lexer.whitespace = " \t\r"
    return lexer


def _publication(
    command: str, repo: str, pushed: bool, *, confirmed: bool, first_line: bool, branches: set[str]
) -> bool:
    lexer = _lexer(command)
    if lexer is None:
        return False
    endpoints = {f"repos/{repo.lower()}/pulls"}
    words = []
    published = False
    previous = ""
    filtering = False
    needs_diagnostic = False
    isolated_line = False
    separate_script = False
    try:
        for token in chain(lexer, ["\n"]):
            if token == "(" and len(words) == 1 and re.fullmatch(r"\w+=\$", words[0]):
                words = []
                continue
            if not re.fullmatch(r"[;&|)\n]+", token):
                words.append(token)
                continue
            if not words:
                if published and "||" in token:
                    return False
                continue
            before, previous = previous, token.strip("\n)")
            # Recognize only an earlier, unique, literal R=repos/owner/name.
            # Variable names are case-sensitive even though repo names aren't.
            if len(words) == 1:
                key, _, value = words[0].partition("=")
                if (
                    value.lower() == f"repos/{repo.lower()}"
                    and re.fullmatch(r"[A-Za-z_]\w*", key)
                    and command.count(f"{key}=") == 1
                ):
                    endpoints.add(f"${key}/pulls")
            if words[:2] == ["direnv", "exec"]:
                words = words[3:]
            if words[:3] in (["gh", "pr", "view"], ["gh", "pr", "list"]):
                # A lookup alone could have printed the URL. Only allow a later
                # JSON lookup that independently repeats the publication receipt.
                if not (published and confirmed and "--json" in words):
                    return False
            if _publishes(words, endpoints, pushed):
                # `lookup || create` can succeed without ever running create.
                if (
                    published
                    or before in ("||", "|")
                    or previous not in ("", ";", "&&", "|")
                    or any(w.startswith((">", "1>")) for w in words)
                ):
                    return False
                published = True
                filtering = previous == "|"
                # gh prints an existing PR's URL on stderr after a diagnostic.
                # A successful tail -1 can hide that error. Only trust it for a
                # branch this turn independently recorded creating on origin.
                if words[:3] == ["gh", "pr", "create"] and "2>&1" in command:
                    heads = [v for k, v in zip(words, words[1:]) if k == "--head"]
                    needs_diagnostic = not pushed and not (len(heads) == 1 and heads[0] in branches)
            elif words[:2] == ["gh", "api"] and any(
                "/pulls" in w or ".html_url" in w for w in words[2:]
            ):
                return False  # Another possible source of the URL.
            elif filtering:
                # Only filters that can print lines from the publisher's stdout,
                # not an arbitrary pipeline that can succeed and print its own URL.
                tail = len(words) == 2 and words[0] == "tail" and re.fullmatch(r"-\d+", words[1])
                exclude = len(words) == 3 and words[:2] == ["grep", "-v"]
                if needs_diagnostic:
                    tail = tail and int(words[1][1:]) >= 2
                    exclude = exclude and re.fullmatch(r"\^?direnv:?", words[2])
                if not (tail or exclude) or previous in ("||", "&"):
                    return False
                filtering = previous == "|"
                isolated_line = first_line and words == ["tail", "-1"] and not filtering
            elif published and not (pushed or separate_script):
                # A later job can mask a failure. Keep a single leading receipt
                # followed by a redirected heredoc setting up a separate script.
                if (
                    isolated_line
                    and words[:2] == ["cat", ">"]
                    and any(w.startswith("<<") for w in words)
                ):
                    separate_script = True
                else:
                    return False
            words = []
    except ValueError:
        return False
    return published and not filtering


def _confirmed(result: str, link: re.Match[str]) -> bool:
    """The same PR returned in JSON after its standalone publication link."""
    for line in result[link.end() :].splitlines():
        if not line.startswith(("[", "{")) or link[0] not in line:
            continue
        try:
            data = json.loads(line)
        except ValueError:
            continue
        if isinstance(data, list) and len(data) == 1:
            data = data[0]
        if (
            isinstance(data, dict)
            and data.get("url") == link[0]
            and type(data.get("number")) is int
            and data["number"] == int(link[2])
        ):
            return True
    return False


def _receipt(record: dict, repo: str, branches: set[str] | None = None) -> int | None:
    name = record.get("name")
    command, result = record.get("command"), record.get("result")
    if (
        record.get("kind") not in ("ToolSummary", "JobFinished")
        or name not in ("shell", "run_command", "start_command")
        or record.get("failed", False) is not False
        or record.get("outcome", "") not in ("", "success")
        or not isinstance(command, str)
        or not isinstance(result, str)
    ):
        return None
    result = result.replace("\r\n", "\n")
    code = record.get("exit_code")
    if code is None:
        code = command_exit_code(name, result)
    matches = list(_URL.finditer(result))
    if (
        not matches
        and branches is not None
        and type(code) is int
        and code == 0
        and re.search(r"\bgit\b[^;\n|&]*\bpush\b[^;\n|&]*\borigin\b", command)
    ):
        for push in _PUSH.finditer(result):
            branches.add(push[0].split()[-1])
    if len(matches) != 1:
        return None
    match = matches[0]
    if (
        int(match[2]) > 2**31 - 1  # GitHub GraphQL Int
        or match[1].lower() != repo.lower()
        or match[0].lower() in command.lower()
    ):
        return None
    # A push elsewhere in a compound shell job need not belong to this PR.
    preceding = result[: match.start()].rstrip().rpartition("\n")[2]
    pushed = _PUSH.fullmatch(preceding) is not None
    if type(code) is not int or (code != 0 and not pushed):
        return None
    if re.search(r"^.*pull request .*already exists", result, re.M | re.I):
        return None
    if _publication(
        command,
        repo,
        pushed,
        confirmed=pushed and _confirmed(result, match),
        first_line=match.start() == 0,
        branches=branches or set(),
    ):
        return int(match[2])
    return None


class Created(NamedTuple):
    repo: str
    number: int
    # False when the output can't tell a new pull request from the branch's earlier one.
    confirmed: bool


def created(command: str, output: str, exit_code: int | None) -> Created | None:
    """The pull request a finished command created, in whichever repository.

    Without `_receipt`'s certainty it takes a plain `gh pr create` that succeeded:
    `2>&1 | tail -1`, the usual form, hides whether the link is to an earlier one.
    """
    output = output.replace("\r\n", "\n")
    links = {(m[1], int(m[2])) for m in _URL.finditer(output)}
    if len(links) != 1:
        return None
    ((repo, number),) = links
    record = {"kind": "ToolSummary", "name": "shell", "command": command}
    if _receipt(record | {"result": output, "exit_code": exit_code}, repo):
        return Created(repo, number, True)
    if (
        exit_code != 0
        or number > 2**31 - 1
        or f"/{repo}/pull/{number}".lower() in command.lower()
        or re.search("already exists", output, re.I)
        or not _tries_to_create(command)
    ):
        return None
    return Created(repo, number, False)


def _tries_to_create(command: str) -> bool:
    """Whether `gh pr create` runs, and not only for want of an existing one.

    An earlier lookup could have printed the link instead, which its date will tell.
    """
    lexer = _lexer(command)
    if lexer is None:
        return False
    words: list[str] = []
    before = ""
    try:
        for token in chain(lexer, ["\n"]):
            if not re.fullmatch(r"[;&|()\n]+", token):
                words.append(token)
                continue
            while words and (words[0] in _KEYWORDS or re.match(r"[A-Za-z_]\w*=", words[0])):
                # url="$(gh pr create ...)", which quotes make one word.
                if inner := re.fullmatch(r"\w+=\$\((.*gh pr .*)\)", words[0], re.S):
                    if _tries_to_create(inner[1]):
                        return before != "||"
                del words[0]
            if words[:2] == ["direnv", "exec"]:
                words = words[3:]
            if len(words) > 2 and words[0] in ("sh", "bash") and re.fullmatch(r"-l?c", words[1]):
                if "gh pr" in words[2]:
                    return before != "||" and _tries_to_create(words[2])
            if words[:1] == ["gh"] and words[1:2] in (["-R"], ["--repo"]):
                del words[1:3]
            if words[:3] == ["gh", "pr", "new"]:
                words[2] = "create"
            if words[:3] == ["gh", "pr", "create"]:
                return before != "||" and _publishes(words, set(), False)
            if words:
                before = token.strip("\n()")
            words = []
    except ValueError:
        pass
    return False


def _receipts(path: Path, repo: str) -> dict[int, str]:
    earliest: dict[int, str] = {}
    side_runs = set()
    branches: dict[str, set[str]] = {}
    with path.open("rb") as stream:
        for line in stream:
            # Tool results can be large. Don't decode them all to find the
            # handful that could carry a PR URL, or decode streaming deltas.
            if (
                b"/pull/" not in line
                and b'"turn_started"' not in line
                and b"[new branch]" not in line
            ):
                continue
            try:
                record = json.loads(line)
                if not isinstance(record, dict):
                    continue
                run = record.get("run_id", "")
                if not isinstance(run, str):
                    continue
                if side_record(record):
                    side_runs.add(run)
                    continue
                stamp = record.get("time")
                if run in side_runs or not isinstance(stamp, str):
                    continue
                when = datetime.fromisoformat(stamp)
                prior = branches.setdefault(run, set()) if run else None
                if when.tzinfo is None or not (number := _receipt(record, repo, prior)):
                    continue
                if number not in earliest or when < datetime.fromisoformat(earliest[number]):
                    earliest[number] = stamp
            except ValueError, RecursionError:
                continue
    return earliest


def main(argv: list[str]) -> int:
    if not 1 <= len(argv) <= 512:
        print("usage: pcode --pr-history SID [SID ...] (max 512)", file=sys.stderr)
        return 2
    root = session_root()
    projects: dict[Path, tuple[str | None, set[str]]] = {}
    for sid in dict.fromkeys(argv):
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]{0,63}", sid):
            continue
        directory = root / sid
        metadata = directory / "session.json"
        transcript = directory / "transcript.jsonl"
        try:
            if directory.is_symlink() or any(
                p.is_symlink() or not p.is_file() for p in (metadata, transcript)
            ):
                continue
            info = read_info(directory)
            project = Path(info.project or info.workspace)
            if (
                info.status != "complete"
                or info.forked_from is not None
                or info.archived_at is not None
                or not Path(info.workspace).is_absolute()
                or not project.is_absolute()
            ):
                continue
            if project not in projects:
                repo = _origin(project)
                projects[project] = repo, _archived(project) if repo else set()
            repo, archived = projects[project]
            if not repo or sid in archived:
                continue
            receipts = _receipts(transcript, repo)
        except OSError, ValueError:
            continue
        for number, stamp in receipts.items():
            print(
                json.dumps(
                    {
                        "sessionID": sid,
                        "project": str(project),
                        "repo": repo,
                        "number": number,
                        "recordedAt": stamp,
                    }
                )
            )
    return 0
