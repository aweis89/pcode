import asyncio
import hashlib
import json
from unittest.mock import AsyncMock, call

from pcode.browser_workflows import PaneWorkflows


def test_workflow_rebinds_targets_and_never_records_values():
    async def run():
        page = {
            "ok": True,
            "tab_id": "A",
            "target_ids": {"@e1": "a", "@e2": "a", "@e42": "a"},
            "url": "https://example.org/",
            "elements": '@e1 [input] "Name"',
        }
        rpc = AsyncMock(
            side_effect=[
                page,
                {"ok": True},
                {"ok": True, "status": "resumed", "tab_id": "A"},
                dict(page, elements='@e42 [input] "Name"'),
                {"ok": True},
            ]
        )
        workflows = PaneWorkflows(rpc)
        await workflows.browser_workflow("start", "sample")
        await workflows.call("type", {"ref": "e1", "text": "original"})
        await workflows.browser_workflow("stop")
        assert "original" not in repr(workflows.saved)
        assert "example.org" not in repr(workflows.saved)
        assert "Replayed" in await workflows.browser_workflow("replay", "sample", ["replacement"])
        assert rpc.call_args == call(
            "type", {"ref": "@e42", "tab_id": "A", "text": "replacement", "submit": False}
        )

    asyncio.run(run())


def test_workflow_stops_at_ambiguity_changed_page_or_refused_approval():
    async def run():
        page = {
            "ok": True,
            "tab_id": "A",
            "target_ids": {"@e1": "a", "@e2": "a", "@e42": "a"},
            "url": "https://example.org/",
            "elements": '@e1 [button] "Next"',
        }
        rpc = AsyncMock(
            side_effect=[
                dict(page, elements=page["elements"] + '\n@e2 [button] "Next"'),
                page,
                {"ok": True},
                {"ok": False},
                {"ok": True, "status": "resumed", "tab_id": "A"},
                dict(page, url="https://other.example.org/"),
                {"ok": True, "status": "resumed", "tab_id": "A"},
                dict(page, target_ids={"@e1": "different"}),
            ]
        )
        workflows = PaneWorkflows(rpc)
        await workflows.browser_workflow("start", "sample")
        assert not (await workflows.call("click", {"ref": "@e1"}))["ok"]
        assert (await workflows.call("click", {"ref": "@e1"}))["ok"]
        await workflows.browser_workflow("stop")
        assert "cancelled" in await workflows.browser_workflow("replay", "sample")
        assert "Stopped" in await workflows.browser_workflow("replay", "sample")
        assert "Stopped" in await workflows.browser_workflow("replay", "sample")
        assert sum(c.args[0] == "click" for c in rpc.call_args_list) == 1

    asyncio.run(run())


def _record(workflows, rpc_page):
    async def run():
        await workflows.browser_workflow("start", "sample")
        await workflows.call("type", {"ref": "e1", "text": "hunter2-secret"})
        return await workflows.browser_workflow("stop")

    return asyncio.run(run())


_PAGE = {
    "ok": True,
    "tab_id": "A",
    "target_ids": {"@e1": "a"},
    "url": "https://example.org/private?token=abc",
    "elements": '@e1 [input] "Name"',
}


def test_saved_workflows_persist_across_instances_without_values(tmp_path):
    path = tmp_path / "wf.json"
    rpc = AsyncMock(side_effect=[_PAGE, {"ok": True}])
    assert "Saved sample: 1 steps" in _record(PaneWorkflows(rpc, path), _PAGE)

    raw = path.read_text()
    assert "hunter2" not in raw and "example.org" not in raw and "token" not in raw
    assert oct(path.stat().st_mode & 0o777) == "0o600"
    assert not list(tmp_path.glob(".tmp-*"))

    async def replay():
        rpc2 = AsyncMock(
            side_effect=[{"ok": True, "status": "resumed", "tab_id": "A"}, _PAGE, {"ok": True}]
        )
        fresh = PaneWorkflows(rpc2, path)
        assert "sample: 1 steps" in await fresh.browser_workflow("list")
        assert "Replayed 1" in await fresh.browser_workflow("replay", "sample", ["new"])
        assert rpc2.call_args == call(
            "type", {"ref": "@e1", "tab_id": "A", "text": "new", "submit": False}
        )
        assert await fresh.browser_workflow("delete", "sample") == "Deleted."

    asyncio.run(replay())
    assert asyncio.run(PaneWorkflows(AsyncMock(), path).browser_workflow("list")) == (
        "No workflows."
    )


