"""Pcode.app's Spaces, for `pcode mobile`: which of them each project is in.

A phone lists one Space at a time, like a window of the app, so both show the same sessions and
pins. The app saves its Spaces on every change (`SpaceStore` in `Spaces.swift`), and they are
read from there, so this works while it isn't running. What a Space includes must stay the same
as `ProjectScope.includesProject`.
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass
from pathlib import Path

from pcode.profiles import profiles_path, resolve_profile

_RULES = ("paths", "excludedPaths", "directories", "profileIDs")


def spaces_path() -> Path:
    """Of the installed app. Other builds of it have Spaces of their own."""
    support = Path.home() / "Library" / "Application Support"
    return support / "com.pcode.terminal" / "browser-tabs-spaces.json"


@dataclass(frozen=True)
class Space:
    id: str
    name: str = "Space"
    icon: str = ""
    color: str = ""
    includes_all: bool = True
    paths: frozenset[str] = frozenset()
    excluded: frozenset[str] = frozenset()
    directories: frozenset[str] = frozenset()
    profiles: frozenset[str] = frozenset()

    @classmethod
    def parse(cls, saved: object) -> Space | None:
        """Nil only without an ID. Rules that can't be read include everything, as in the app."""
        if not isinstance(saved, dict) or not isinstance(saved.get("id"), str):
            return None
        texts = {
            key: value
            for key in ("name", "icon", "color")
            if isinstance(value := saved.get(key), str) and value
        }
        scope = saved.get("projectScope")
        if not isinstance(scope, dict) or not isinstance(scope.get("includesAll"), bool):
            return cls(saved["id"], **texts)
        rules = [scope.get(key) or [] for key in _RULES]
        if not all(
            isinstance(rule, list) and all(isinstance(item, str) for item in rule) for rule in rules
        ):
            return cls(saved["id"], **texts)
        paths, excluded, directories = (
            frozenset(_normalized(item) for item in rule if item) for rule in rules[:3]
        )
        profiles = frozenset(item.upper() for item in rules[3])
        return cls(
            saved["id"], **texts, includes_all=scope["includesAll"], paths=paths,
            excluded=excluded, directories=directories, profiles=profiles,
        )  # fmt: skip

    @property
    def is_everything(self) -> bool:
        return self.includes_all and not self.excluded

    def includes(self, project: str) -> bool:
        if self.is_everything:
            return True
        if not project:
            return self.includes_all
        root = _normalized(project)
        if root in self.excluded:
            return False
        if self.includes_all or root in self.paths:
            return True
        if any(Path(root).is_relative_to(directory) for directory in self.directories):
            return True
        return bool(self.profiles) and resolve_profile(root).profile.id in self.profiles


class SpaceIndex:
    """The Spaces as last saved, and which ones a project is in."""

    def __init__(self) -> None:
        self._stamps: tuple | None = None
        self._spaces: list[Space] = []
        self._known: dict[str, list[str]] = {}

    def refresh(self) -> None:
        """Read them again if they, or the profiles they can go by, have changed."""
        stamps = _stamp(spaces_path()), _stamp(profiles_path())
        if stamps == self._stamps:
            return
        self._stamps, self._known = stamps, {}
        try:
            saved = json.loads(spaces_path().read_text())["spaces"]
            parsed = [Space.parse(item) for item in saved]
        except OSError, ValueError, KeyError, TypeError:
            parsed = []
        unique = {space.id: space for space in reversed(parsed) if space}
        spaces = list(unique.values())[::-1]
        # When each has every project, there is nothing to choose.
        self._spaces = [] if all(space.is_everything for space in spaces) else spaces

    def rows(self) -> list[dict]:
        """What a phone can choose from, in the app's order. Empty when it makes no difference."""
        return [
            {"id": space.id, "name": space.name, "icon": space.icon, "color": space.color}
            for space in self._spaces
        ]

    def of(self, project: str) -> list[str]:
        """The IDs of the Spaces `project` is in."""
        if (known := self._known.get(project)) is None:
            known = [space.id for space in self._spaces if space.includes(project)]
            self._known[project] = known
        return known


def _stamp(path: Path) -> tuple[int, int] | None:
    try:
        found = path.stat()
    except OSError:
        return None
    return found.st_mtime_ns, found.st_ino


def _normalized(path: str) -> str:
    return os.path.realpath(os.path.expanduser(path))
