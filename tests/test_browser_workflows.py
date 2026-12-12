import asyncio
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
