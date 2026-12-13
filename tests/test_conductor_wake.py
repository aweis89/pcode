"""Exercise the real detached host without starting a provider turn or touching the live app."""

import asyncio
import json
import sys
import tempfile

from pcode.conductor_tools import conductor_state_dir
from pcode.host_protocol import list_hosts
from pcode.preferences import save_preferences
from pcode.profiles import DEFAULT_PROFILE_ID
from pcode.remote import request_host, stop_entry
from pcode.sessions import SavedSession


def test_concurrent_requests_and_app_share_one_detached_host(tmp_path, monkeypatch):
    from pcode.conductor_start import ensure_conductor

    async def run():
        saved = SavedSession.create("test", conductor_state_dir(DEFAULT_PROFILE_ID))
        session_id = saved.info.id
        saved.close()
        try:
            app = await asyncio.create_subprocess_exec(
                sys.executable,
                "-P",
                "-c",
                "from pcode.cli import main; main()",
                "--host",
                "--spawn-only",
                "--conductor",
                "-c",
                session_id,
                stdout=asyncio.subprocess.PIPE,
            )
            entries = await asyncio.gather(
                *(ensure_conductor(DEFAULT_PROFILE_ID) for _ in range(8))
            )
            output, _ = await asyncio.wait_for(app.communicate(), 60)
            assert app.returncode == 0, output
            assert json.loads(output)["id"] == entries[0].id
            entry = entries[0]
            assert {h.id for h in entries} == {entry.id}
            assert entry.conductor and entry.profile_id == DEFAULT_PROFILE_ID
            snapshot = await request_host(entry, "peek")
            assert not snapshot["startup_pending"] and not snapshot["startup_error"]
            assert snapshot["attached"] == 0
            assert snapshot["session_id"] == session_id
            assert [h.id for h in list_hosts(include_conductor=True)] == [entry.id]
        finally:
            for host in list_hosts(include_conductor=True):
                await stop_entry(host, keep_worktree=True)

    # Keep the Unix socket name short enough on macOS.
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcw-") as directory:
        monkeypatch.setenv("HOME", str(tmp_path))
        monkeypatch.setenv("PCODE_HOST_DIR", directory)
        monkeypatch.setenv("PCODE_SPARE_HOST", "0")
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
        monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.chdir(tmp_path)
        save_preferences(conductor_model="test")
        asyncio.run(run())
