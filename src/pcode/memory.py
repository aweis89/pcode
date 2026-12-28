"""Memory shared between sessions: one Markdown file per entry.

Entries live under `$XDG_STATE_HOME/pcode/memory/` (or `$PCODE_MEMORY_DIR`):

- `global/` applies everywhere, for every profile that uses the shared memory;
- `profile-<profile id>/` replaces it for a profile that keeps its own;
- `project-<project key>/` applies to one repository, all its worktrees included.

They sit side by side because Pcode.app watches the one folder for new ones.

An entry is `active`, or `pending` while it waits for the user's approval, or
`declined`, kept so that the same request is not made again. A pending entry can
also ask to change or remove another one (`action`, `target`), so nothing agents
do to memory they may not write directly is lost or applied unseen.

Every change first copies the file it replaces to `.history/<id>/`, which is what
`undo` restores. Pcode.app reads these files itself and changes them only through
`pcode memory ...`, so the rules exist once, here.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import shutil
import sys
from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Literal

from pcode.tasks import (
    KEY_RE,
    TASK_ID_RE,
    TaskError,
    _atomic_write,
    _clean_single_line,
    new_task_id,
    normalize_project_path,
    project_key,
    resolve_project,
    split_frontmatter,
    utc_now,
)

Scope = Literal["project", "global"]
Status = Literal["active", "pending", "declined"]
Action = Literal["add", "update", "remove"]

STATUSES = ("active", "pending", "declined")
ACTIONS = ("add", "update", "remove")
MAX_TITLE = 200
MAX_BODY = 2000
MAX_REVISIONS = 20
# About 1,000 tokens: what every session pays for memory before it looks anything up.
INDEX_CHARS = 4000
FIELDS = (
    "id",
    "title",
    "status",
    "action",
    "target",
    "created_at",
    "updated_at",
    "source_session",
    "source_project",
)


class MemoryStoreError(ValueError):
    """An invalid memory operation; the message is for whoever asked for it."""


@dataclass(frozen=True)
class Memory:
    id: str
    title: str
    body: str = ""
    status: str = "active"
    action: str = "add"
    target: str = ""
    created_at: str = ""
    updated_at: str = ""
    source_session: str = ""
    source_project: str = ""
    extra: tuple[tuple[str, str], ...] = ()

    def to_dict(self) -> dict:
        data = {name: getattr(self, name) for name in FIELDS}
        return {key: value for key, value in data.items() if value} | {"body": self.body}


def memory_root() -> Path:
    if value := os.environ.get("PCODE_MEMORY_DIR"):
        return Path(value).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "memory"


def parse_memory(text: str, *, fallback_id: str = "") -> Memory:
    try:
        pairs, body = split_frontmatter(text, "Memory")
    except TaskError as error:
        raise MemoryStoreError(str(error)) from None
    values = {key: value for key, value in pairs if key in FIELDS}
    title = _clean_single_line(values.pop("title", ""))
    if not title:
        raise MemoryStoreError("Memory has no title.")
    # The file name is the identity: a copied file must not answer to the original's ID.
    memory_id = fallback_id or values.get("id", "")
    values.pop("id", None)
    if not TASK_ID_RE.match(memory_id):
        raise MemoryStoreError(f"Invalid memory id: {memory_id!r}")
    status = values.pop("status", "active").lower() or "active"
    action = values.pop("action", "add").lower() or "add"
    if status not in STATUSES or action not in ACTIONS:
        # Unknown is not active: a newer version's entry must not reach a prompt by mistake.
        raise MemoryStoreError(f"Unknown memory status or action: {status} {action}")
    return Memory(
        id=memory_id,
        title=title,
        body=body.strip("\n"),
        status=status,
        action=action,
        extra=tuple((key, value) for key, value in pairs if key not in FIELDS),
        **values,
    )


def format_memory(memory: Memory) -> str:
    lines = ["---"]
    for name in FIELDS:
        value = _clean_single_line(getattr(memory, name))
        if value and not (name == "action" and value == "add"):
            lines.append(f"{name}: {value}")
    lines += [
        f"{key}: {_clean_single_line(value)}"
        for key, value in memory.extra
        if key not in FIELDS and KEY_RE.match(key)
    ]
    lines.append("---")
    text = "\n".join(lines) + "\n"
    return f"{text}\n{memory.body}\n" if memory.body else text


def _checked(title: str, body: str) -> tuple[str, str]:
    title = _clean_single_line(title)
    body = body.replace("\r\n", "\n").replace("\r", "\n").strip("\n")
    if not title:
        raise MemoryStoreError("Give the memory a one-line title.")
    if len(title) > MAX_TITLE:
        raise MemoryStoreError(
            f"The title is over {MAX_TITLE} characters; move detail to the body."
        )
    if len(body) > MAX_BODY:
        raise MemoryStoreError(
            f"The body is over {MAX_BODY} characters; keep only what helps next time."
        )
    return title, body


def problem(text: str) -> str:
    """Why `text` may not be stored or shown to a model, or `""`."""
    from pydantic_ai_harness.artifact_scanning import ArtifactScanner

    from pcode.agent_redact import sanitize_agent_text
    from pcode.session_secrets import STORE

    if sanitize_agent_text(text) != text or STORE.redact(text) != text:
        return "it looks like it holds a credential"
    result = ArtifactScanner().scan(text, source="memory")
    if result.flagged:
        return f"it looks like an attack on the model ({', '.join(result.threats)})"
    return ""


class MemoryStore:
    """The entries of one scope directory."""

    def __init__(self, directory: Path, *, project: str = "") -> None:
        self.directory = directory
        self.project = project

    @property
    def scope(self) -> Scope:
        return "project" if self.directory.name.startswith("project-") else "global"

    def _path(self, memory_id: str) -> Path:
        if not TASK_ID_RE.match(memory_id):
            raise MemoryStoreError(f"Invalid memory id: {memory_id!r}")
        return self.directory / f"{memory_id}.md"

    def _read(self, memory_id: str) -> Memory:
        path = self._path(memory_id)
        try:
            if path.is_symlink():
                raise FileNotFoundError
            return parse_memory(path.read_text(encoding="utf-8"), fallback_id=memory_id)
        except FileNotFoundError:
            raise MemoryStoreError(f"No memory {memory_id!r}.") from None
        except (OSError, UnicodeDecodeError) as error:
            raise MemoryStoreError(f"Could not read memory {memory_id!r}: {error}") from None

    def list(self, *statuses: str) -> list[Memory]:
        """Entries with one of `statuses` (all by default), newest change first."""
        found = []
        try:
            paths = [path for path in self.directory.iterdir() if path.suffix == ".md"]
        except OSError:
            return []
        for path in paths:
            if path.name.startswith("."):
                continue
            try:
                memory = self._read(path.stem)
            except MemoryStoreError:
                continue
            if not statuses or memory.status in statuses:
                found.append(memory)
        found.sort(key=lambda item: item.id)
        return sorted(found, key=lambda item: item.updated_at, reverse=True)

    @contextmanager
    def _lock(self) -> Iterator[None]:
        """Serialize read-modify-write for this scope across processes."""
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd = os.open(self.directory / ".lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)

    def _history(self, memory_id: str) -> list[Path]:
        try:
            return sorted((self.directory / ".history" / memory_id).glob("*.md"))
        except OSError:
            return []

    def _keep(self, memory_id: str) -> None:
        """Copy the entry as it is now to its history; an empty copy means it did not exist."""
        path = self._path(memory_id)
        text = path.read_text(encoding="utf-8") if path.exists() else ""
        kept = self._history(memory_id)
        number = int(kept[-1].stem) + 1 if kept else 1
        folder = self.directory / ".history" / memory_id
        _atomic_write(folder / f"{number:06d}.md", text)
        for old in kept[: max(0, len(kept) + 1 - MAX_REVISIONS)]:
            old.unlink(missing_ok=True)

    def _write(self, memory: Memory) -> Memory:
        now = utc_now()
        memory = replace(memory, updated_at=now, created_at=memory.created_at or now)
        self._keep(memory.id)
        if self.project and not (marker := self.directory / ".project").exists():
            _atomic_write(marker, self.project + "\n")
        _atomic_write(self._path(memory.id), format_memory(memory))
        return memory

    def _remove(self, memory_id: str) -> None:
        self._keep(memory_id)
        self._path(memory_id).unlink(missing_ok=True)

    def save(
        self,
        title: str,
        body: str = "",
        *,
        replaces: str = "",
        ask: bool = False,
        source_session: str = "",
        source_project: str = "",
    ) -> Memory:
        """Add an entry, or change `replaces`; with `ask`, file that as a request instead."""
        title, body = _checked(title, body)
        if reason := problem(f"{title}\n{body}"):
            raise MemoryStoreError(f"Not saved: {reason}.")
        with self._lock():
            entries = self.list()
            for entry in entries:
                if entry.title.casefold() != title.casefold() or entry.id == replaces:
                    continue
                # What was declined is this text: not a better one, nor the user's own.
                same = entry.target == replaces and (not replaces or entry.body == body)
                if entry.status == "declined" and same and source_session:
                    raise MemoryStoreError(
                        "The user already declined this memory. Don't ask again."
                    )
                if entry.status == "pending" and entry.target == replaces:
                    raise MemoryStoreError(f"This is already waiting for approval ({entry.id}).")
                if entry.status == "active":
                    raise MemoryStoreError(
                        f"This is already saved ({entry.id}). To change it, replace it."
                    )
            if replaces:
                target = self._active(replaces)
                if not ask:
                    return self._write(
                        replace(target, title=title, body=body, source_session=source_session)
                    )
            return self._write(
                Memory(
                    id=new_task_id({entry.id for entry in entries}),
                    title=title,
                    body=body,
                    status="pending" if ask else "active",
                    action="update" if replaces else "add",
                    target=replaces,
                    source_session=source_session,
                    source_project=source_project,
                )
            )

    def _active(self, memory_id: str) -> Memory:
        memory = self._read(memory_id)
        if memory.status != "active":
            raise MemoryStoreError(f"Memory {memory_id} is {memory.status}, not active.")
        return memory

    def edit(self, memory_id: str, title: str | None = None, body: str | None = None) -> Memory:
        """The user's own edit, of an active entry or of a request before approving it."""
        with self._lock():
            memory = self._read(memory_id)
            title, body = _checked(
                memory.title if title is None else title, memory.body if body is None else body
            )
            if reason := problem(f"{title}\n{body}"):
                raise MemoryStoreError(f"Not saved: {reason}.")
            return self._write(replace(memory, title=title, body=body))

    def request_removal(
        self, memory_id: str, reason: str, *, source_session: str = "", source_project: str = ""
    ) -> Memory:
        """Ask the user to remove an active entry."""
        _, reason = _checked("x", reason)
        if why := problem(reason):
            raise MemoryStoreError(f"Not requested: {why}.")
        with self._lock():
            target = self._active(memory_id)
            entries = self.list()
            for entry in entries:
                if entry.action == "remove" and entry.target == memory_id:
                    if entry.status == "declined":
                        if entry.updated_at < target.updated_at:
                            continue  # The entry they kept has changed since.
                        raise MemoryStoreError("The user already chose to keep this memory.")
                    raise MemoryStoreError(
                        f"Its removal is already waiting for approval ({entry.id})."
                    )
            return self._write(
                Memory(
                    id=new_task_id({entry.id for entry in entries}),
                    title=target.title,
                    body=reason,
                    status="pending",
                    action="remove",
                    target=memory_id,
                    source_session=source_session,
                    source_project=source_project,
                )
            )

    def delete(self, memory_id: str) -> Memory:
        with self._lock():
            memory = self._read(memory_id)
            self._remove(memory_id)
            return memory

    def delete_active(self, memory_id: str) -> Memory:
        """As `delete`, but never a request, which is the user's to settle."""
        with self._lock():
            memory = self._active(memory_id)
            self._remove(memory_id)
            return memory

    def _pending(self, memory_id: str) -> Memory:
        memory = self._read(memory_id)
        if memory.status != "pending":
            raise MemoryStoreError(f"Memory {memory_id} is not waiting for approval.")
        return memory

    def approve(self, memory_id: str) -> Memory:
        """Apply a request; returns the entry it added, changed or removed."""
        with self._lock():
            request = self._pending(memory_id)
            if request.action in ("add", "update"):
                if reason := problem(f"{request.title}\n{request.body}"):
                    raise MemoryStoreError(f"Not approved: {reason}.")
            if request.action == "add":
                return self._write(replace(request, status="active"))
            try:
                target = self._active(request.target)
            except MemoryStoreError:
                raise MemoryStoreError(
                    "The memory this request changes is gone. Decline the request."
                ) from None
            if request.action == "remove":
                self._remove(target.id)
                changed = target
            else:
                changed = self._write(
                    replace(
                        target,
                        title=request.title,
                        body=request.body,
                        source_session=request.source_session,
                        source_project=request.source_project,
                    )
                )
            # Without its history: undoing the request would bring it back and leave the change.
            self._path(request.id).unlink(missing_ok=True)
            shutil.rmtree(self.directory / ".history" / request.id, ignore_errors=True)
            return changed

    def decline(self, memory_id: str) -> Memory:
        with self._lock():
            return self._write(replace(self._pending(memory_id), status="declined"))

    def revision(self, memory_id: str) -> int:
        """The number of the last change to `memory_id`; 0 when nothing can be undone."""
        kept = self._history(memory_id)
        return int(kept[-1].stem) if kept else 0

    def undo(self, memory_id: str, *, revision: int | None = None) -> Memory | None:
        """Put back what the last change to `memory_id` replaced; None when that was nothing.

        With `revision`, only when that is still the last change.
        """
        with self._lock():
            kept = self._history(memory_id)
            if not kept:
                raise MemoryStoreError(f"Nothing to undo for memory {memory_id!r}.")
            if revision is not None and revision != int(kept[-1].stem):
                raise MemoryStoreError("This memory has changed again since, so it was left alone.")
            text = kept[-1].read_text(encoding="utf-8")
            if text:
                _atomic_write(self._path(memory_id), text)
            else:
                self._path(memory_id).unlink(missing_ok=True)
            kept[-1].unlink()
            return parse_memory(text, fallback_id=memory_id) if text else None


