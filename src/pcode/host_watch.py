"""The other sessions running in hosts: counted in the footer, announced as they finish.

`HostWatch` is held by the terminal (`PreviewApp`) as `host_watch`. It looks at the
hosts every few seconds once `start` was asked for, which only happens when a host is
involved: a plain session never polls for them.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING

from pcode.preferences import load_preferences
from pcode.tool_display import plain

if TYPE_CHECKING:
    from pcode.host_protocol import HostEntry
    from pcode.session_connection import SessionConnection

HOST_POLL_SECONDS = 2
"""How often an attached terminal looks at the other hosts, for the footer and notices."""


class HostWatch:
    def __init__(self, connection: SessionConnection) -> None:
        self.connection = connection
        # The hosts running besides the one shown, as last seen.
        self.hosts: list[HostEntry] = []
        self._app = None
        self._task: asyncio.Task | None = None

    def open(self, app) -> None:
        """Watch, once asked to, from the editor's `app`."""
        self._app = app

    def start(self) -> None:
        """Look at the other hosts from now on. Nothing without an editor to say it in."""
        if self._app is not None and self._task is None:
            self._task = self._app.create_background_task(self._run())

    async def _run(self) -> None:
        from pcode.host_protocol import HostWatchCache, list_hosts

        cache: HostWatchCache = {}
        # Finished-turn counts, not states: a turn shorter than the poll
        # interval goes working-idle-working unseen but still counts.
        turns: dict[str, int] = {}
        while self.connection.controller.running:
            entries = await asyncio.to_thread(list_hosts, watch_cache=cache)
            current = self.connection.runtime.id if self.connection.hosted else None
            for entry in entries:
                seen = turns.get(entry.id)
                if entry.id != current and seen is not None and entry.turns > seen:
                    self.announce(entry)
            turns = {entry.id: entry.turns for entry in entries}
            others = [entry for entry in entries if entry.id != current]
            key = [(e.id, e.state, e.unseen) for e in others]
            if key != [(e.id, e.state, e.unseen) for e in self.hosts]:
                self.hosts = others
                self._app.invalidate()
            await asyncio.sleep(HOST_POLL_SECONDS)

    def announce(self, entry: HostEntry) -> None:
        """A turn ended in another session: say so on the desktop.

        Nothing is written to this transcript: another session's turn is not
        this conversation. Every finished turn is announced, watched or not,
        and once per turn however many terminals notice it.
        """
        from pcode.host_protocol import claim
        from pcode.terminal_notify import notification, send

        what = {"failed": "failed", "cancelled": "was cancelled"}.get(entry.outcome, "finished")
        title = plain(entry.label(), 60)
        if self._app is None or not claim(f"{entry.id}-{entry.turns}"):
            return
        if load_preferences().get("desktop_notifications", "on") == "on":
            send(self._app.output, notification(f"pcode: {title} — {what}"))
