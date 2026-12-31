"""Following the hidden Chrome's downloads, so the user gets theirs.

While Playwright is attached, Chrome puts every download in Playwright's own temporary folder,
whoever clicked. Chrome says where each one ended up, so nothing here depends on who last chose
the folder. Pcode.app copies the user's to Downloads; the agent's `save_file` handles its own.
"""

import contextlib
import json
from collections.abc import Callable
from pathlib import Path

FOLDER = "pcode-downloads"  # In the browser's profile, so it goes when that does.
_EVENTS = {"Browser.downloadWillBegin", "Browser.downloadProgress"}


class Downloads:
    """`tell` gets a message for the app about each download that `is_users` says is theirs."""

    def __init__(self, is_users: Callable[[str], bool], tell: Callable[[dict], None]) -> None:
        self._is_users = is_users
        self._tell = tell
        self._names: dict[str, str] = {}
        self.running: set[str] = set()  # The agent's too: Chrome mustn't close under one.

    async def follow(self, chrome_url: str, folder: Path) -> None:
        """Until Chrome goes. Downloads nobody else chose a place for go to `folder`."""
        from websockets.asyncio.client import connect
        from websockets.exceptions import WebSocketException

        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        params = {"behavior": "allowAndName", "downloadPath": str(folder), "eventsEnabled": True}
        command = {"id": 1, "method": "Browser.setDownloadBehavior", "params": params}
        try:
            with contextlib.suppress(OSError, WebSocketException):
                async with connect(chrome_url, max_size=None) as socket:
                    await socket.send(json.dumps(command))
                    async for raw in socket:
                        event = json.loads(raw)
                        if event.get("method") in _EVENTS:
                            self._heard(event["method"], event["params"])
        finally:
            for guid in list(self.running):
                self._heard("Browser.downloadProgress", {"guid": guid, "state": "canceled"})

    def _heard(self, method: str, params: dict) -> None:
        guid = params["guid"]
        if method == "Browser.downloadWillBegin":
            self.running.add(guid)
            if self._is_users(params.get("frameId", "")):
                self._names[guid] = params.get("suggestedFilename", "")
                self._say(guid, "started")
            return
        state = params.get("state")
        if state not in ("completed", "canceled") or guid not in self.running:
            return
        self.running.discard(guid)
        if guid in self._names:
            path = params.get("filePath", "")
            self._say(guid, state if path or state == "canceled" else "canceled", path)
            del self._names[guid]

    def _say(self, guid: str, state: str, path: str = "") -> None:
        name = self._names[guid]
        self._tell({"type": "download", "state": state, "name": name, "path": path})