# Which memory a session uses


@dataclass(frozen=True)
class SessionMemory:
    """The two stores a workspace reads, and how its profile wants saving to work."""

    project: MemoryStore
    shared: MemoryStore
    saving: str

    def store(self, scope: str) -> MemoryStore:
        return self.shared if scope == "global" else self.project

    def find(self, memory_id: str) -> MemoryStore:
        """The store holding `memory_id`, of the two this session may see."""
        for store in (self.project, self.shared):
            if store._path(memory_id).is_file():
                return store
        raise MemoryStoreError(f"No memory {memory_id!r} here.")

    def asks(self, scope: str, *, unattended: bool = False) -> bool:
        """Whether a save to `scope` waits for the user. Unattended saves always do."""
        if unattended or self.saving == "always_ask":
            return True
        return scope == "global" and self.saving != "auto"


def project_store(workspace: Path | str) -> MemoryStore:
    project = normalize_project_path(resolve_project(workspace))
    return MemoryStore(memory_root() / f"project-{project_key(project)}", project=project)


def session_memory(workspace: Path) -> SessionMemory:
    """The memory for `workspace`, under the profile this process runs as."""
    from pcode.preferences import _effective_profile_id
    from pcode.profiles import PROFILE_ID_ENV, load_profiles

    config = load_profiles()
    named = os.environ.get(PROFILE_ID_ENV, "").strip()
    profile_id = _effective_profile_id(workspace=None if named else workspace)
    profile = config.profile(profile_id)
    # A profile deleted under a running session, or an unreadable file: it may have kept its
    # own memory, so never fall back to the shared one.
    own = profile is None or profile.own_memory
    return SessionMemory(
        project=project_store(workspace),
        shared=MemoryStore(memory_root() / (f"profile-{profile_id.lower()}" if own else "global")),
        saving="always_ask" if profile is None else profile.memory_saving,
    )


