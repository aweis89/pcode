"""Project work-type edits. Keep proposals and undo history out of the checkout.

Agents can propose source, never a destination or an edit policy. An accepted
proposal changes ordinary checkout files. No script is executed by this module.
"""

from __future__ import annotations

import difflib
import hashlib
import json
import os
import re
import stat
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager, suppress
from pathlib import Path
from uuid import uuid4

from filelock import FileLock

from pcode.tasks import TaskStore, _atomic_write, utc_now
from pcode.work_types import (
    MAX_BYTES,
    WorkType,
    _directory,
    discover,
    parse_type,
    read_source,
    type_root,
    validate_slug,
)

POLICIES = ("never", "suggest", "auto")
_BRIEF = "WORK.md"
Files = dict[str, str | None]


def version(brief: WorkType | None) -> str:
    if brief is None:
        return ""
    return hashlib.sha256(f"{brief.scope}\0{brief.markdown}".encode()).hexdigest()


def _lines(text: str | None) -> list[str]:
    if text is None:
        return []
    # Don't normalize shell source: CR and LF are not interchangeable. Even an
    # empty file and a change to the final newline must appear in the review.
    return [
        "".join(
            char if char.isprintable() and char != "\\" else char.encode("unicode_escape").decode()
            for char in line
        )
        for line in text.split("\n")
    ]


def _diff(before: Files, after: Files) -> str:
    lines = []
    for name, text in after.items():
        path = name if name == _BRIEF else f"scripts/{name}"
        lines.extend(
            difflib.unified_diff(
                _lines(before[name]),
                _lines(text),
                fromfile="/dev/null" if before[name] is None else f"a/{path}",
                tofile="/dev/null" if text is None else f"b/{path}",
                lineterm="",
            )
        )
    return "\n".join(lines)


def _check_name(name: str) -> None:
    if name != _BRIEF and not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\.(py|sh|js)", name):
        raise ValueError("Use a helper filename such as check.py, check.sh or check.js")


@contextmanager
def _parent(workspace: Path, slug: str, name: str, *, create: bool = False) -> Iterator[int]:
    # Pin each directory. Even a linked .agents or scripts directory in a checkout
    # must not redirect an edit into user configuration or a different project.
    _check_name(name)
    root = type_root(workspace, "project") / validate_slug(slug)
    if name != _BRIEF:
        root /= "scripts"
    with ExitStack() as stack:
        parent = stack.enter_context(_directory(workspace))
        for part in root.relative_to(workspace).parts:
            if create:
                with suppress(FileExistsError):
                    os.mkdir(part, dir_fd=parent)
            parent = stack.enter_context(_directory(part, parent))
        yield parent


def _read(workspace: Path, slug: str, name: str) -> str | None:
    try:
        with _parent(workspace, slug, name) as parent:
            if any(n != name and n.lower() == name.lower() for n in os.listdir(parent)):
                raise ValueError(f"Match the existing filename's case: {name}")
            return read_source(parent, name)
    except FileNotFoundError:
        return None


def _replace(workspace: Path, slug: str, name: str, text: str | None) -> None:
    with _parent(workspace, slug, name, create=text is not None) as parent:
        if text is None:
            os.unlink(name, dir_fd=parent)
            return
        mode = 0o600
        with suppress(FileNotFoundError):
            info = os.stat(name, follow_symlinks=False, dir_fd=parent)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError(f"Expected a regular file: {name}")
            mode = info.st_mode & 0o777
        tmp = f".work-{uuid4().hex}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                stream.write(text)
                os.fchmod(fd, mode)
            os.replace(tmp, name, src_dir_fd=parent, dst_dir_fd=parent)
        finally:
            with suppress(FileNotFoundError):
                os.unlink(tmp, dir_fd=parent)


