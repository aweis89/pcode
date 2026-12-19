"""The step store a session owner writes through.

Its own module because Harness's step persistence imports all of Pydantic AI
(~0.4 s): `pcode.sessions` is also how a terminal reads a session it only
displays, and that path never opens the store.
"""

import sqlite3
from dataclasses import replace

from pydantic_ai_harness.media import SqliteMediaStore
from pydantic_ai_harness.step_persistence import SqliteStepStore, StepEvent, ToolEffectRecord

from pcode.diagnostics import redact


def durable(conn: sqlite3.Connection) -> sqlite3.Connection:
    """Make commits and WAL checkpoints survive power loss and kernel panics.

    On macOS a plain fsync leaves writes in the drive's cache, so a hard
    reboot can tear pages SQLite believed were durable and leave the whole
    file unreadable ("database disk image is malformed"). F_FULLFSYNC flushes
    that cache; it costs milliseconds per step, which model calls dwarf. Other
    platforms ignore both pragmas.
    """
    conn.execute("PRAGMA fullfsync=ON").close()
    conn.execute("PRAGMA checkpoint_fullfsync=ON").close()
    return conn


class DurableMediaStore(SqliteMediaStore):
    """Media shares the step database file, so its writes need the same flush."""

    def _open(self) -> sqlite3.Connection:
        return durable(super()._open())


class PrivateStepStore(SqliteStepStore):
    """Use the public store hooks to redact error strings, not replay-critical history."""

    def __init__(self, *, database, **kwargs) -> None:
        kwargs.setdefault("media_store", DurableMediaStore(database=database))
        super().__init__(database=database, **kwargs)

    def _open(self) -> sqlite3.Connection:
        return durable(super()._open())

    async def append_event(self, event: StepEvent) -> None:
        if event.error:
            event = replace(event, error=redact(event.error))
        await super().append_event(event)

    async def record_tool_effect(self, record: ToolEffectRecord) -> None:
        if record.effect_summary:
            record = replace(record, effect_summary=redact(record.effect_summary))
        await super().record_tool_effect(record)