def render_index(memory: SessionMemory, *, limit: int = INDEX_CHARS) -> str:
    """What every session starts with: entries in full while they fit `limit`, newest first.

    Every title comes before any body, so a long lesson never hides another one; a title
    whose body was left out ends in "…". Entries a person or another tool wrote into the
    folder are scanned here too, since nothing else sees them before the model does.
    """
    entries = {
        scope: [
            entry
            for entry in memory.store(scope).list("active")
            if not problem(f"{entry.title}\n{entry.body}")
        ]
        for scope in ("project", "global")
    }

    def line(entry: Memory) -> str:
        return f"- [{entry.id}] {entry.title}" + (" …" if entry.body else "")

    def full(entry: Memory) -> str:
        body = [f"  {text}" for text in entry.body.splitlines() if text.strip()]
        return "\n".join([f"- [{entry.id}] {entry.title}", *body])

    def size(items: list[str]) -> int:
        return sum(len(item) + 1 for item in items)

    lines = {scope: [line(entry) for entry in found] for scope, found in entries.items()}
    # A busy project must not push out everything global: each is sure of half.
    budgets = {
        "project": max(limit // 2, limit - size(lines["global"])),
        "global": max(limit // 2, limit - size(lines["project"])),
    }
    shown: dict[str, list[str]] = {"project": [], "global": []}
    for scope, items in shown.items():
        for item in lines[scope]:
            if size([*items, item]) > budgets[scope]:
                break
            items.append(item)
    room = limit - size(shown["project"]) - size(shown["global"])
    newest = sorted(
        (
            (entry.updated_at, scope, index)
            for scope, items in shown.items()
            for index, entry in enumerate(entries[scope][: len(items)])
        ),
        reverse=True,
    )
    for _, scope, index in newest:
        text = full(entries[scope][index])
        extra = len(text) - len(shown[scope][index])
        if extra <= room:
            shown[scope][index] = text
            room -= extra
    sections = []
    for scope, title in (("project", "This project"), ("global", "Every project")):
        items = shown[scope]
        if left := len(lines[scope]) - len(items):
            items.append(f"- ({left} older not shown; use memory_search)")
        if items:
            sections.append("\n".join([f"{title}:", *items]))
    return "\n\n".join(sections)


def search(memory: SessionMemory, query: str, *, limit: int = 8) -> list[dict]:
    """Active entries matching `query` (an ID, or words), best first, in full."""
    needle = query.strip().casefold()
    words = needle.split()
    scored = []
    for scope in ("project", "global"):
        for entry in memory.store(scope).list("active"):
            text = f"{entry.title}\n{entry.body}"
            title = entry.title.casefold()
            body = entry.body.casefold()
            score = sum(3 * (word in title) + (word in body) for word in words)
            if entry.id == needle:
                score = 1000
            if (score or not words) and not problem(text):
                # Not where it came from: that names one project to the sessions of another.
                found = {"id": entry.id, "title": entry.title, "body": entry.body}
                scored.append((score, {"scope": scope, **found, "updated_at": entry.updated_at}))
    scored.sort(key=lambda item: -item[0])
    return [entry for _, entry in scored[:limit]]


def all_stores() -> list[MemoryStore]:
    """Every scope directory on this machine, for the user's own commands."""
    try:
        folders = sorted(path for path in memory_root().iterdir() if path.is_dir())
    except OSError:
        return []
    stores = []
    for folder in folders:
        try:
            project = (folder / ".project").read_text(encoding="utf-8").strip()
        except OSError:
            project = ""
        stores.append(MemoryStore(folder, project=project))
    return stores


def find_anywhere(memory_id: str) -> MemoryStore:
    """The store holding `memory_id`, or that last held it (so a deletion can be undone)."""
    stores = all_stores()
    for store in stores:
        if store._path(memory_id).is_file():
            return store
    for store in stores:
        if store._history(memory_id):
            return store
    raise MemoryStoreError(f"No memory {memory_id!r}.")


# CLI

VERBS = ("approve", "decline", "undo", "delete")


def run_verb(verb: str, memory_id: str) -> str:
    """One of `VERBS` on an entry anywhere on this machine; returns what happened."""
    memory_id = memory_id.strip().lower()
    result = getattr(find_anywhere(memory_id), verb)(memory_id)
    if verb == "undo":
        return f"Restored: {result.title}" if result else f"Undone: {memory_id} is removed."
    done = {"approve": "Approved", "decline": "Declined", "delete": "Deleted"}[verb]
    # An approved change is undone on the entry it changed, not on the request.
    return f"{done}: {result.title}\n/memory undo {result.id}"


def _change(args: argparse.Namespace) -> dict:
    """Carry out a CLI verb; returns the entry's ID and the revision that undoes the change."""
    from pcode.profile_secrets import AGENT_SHELL_ENV

    if os.environ.get(AGENT_SHELL_ENV):
        # Not a wall (an agent's shell can write the files), but it can't do it by mistake.
        raise MemoryStoreError(
            "Only the user settles memory requests. Agents use memory_save and memory_delete."
        )
    if args.command == "add":
        store = project_store(args.project)
        entry = store.save(" ".join(args.title))
    elif args.command == "edit":
        store = find_anywhere(args.id)
        entry = store.edit(args.id, args.title, args.body)
    elif args.command == "undo":
        store = find_anywhere(args.id)
        entry = store.undo(args.id, revision=args.revision)
    else:
        store = find_anywhere(args.id)
        entry = getattr(store, args.command)(args.id)
    memory_id = entry.id if entry else args.id
    title = entry.title if entry else ""
    return {"id": memory_id, "title": title, "revision": store.revision(memory_id)}


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="pcode memory", description="Memory shared by sessions.")
    commands = parser.add_subparsers(dest="command")
    listing = commands.add_parser("list", help="List memories for a project (the default)")
    listing.add_argument("--json", action="store_true")
    listing.add_argument("-C", dest="project", default=".")
    changes = {verb: commands.add_parser(verb) for verb in (*VERBS, "edit", "add")}
    for verb, change in changes.items():
        change.add_argument("--json", action="store_true")
        if verb != "add":
            change.add_argument("id")
    changes["undo"].add_argument("--revision", type=int, help="Only if this is the last change")
    changes["edit"].add_argument("--title")
    changes["edit"].add_argument("--body")
    changes["add"].add_argument("title", nargs="+")
    changes["add"].add_argument("-C", dest="project", default=".")
    args = parser.parse_args(argv)
    try:
        if args.command in changes:
            done = _change(args)
            print(json.dumps(done) if args.json else f"{done['id']}  {done['title'] or 'removed'}")
        else:
            memory = session_memory(Path(getattr(args, "project", ".")).resolve())
            if getattr(args, "json", False):
                print(
                    json.dumps(
                        {
                            s: [m.to_dict() for m in memory.store(s).list()]
                            for s in ("project", "global")
                        }
                    )
                )
            else:
                print(describe(memory))
    except (MemoryStoreError, OSError) as error:
        print(f"pcode memory: {error}", file=sys.stderr)
        return 1
    return 0


def describe(memory: SessionMemory) -> str:
    """What `/memory` and `pcode memory` print."""
    sections = []
    waiting = [m for s in ("project", "global") for m in memory.store(s).list("pending")]
    if waiting:
        verb = {"add": "", "update": "change: ", "remove": "remove: "}
        titles = {m.id: m.title for s in ("project", "global") for m in memory.store(s).list()}
        lines = []
        for item in waiting:
            lines.append(f"  {item.id}  {verb[item.action]}{item.title}")
            if item.action == "update":
                lines.append(f"            was: {titles.get(item.target, 'deleted')}")
            lines += [f"            {line}" for line in item.body.splitlines()]
        sections.append("\n".join(["Waiting for you (/memory approve ID or decline ID)", *lines]))
    for scope, title in (("project", "This project"), ("global", "Every project")):
        entries = memory.store(scope).list("active")
        lines = [f"  {item.id}  {item.title}" for item in entries] or ["  (none)"]
        sections.append("\n".join([title, *lines]))
    declined = [m for s in ("project", "global") for m in memory.store(s).list("declined")]
    if declined:
        lines = [f"  {item.id}  {item.title}" for item in declined]
        sections.append("\n".join(["Declined (undo ID to reconsider)", *lines]))
    sections.append(f"Files: {memory.shared.directory}\n       {memory.project.directory}")
    return "\n\n".join(sections)