def test_default_path_is_under_state_dir():
    import os

    from pcode.browser_workflows import workflows_path

    assert workflows_path().is_relative_to(os.environ["XDG_STATE_HOME"])
    assert PaneWorkflows(AsyncMock()).path == workflows_path()


def test_corrupt_missing_or_invalid_file_is_tolerated(tmp_path):
    path = tmp_path / "wf.json"
    assert PaneWorkflows(AsyncMock(), path).saved == {}
    for garbage in ("{not json", "[]", '{"workflows": []}', "\xff"):
        path.write_text(garbage, encoding="latin-1")
        assert PaneWorkflows(AsyncMock(), path).saved == {}

    good = {"action": "click", "target": "ab" * 32, "checked": True, "submit": False}
    path.write_text(
        json.dumps(
            {
                "version": 1,
                "workflows": {
                    "ok": [good],
                    "bad-action": [dict(good, action="navigate")],
                    "bad-target": [dict(good, target="zz")],
                    "short-target": [dict(good, target="ab")],
                    "bad-flag": [dict(good, checked="yes")],
                    "empty": [],
                    "too-long": [good] * 21,
                    "x" * 65: [good],
                    " ": [good],
                    **{f"extra{i}": [good] for i in range(30)},
                },
            }
        )
    )
    saved = PaneWorkflows(AsyncMock(), path).saved
    assert "ok" in saved and len(saved) == 20
    assert not any(n.startswith(("bad", "short")) or n in {"empty", "too-long", " "} for n in saved)


def test_failed_save_reports_an_error_and_keeps_nothing(tmp_path):
    blocker = tmp_path / "file"
    blocker.write_text("")
    workflows = PaneWorkflows(AsyncMock(side_effect=[_PAGE, {"ok": True}]), blocker / "wf.json")
    assert _record(workflows, _PAGE).startswith("Error: could not save")
    assert asyncio.run(workflows.browser_workflow("list")) == "No workflows."


def test_digests_are_keyed_per_install(tmp_path):
    path = tmp_path / "wf.json"
    rpc = AsyncMock(side_effect=[_PAGE, {"ok": True}])
    _record(PaneWorkflows(rpc, path), _PAGE)
    key = path.with_suffix(".key")
    assert len(key.read_bytes()) == 32 and oct(key.stat().st_mode & 0o777) == "0o600"
    target = json.loads(path.read_text())["workflows"]["sample"][0]["target"]
    plain = hashlib.sha256(b'https://example.org/private?token=abc\0[input] "Name"\0a')
    assert target != plain.hexdigest()

    # A different key (another install, or a lost key file) can't rebind the target.
    key.write_bytes(b"x" * 32)
    rpc2 = AsyncMock(side_effect=[{"ok": True, "status": "resumed", "tab_id": "A"}, _PAGE])
    result = asyncio.run(PaneWorkflows(rpc2, path).browser_workflow("replay", "sample", ["v"]))
    assert result == "Stopped before step 1: page or target changed."


def test_sessions_see_each_other_and_never_overwrite_a_name(tmp_path):
    path = tmp_path / "wf.json"
    mine = PaneWorkflows(AsyncMock(side_effect=[_PAGE, {"ok": True}]), path)
    other = PaneWorkflows(AsyncMock(side_effect=[_PAGE, {"ok": True}]), path)

    async def start():
        await mine.browser_workflow("start", "sample")
        await mine.call("type", {"ref": "e1", "text": "x"})

    async def finish():
        assert "Another session saved sample" in await mine.browser_workflow("stop")
        assert "sample: 1 steps" in await mine.browser_workflow("list")

    asyncio.run(start())
    assert "Saved" in _record(other, _PAGE)
    asyncio.run(finish())


def test_file_from_another_version_is_never_overwritten(tmp_path):
    path = tmp_path / "wf.json"
    path.write_text('{"version": 2, "workflows": {}}')
    message = _record(PaneWorkflows(AsyncMock(side_effect=[_PAGE, {"ok": True}]), path), _PAGE)
    assert "another pcode version" in message
    assert path.read_text() == '{"version": 2, "workflows": {}}'


def test_recording_rejects_cross_origin_frame_ref_with_clear_error(tmp_path):
    rpc = AsyncMock()
    workflows = PaneWorkflows(rpc, tmp_path / "wf.json")

    async def run():
        assert await workflows.browser_workflow("start", "sample") == "Recording sample."
        return await workflows.call("click", {"ref": "@f2:e5"})

    result = asyncio.run(run())
    assert result["ok"] is False
    assert "main-frame" in result["error"]
    assert "@fN:eM" in result["error"]
    rpc.assert_not_awaited()
