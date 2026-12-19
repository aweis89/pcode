"""Agent-reported outcomes, independent of task completion and Git review receipts.

One small snapshot per project. Only Python mutates it; Pcode.app watches the
same directory as the Task Board. Never use a phase, action label or attachment
as a command, an approval or evidence that a change has landed.
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Annotated, Literal
from uuid import uuid4

from filelock import FileLock
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, TypeAdapter, ValidationError

from pcode.tasks import TaskStore, _atomic_write, utc_now

Text = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=512)]
Note = Annotated[str, StringConstraints(strip_whitespace=True, max_length=8192)]


class Artifact(BaseModel, frozen=True):
    kind: Text
    value: Annotated[Note, Field(min_length=1)]
    label: Note = ""


class WorkItem(BaseModel):
    model_config = ConfigDict(frozen=True, extra="forbid", hide_input_in_errors=True)

    id: Text
    session_id: Text
    work_type: Text
    title: Text
    # Only this coarse disposition has runtime semantics. A type need not enumerate phases.
    status: Literal["active", "waiting", "needs_input", "done"] = "active"
    state: Text = "In progress"
    summary: Note = ""
    next_step: Note = ""
    question: Note = ""
    actions: tuple[Text, ...] = Field(default=(), max_length=12)
    artifacts: tuple[Artifact, ...] = Field(default=(), max_length=64)
    board: bool = True
    inbox: bool = True
    updated_at: str = Field(default_factory=utc_now)
    revision: int = 1
    wake_token: str = ""
    wake_event: str = ""
    # Receipt for an in-flight check. A later state change revokes it immediately.
    wake_claim: str = Field(default="", exclude_if=lambda value: not value)

    def to_dict(self) -> dict:
        return self.model_dump(mode="json", exclude={"wake_claim"})


_ITEMS = TypeAdapter(list[WorkItem])


class WorkStore:
    def __init__(self, workspace: Path):
        self.workspace = workspace
        self.path = TaskStore(workspace).directory / "work-items.json"
        self._lock = FileLock(self.path.with_suffix(".lock"), mode=0o600, timeout=5)

    def list(self, session_id: str | None = None) -> list[WorkItem]:
        try:
            items = _ITEMS.validate_json(self.path.read_bytes())
        except FileNotFoundError:
            return []
        except ValidationError:
            # Never overwrite or echo the contents of a damaged snapshot.
            raise ValueError(f"Invalid work items file: {self.path}") from None
        return [i for i in items if session_id is None or i.session_id == session_id]

    def get(self, session_id: str, id: str) -> WorkItem:
        for item in self.list(session_id):
            if item.id == id:
                return item
        raise ValueError("No such work item in this session")

    def _save(self, items: list[WorkItem]) -> None:
        _atomic_write(self.path, _ITEMS.dump_json(items).decode() + "\n")

    def create(
        self, session_id: str, work_type: str, title: str, *, board: bool = True, inbox: bool = True
    ) -> WorkItem:
        from pcode.work_types import validate_slug

        item = WorkItem(
            id=uuid4().hex,
            session_id=session_id,
            work_type=validate_slug(work_type),
            title=title,
            board=board,
            inbox=inbox,
        )
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self._lock:
            items = self.list()
            for existing in items:
                if (
                    existing.session_id == item.session_id
                    and existing.work_type == item.work_type
                    and existing.title == item.title
                    and existing.status != "done"
                ):
                    return existing
            self._save([*items, item])
        return item

    def _change(
        self,
        session_id: str,
        id: str,
        edit: Callable[[WorkItem], dict],
        *,
        claim: str = "",
        cleanup: bool = True,
    ) -> WorkItem:
        with self._lock:
            items = self.list()
            for index, old in enumerate(items):
                if old.id == id and old.session_id == session_id:
                    break
            else:
                raise ValueError("No such work item in this session")
            if claim and (old.status != "waiting" or old.wake_token != claim):
                raise ValueError("This wait was replaced or resolved")
            changes = edit(old)
            if "status" in changes:
                # A timer and a human decision are mutually exclusive. Attaching an
                # artifact alone, on the other hand, must leave both undisturbed.
                changes = (
                    dict(question="", actions=(), wake_token="", wake_event="", wake_claim="")
                    | changes
                )
            if all(getattr(old, k) == v for k, v in changes.items()):
                return old
            item = WorkItem.model_validate(
                old.model_dump() | changes | {"updated_at": utc_now(), "revision": old.revision + 1}
            )
            items[index] = item
            self._save(items)
        if cleanup and old.wake_token and not claim and old.wake_token != item.wake_token:
            # Invalidate first, then clean up. The schedule runner may have its own lock.
            from pcode.work_wake import cancel

            cancel(self.workspace, old.wake_token)
        return item

    def update(
        self, session_id: str, id: str, state: str, summary: str, next_step: str = ""
    ) -> WorkItem:
        return self._change(
            session_id,
            id,
            lambda _: dict(status="active", state=state, summary=summary, next_step=next_step),
        )

    def attach(self, session_id: str, id: str, kind: str, value: str, label: str = "") -> WorkItem:
        artifact = Artifact(kind=kind, value=value, label=label)

        def add(item: WorkItem) -> dict:
            others = tuple(
                a for a in item.artifacts if (a.kind, a.value) != (artifact.kind, artifact.value)
            )
            return {"artifacts": (*others, artifact)}

        return self._change(session_id, id, add)

    def request_input(
        self, session_id: str, id: str, question: str, actions: Sequence[str] = ()
    ) -> WorkItem:
        if not question.strip() or isinstance(actions, str):
            raise ValueError("Provide a question and optional list of suggestions")
        return self._change(
            session_id,
            id,
            lambda _: dict(
                status="needs_input",
                state="Needs you",
                question=question,
                actions=tuple(actions),
                next_step="",
            ),
        )

    def complete(self, session_id: str, id: str, summary: str) -> WorkItem:
        if not summary.strip():
            raise ValueError("Provide a result summary")
        return self._change(
            session_id,
            id,
            lambda _: dict(status="done", state="Complete", summary=summary, next_step=""),
        )

    def set_wait(
        self, session_id: str, id: str, until: str, token: str, event: str = ""
    ) -> WorkItem:
        if not token or not until.strip():
            raise ValueError("A scheduled check-in and wake condition are required")
        return self._change(
            session_id,
            id,
            lambda _: dict(
                status="waiting",
                state="Waiting",
                next_step=until,
                wake_token=token,
                wake_event=event,
            ),
        )

    def claim_wake(self, session_id: str, id: str, token: str) -> WorkItem | None:
        if not token:
            return None
        try:
            return self._change(
                session_id,
                id,
                lambda _: dict(status="active", state="Checking in", wake_claim=token),
                claim=token,
            )
        except ValueError:
            return None

    def finish_wake(self, session_id: str, id: str, token: str, state: str) -> None:
        """Settle only this pending or running check, never newer work or an agent's update."""

        def settle(item: WorkItem) -> dict:
            if token and token in (item.wake_token, item.wake_claim):
                return dict(status="active", state=state)
            return {}

        try:
            self._change(session_id, id, settle, cleanup=False)
        except ValueError:
            pass  # No longer present.
