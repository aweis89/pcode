"""Which phones are connected to `pcode mobile`, and when each last was."""

import asyncio
import contextlib
import json
import logging
import time
from collections import Counter
from collections.abc import Iterator
from pathlib import Path

from pcode import mobile_access

logger = logging.getLogger(__name__)

# How soon a phone that was removed is cut off.
ACCESS_SECONDS = 1.0
# How often a phone that stays connected is noted as seen.
SEEN_SECONDS = 60.0


def _seen_path() -> Path:
    return mobile_access.state_dir() / "mobile-phones.json"


def seen_phones() -> dict:
    """By phone ID, how many connections it has now and when it last had one. The counts are
    only right while a server runs."""
    try:
        saved = json.loads(_seen_path().read_text())
        return {
            "connected": {str(phone): int(n) for phone, n in saved["connected"].items()},
            "last_seen": {str(phone): float(at) for phone, at in saved["last_seen"].items()},
        }
    except OSError, ValueError, KeyError, TypeError, AttributeError:
        return {"connected": {}, "last_seen": {}}


class Phones:
    """The phones connected to one server. With `noted`, Settings shows them."""

    def __init__(self, noted: bool) -> None:
        self._noted = noted
        self._connections: dict = {}  # Phone IDs by socket.
        self._handlers: dict[object, asyncio.Task] = {}
        self.note()  # A server that was killed left its count behind.

    @contextlib.contextmanager
    def connected(self, socket, phone: str) -> Iterator[None]:
        self._handlers[socket] = asyncio.current_task()
        self._connections[socket] = phone
        self.note()
        since = time.monotonic()
        logger.info("Phone %s connected", phone)
        try:
            yield
        finally:
            logger.info("Phone %s left after %.0f s", phone, time.monotonic() - since)
            del self._handlers[socket]
            self.note(left=self._connections.pop(socket))

    def note(self, left: str = "") -> None:
        if not self._noted:
            return
        connected = Counter(self._connections.values())
        seen = {phone: time.time() for phone in (*connected, left) if phone}
        path = _seen_path()
        new = path.with_name(f"{path.name}.new")
        try:
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            last_seen = seen_phones()["last_seen"] | seen
            new.write_text(json.dumps({"connected": connected, "last_seen": last_seen}))
            new.replace(path)  # Whole: the Mac's Settings may be reading it.
        except OSError:
            logger.exception("Could not note the connected phones")

    async def watch(self) -> None:
        """Cut off phones as they are removed, and keep the times right for when this is
        killed with one connected."""
        noted = time.monotonic()
        while True:
            await asyncio.sleep(ACCESS_SECONDS)
            if self._connections and time.monotonic() - noted >= SEEN_SECONDS:
                noted = time.monotonic()
                self.note()
            try:
                allowed = mobile_access.allowed()
            except OSError, ValueError:
                continue
            for socket, phone in self._connections.items():
                if phone not in allowed:
                    # Not `close`, which waits for the phone to agree and takes messages meanwhile.
                    self._handlers[socket].cancel()
                    socket.transport.abort()