class WorkEditor:
    def __init__(self, workspace: Path):
        self.workspace = workspace.resolve(strict=True)
        self.state = TaskStore(self.workspace).directory / ".work-types"
        self.lock = FileLock(self.state / "edit.lock", mode=0o600, timeout=5)
        # Proposals can be reviewed from another worktree. Undo is local to the
        # checkout where the edit actually landed.
        key = hashlib.sha256(os.fsencode(self.workspace)).hexdigest()
        self.journal = self.state / "history" / key

    def policy(self) -> str:
        try:
            choice = (self.state / "policy").read_text().strip()
        except FileNotFoundError:
            return "suggest"
        return choice if choice in POLICIES else "never"

    def set_policy(self, choice: str) -> None:
        if choice not in POLICIES:
            raise ValueError("Choose never, suggest or auto")
        with self.lock:
            _atomic_write(self.state / "policy", choice + "\n")

    def _proposal_path(self, id: str) -> Path:
        if not re.fullmatch(r"[0-9a-f]{32}", id):
            raise ValueError("Invalid work type proposal ID")
        return self.state / "proposals" / f"{id}.json"

    def catalog(self) -> dict:
        types = [
            dict(
                slug=t.slug,
                name=t.name,
                description=t.description,
                icon=t.icon,
                scope=t.scope,
                markdown=t.markdown,
                version=version(t),
                board=t.board,
                inbox=t.inbox,
            )
            for t in discover(self.workspace).values()
        ]
        proposals = []
        for path in sorted((self.state / "proposals").glob("*.json")):
            try:
                pending = json.loads(path.read_text())
            except FileNotFoundError:
                continue
            proposals.append(
                dict(
                    id=path.stem,
                    slug=pending["slug"],
                    markdown=pending["after"][_BRIEF],
                    diff=_diff(pending["before"], pending["after"]),
                )
            )
        return dict(types=types, policy=self.policy(), proposals=proposals)

    def _revisions(self, slug: str) -> list[dict]:
        try:
            return json.loads((self.journal / f"{validate_slug(slug)}.json").read_text())
        except FileNotFoundError:
            return []

    def history(self, slug: str) -> list[dict]:
        return [
            dict(id=r["id"], created_at=r["created_at"], diff=_diff(r["before"], r["after"]))
            for r in self._revisions(slug)
        ]

    def _current(self, slug: str, after: Files, expected: str) -> Files:
        if self.workspace == Path.home().resolve():
            raise ValueError("Select a project, not your home directory, for work type edits")
        if _BRIEF not in after:
            raise ValueError("Missing WORK.md")
        if len({name.lower() for name in after}) != len(after):
            raise ValueError("Helper names cannot differ only in case")
        if after[_BRIEF] is not None:
            parse_type(
                slug, after[_BRIEF], type_root(self.workspace, "project") / slug / _BRIEF, "project"
            )
        current = discover(self.workspace).get(slug)
        if version(current) != expected:
            raise ValueError("Work type changed. Refresh before saving.")
        before = {name: _read(self.workspace, slug, name) for name in after}
        local = type_root(self.workspace, "project") / slug / _BRIEF
        if before[_BRIEF] != (current.markdown if current and current.path == local else None):
            raise ValueError("Invalid or changed local WORK.md. Check the file before editing.")
        return before

    def _apply(self, slug: str, before: Files, after: Files) -> None:
        if before == after:
            return
        previous = self._revisions(slug)
        entry = dict(id=uuid4().hex, created_at=utc_now(), before=before, after=after)
        written = []
        try:
            # Publish the brief last so it never refers to not-yet-created helpers.
            for name in sorted(after, key=lambda k: k == _BRIEF):
                if before[name] != after[name]:
                    _replace(self.workspace, slug, name, after[name])
                    written.append(name)
            _atomic_write(self.journal / f"{slug}.json", json.dumps([entry, *previous[:29]]))
        except Exception:
            for name in reversed(written):
                _replace(self.workspace, slug, name, before[name])
            raise

    def save(self, slug: str, markdown: str, expected: str) -> None:
        after = {_BRIEF: markdown}
        with self.lock:
            self._apply(slug, self._current(slug, after, expected), after)

    def restore(self, slug: str, id: str, expected: str) -> None:
        """Undo through the selected edit, touching only explicitly managed files."""
        with self.lock:
            target: Files = {}
            latest: Files = {}
            for revision in self._revisions(slug):
                target.update(revision["before"])
                latest = revision["after"] | latest
                if revision["id"] == id:
                    break
            else:
                raise ValueError("Unknown revision")
            current = self._current(slug, target, expected)
            if any(current[k] != latest[k] for k in current if k != _BRIEF):
                raise ValueError("A helper was edited outside Pcode. Review it before restoring.")
            self._apply(slug, current, target)

    def decide(self, id: str, *, accept: bool) -> None:
        with self.lock:
            path = self._proposal_path(id)
            if accept:
                proposal = json.loads(path.read_text())
                slug, after = proposal["slug"], proposal["after"]
                current = self._current(slug, after, proposal["version"])
                if current != proposal["before"]:
                    raise ValueError("Project files changed. Request a fresh proposal.")
                self._apply(slug, current, after)
            path.unlink()


def _base_version(expected: str, scripts: Files) -> str:
    if not scripts or not expected and all(value is None for value in scripts.values()):
        return expected
    return hashlib.sha256(json.dumps([expected, scripts], sort_keys=True).encode()).hexdigest()


def read_draft(workspace: Path, slug: str, helpers: list[str]) -> dict:
    """Read the exact sources a proposed edit is based on; no arbitrary paths."""
    validate_slug(slug)
    if _BRIEF in helpers or len(helpers) > 8:
        raise ValueError("Read up to eight helpers separately from WORK.md")
    brief = discover(workspace).get(slug)
    scripts = {name: _read(workspace.resolve(), slug, name) for name in helpers}
    return dict(
        markdown=brief.markdown if brief else None,
        scripts=scripts,
        base_version=_base_version(version(brief), scripts),
    )


def propose(
    workspace: Path,
    slug: str,
    markdown: str,
    *,
    scripts: dict[str, str] | None = None,
    session_id: str,
    base_version: str = "",
) -> dict:
    """Agent entry point. Policy and destinations come from the user, not the model."""
    from pcode.trust import is_folder_trusted

    editor = WorkEditor(workspace)
    scripts = scripts or {}
    if _BRIEF in scripts or len(scripts) > 8:
        raise ValueError("Provide at most eight helpers, separately from WORK.md")
    if any(len(text.encode()) > MAX_BYTES or "\0" in text for text in scripts.values()):
        raise ValueError("Helpers must be text of at most 64 KiB each")
    after = {_BRIEF: markdown, **scripts}
    with editor.lock:
        policy = editor.policy()
        if policy == "never":
            raise ValueError("The project's work type maintenance policy is never")
        expected = version(discover(editor.workspace).get(slug))
        before = editor._current(slug, after, expected)
        # An agent may have drafted against a stale copy. Don't turn a fresh
        # read at proposal time into implicit permission to overwrite newer work.
        base = _base_version(expected, {k: before[k] for k in scripts})
        if policy == "auto" and base == base_version and is_folder_trusted(editor.workspace):
            editor._apply(slug, before, after)
            return dict(status="applied", slug=slug)
        id = uuid4().hex
        pending = dict(
            slug=slug, version=expected, before=before, after=after, session_id=session_id
        )
        _atomic_write(editor._proposal_path(id), json.dumps(pending))
        return dict(status="proposed", id=id, slug=slug)
