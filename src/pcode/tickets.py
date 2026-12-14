"""Normalized issue data shared by ticket providers and the local task store."""

import json
from dataclasses import asdict, dataclass
from typing import Protocol


@dataclass(frozen=True)
class Issue:
    instance: str
    id: str
    key: str
    title: str
    description: str
    status: str
    priority: str
    updated: str
    url: str

    @property
    def identity(self) -> tuple[str, str]:
        return self.instance, self.id

    def snapshot(self) -> str:
        # Flat task frontmatter requires one line, even for multi-line Markdown.
        return json.dumps(asdict(self), separators=(",", ":"))

    @classmethod
    def from_fields(cls, fields: object) -> "Issue | None":
        if not isinstance(fields, dict) or not all(isinstance(v, str) for v in fields.values()):
            return None
        try:
            return cls(**fields)
        except TypeError:
            return None

    @classmethod
    def from_snapshot(cls, snapshot: str) -> "Issue | None":
        try:
            return cls.from_fields(json.loads(snapshot))
        except ValueError:
            return None


class TicketProvider(Protocol):
    instance: str

    def search(self, mode: str, query: str, cursor: str = "") -> tuple[list[Issue], str]: ...
    def fetch(self, id: str) -> Issue: ...
