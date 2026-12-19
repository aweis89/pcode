"""Discover Markdown work briefs. Discovery never imports or runs checkout code."""

from __future__ import annotations

import os
import re
import stat
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from pathlib import Path

from pcode.tasks import resolve_project, split_frontmatter

MAX_BYTES = 64 * 1024
_BUILTINS = Path(__file__).with_name("work_type_defaults")
_RELATIVE_ROOT = Path(".agents/work-types")


@dataclass(frozen=True)
class WorkType:
    slug: str
    name: str
    description: str
    icon: str
    board: bool
    inbox: bool
    body: str
    markdown: str
    path: Path
    scope: str


def validate_slug(slug: str) -> str:
    if (
        not isinstance(slug, str)
        or len(slug) > 64
        or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", slug)
    ):
        raise ValueError(
            "Work type must be 1–64 lowercase letters or digits separated by single hyphens."
        )
    return slug


def type_root(workspace: Path, scope: str) -> Path:
    """Return the local edit destination, never a fallback from another checkout."""
    if scope == "user":
        return Path.home().resolve() / _RELATIVE_ROOT
    if scope == "project":
        return workspace.resolve() / _RELATIVE_ROOT
    raise ValueError(f"Invalid work type scope: {scope}")


def parse_type(slug: str, text: str, path: Path, scope: str) -> WorkType:
    """Validate an editor buffer or discovered file using flat task-style frontmatter."""
    validate_slug(slug)
    if scope not in {"builtin", "user", "project"}:
        raise ValueError(f"Invalid work type scope: {scope}")
    if len(text) > MAX_BYTES or len(text.encode("utf-8")) > MAX_BYTES:
        raise ValueError("WORK.md exceeds 64 KiB.")
    if re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", text):
        raise ValueError("WORK.md contains control characters.")
    fields: dict[str, str] = {}
    body = text.removeprefix("\ufeff")
    if re.match(r"---(?:\r|\n|$)", body):
        pairs, body = split_frontmatter(body, "Work type")
        for key, value in pairs:
            if key in fields:
                raise ValueError(f"Duplicate work type field: {key}")
            if key not in {"name", "description", "icon", "board", "inbox"}:
                raise ValueError(f"Unknown work type field: {key}")
            if key in {"board", "inbox"} and value.lower() not in {"true", "false"}:
                raise ValueError(f"{key} must be true or false.")
            fields[key] = value
    if not body.strip():
        raise ValueError("WORK.md needs Markdown instructions.")
    return WorkType(
        slug=slug,
        name=fields.get("name") or slug.replace("-", " ").title(),
        description=fields.get("description", ""),
        icon=fields.get("icon", ""),
        board=fields.get("board", "true").lower() == "true",
        inbox=fields.get("inbox", "true").lower() == "true",
        body=body.rstrip("\r\n"),
        markdown=text,
        path=path,
        scope=scope,
    )


@contextmanager
def _directory(path: Path | str, parent: int | None = None) -> Iterator[int]:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def read_source(directory: int, filename: str) -> str:
    # Nonblocking so a FIFO cannot hang discovery even if swapped in during the scan.
    fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        data = stream.read(MAX_BYTES + 1) if stat.S_ISREG(info.st_mode) else None
        if data is None or len(data) > MAX_BYTES:
            raise ValueError(f"Expected a regular {filename} of at most 64 KiB.")
        return data.decode("utf-8")


def _read(root_fd: int, slug: str) -> str:
    with _directory(slug, root_fd) as directory:
        return read_source(directory, "WORK.md")


def discover(workspace: Path) -> dict[str, WorkType]:
    """Fresh on every call. Local edits win over shared checkout, user, then defaults."""
    roots = {
        _BUILTINS: "builtin",
        type_root(workspace, "user"): "user",
        type_root(resolve_project(workspace), "project"): "project",
        type_root(workspace, "project"): "project",
    }
    result: dict[str, WorkType] = {}
    for root, scope in roots.items():
        try:
            with ExitStack() as stack:
                # Pin each component below the trusted base without following symlinks.
                base = root.parent if scope == "builtin" else root.parent.parent
                directory = stack.enter_context(_directory(base))
                for part in root.relative_to(base).parts:
                    directory = stack.enter_context(_directory(part, directory))
                for slug in sorted(os.listdir(directory)):
                    try:
                        validate_slug(slug)
                        path = root / slug / "WORK.md"
                        result[slug] = parse_type(slug, _read(directory, slug), path, scope)
                    except OSError, ValueError:
                        # A broken override doesn't hide the next usable definition.
                        continue
        except OSError:
            continue
    return result


def load(workspace: Path, slug: str) -> WorkType:
    validate_slug(slug)
    found = discover(workspace).get(slug)
    if found is None:
        raise ValueError(f"Unknown work type: {slug}")
    return found
