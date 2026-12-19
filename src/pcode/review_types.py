"""Session work shared by the native Inbox and delivery integrations."""

from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal, Protocol

from pcode.board_evidence import Evidence
from pcode.board_git import _Checks


@dataclass(frozen=True)
class Change:
    """A settled session's verified range, never a client-supplied ref."""

    session_id: str
    evidence: Evidence
    branch: str
    head: str
    base: str
    base_oid: str
    diff_base: str


@dataclass(frozen=True)
class Work:
    """A point-in-time projection. Only review and blocked need a human."""

    status: Literal["done", "waiting", "review", "blocked", "unverified", "manual"]
    reason: str
    source: Literal["session", "local", "pullRequest"] = "session"
    can_merge: bool = False
    url: str = ""
    number: int = 0
    title: str = ""
    checks: str = ""
    reviews: str = ""
    viewer: str = ""
    origin_id: str = ""  # Local gates only; never expose the configured URL.
    pr_author: str = ""
    pr_state: str = ""
    pr_draft: bool | None = None
    remote_base_oid: str = ""


class Delivery(Protocol):
    def inspect(self, checks: _Checks, change: Change, policy: dict[str, object]) -> Work: ...

    def merge(
        self,
        checks: _Checks,
        change: Change,
        reviewed: Work,
        policy: dict[str, object],
        validate: Callable[[], None],
    ) -> None: ...
