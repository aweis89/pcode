import asyncio
import json
import shutil
import socket
import tempfile
import threading
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import BinaryContent, ToolReturn
from pydantic_ai.capabilities import Hooks
from pydantic_ai.tools import ToolDefinition

from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
from pcode.extensions import app_ui

PNG = b"\x89PNG\r\n\x1a\nfake"


@pytest.fixture
def state(monkeypatch):
    # tmp_path is too long for a Unix socket path on macOS.
    root = Path(tempfile.mkdtemp(prefix="pui", dir="/tmp"))
    monkeypatch.setenv("XDG_STATE_HOME", str(root))
    (root / "pcode").mkdir()
    yield root
    shutil.rmtree(root, ignore_errors=True)


class FakeApp:
    """Answers the debug-socket protocol: one JSON line each way per request."""

    def __init__(self, path: Path, snap_dir: Path):
        self.requests: list[dict] = []
        self.snap_dir = snap_dir
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(str(path))
        self.server.listen(4)
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn, conn.makefile("rwb") as stream:
                for line in stream:
                    request = json.loads(line)
                    self.requests.append(request)
                    stream.write(json.dumps(self._answer(request)).encode() + b"\n")
                    stream.flush()

    def _answer(self, request):
        match request["cmd"]:
            case "snap":
                path = self.snap_dir / "snap.png"
                path.write_bytes(PNG)
                return {"ok": True, "path": str(path), "size": [800, 600], "on_screen": True}
            case "dump":
                return {"ok": True, "windows": [{"index": 0, "title": "Pcode"}]}
            case "key":
                return {
                    "ok": False,
                    "error": "key needs full access; this debug socket is view-only",
                }
            case _:
                return {"ok": True, "access": "view"}

    def close(self):
        # Linux keeps a listener that a thread is blocked in accept on alive
        # through close(); shutdown wakes that accept first.
        try:
            self.server.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # macOS: a listener isn't connected.
        self.server.close()


@pytest.fixture
def app(state):
    fake = FakeApp(app_ui.socket_path(), state)
    yield fake
    fake.close()


def loaded(tmp_path):
    result = load_extension(
        Extension("app_ui", BUNDLED_DIR / "app_ui.py", "bundled"), tmp_path, ExtensionUI()
    )
    assert result.loaded, result.error
    tools = {}
    hooks = None
    for capability in result.capabilities:
        if isinstance(capability, Hooks):
            hooks = capability
        elif (toolset := capability.get_toolset()) is not None:
            tools.update(toolset.tools)
    return tools, hooks


def visible(hooks):
    defs = [ToolDefinition(name=name) for name in (*app_ui.TOOLS, "read_file")]
    return [d.name for d in asyncio.run(hooks.prepare_tools(SimpleNamespace(), defs))]


def test_tools_hidden_until_the_app_opens_its_socket(tmp_path, state):
    tools, hooks = loaded(tmp_path)
    assert set(tools) == set(app_ui.TOOLS)
    assert visible(hooks) == ["read_file"]
    assert app_ui.request("ping")["error"] == app_ui.OFF_MESSAGE

    fake = FakeApp(app_ui.socket_path(), state)
    assert visible(hooks) == [*app_ui.TOOLS, "read_file"]
    fake.close()
    # A socket file nobody answers on reads as off...
    assert not app_ui.available()
    # ...but a session that has listed the tools keeps them, for its prompt cache.
    assert visible(hooks) == [*app_ui.TOOLS, "read_file"]


def test_snapshot_returns_the_png_and_layout_and_removes_the_file(tmp_path, app, state):
    tools, _ = loaded(tmp_path)
    result = asyncio.run(tools["pcode_app_snapshot"].function(window=1, rect=[0, 0, 10, 10]))

    assert isinstance(result, ToolReturn)
    assert result.content == [BinaryContent(data=PNG, media_type="image/png")]
    assert "800x600" in result.return_value and '"title":"Pcode"' in result.return_value
    assert not (state / "snap.png").exists()
    assert app.requests[0] == {"cmd": "snap", "window": 1, "rect": [0, 0, 10, 10], "retina": False}


def test_command_passes_through_and_reports_refusals(tmp_path, app):
    tools, _ = loaded(tmp_path)
    command = tools["pcode_app_command"].function

    assert json.loads(asyncio.run(command(cmd="ping")))["access"] == "view"
    refused = json.loads(asyncio.run(command(cmd="key", args={"keys": "cmd+q"})))
    assert refused["ok"] is False and "view-only" in refused["error"]
    assert app.requests[-1] == {"cmd": "key", "keys": "cmd+q"}
    assert "pcode_app_snapshot" in asyncio.run(command(cmd="snap"))

    asyncio.run(command(cmd="wait", args={"pattern": "x", "timeout": 1e9}))
    assert app.requests[-1]["timeout"] == app_ui.MAX_WAIT_SECONDS
