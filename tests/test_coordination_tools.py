"""Exercise the bundled session and Conductor surfaces together, without real deployments."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.exceptions import ToolFailed

from pcode import coordination_tools as coordination
from pcode.conductor_tools import conductor_state_dir, load_conductor_extensions
from pcode.ext import ExtensionUI
from pcode.host_protocol import HostEntry
from pcode.profiles import active_profile_id


def context(session):
    return SimpleNamespace(conversation_id=session, agent=None)


@pytest.fixture
def inbox(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    hosts = []
    monkeypatch.setattr(coordination, "list_hosts", lambda **kwargs: hosts)
    send = AsyncMock(return_value="sent")
    monkeypatch.setattr(coordination, "send_nowait", send)
    notices = []
    ui = ExtensionUI(notify=lambda text, level: notices.append(text))
    loaded = load_conductor_extensions(conductor_state_dir(active_profile_id()), ui)
    tools = {
        tool.name: tool.function
        for cap in loaded.capabilities
        for tool in getattr(cap, "tools", ())
        if hasattr(tool, "function")
    }
    assert "request_conductor" not in tools
    tools.update({t.name: t.function for t in coordination.requester_tools(tmp_path)})
    summary = next(cmd.handler for cmd in loaded.commands if cmd.name == "/coordination")
    return tools, hosts, send, notices, summary


@pytest.mark.anyio
async def test_leave_active_deploy_alone_then_batch_pending(inbox, tmp_path):
    tools, hosts, send, notices, summary = inbox
    for profile in ("other", active_profile_id()):
        hosts.append(HostEntry(profile, 1, "m", "global", conductor=True, profile_id=profile))
    hosts.append(HostEntry("wrong", 1, "m", str(tmp_path), session_id="a", profile_id="other"))
    for name in "abcd":
        # A resumed session can move between worktrees while a request is active.
        hosts.append(
            HostEntry(
                name,
                1,
                "m",
                str(tmp_path / "linked"),
                session_id=name,
                profile_id=active_profile_id(),
            )
        )
    ctx = context("global")

    async def submit(name):
        row = await tools["request_conductor"](context(name), "ensure live", "staging", name)
        assert send.call_args.args[0].profile_id == active_profile_id()
        assert "ensure live" not in send.call_args.args[1]
        assert send.call_args.kwargs["mode"] == "queue"
        return row["id"]

    first = await submit("a")
    claim = tools["claim_requests"]
    finish = tools["finish_requests"]
    (active,) = await claim(ctx, [first], "a", "approval A", {first: "identical"})
    ids = [await submit(name) for name in "bcd"]
    coverage = dict.fromkeys(ids, "checked against artifact manifest D")
    with pytest.raises(ModelRetry, match="active"):
        await claim(ctx, ids, "d", "approval D", coverage)
    summary("")
    assert notices[-1].count("pending") == 3 and "active" in notices[-1]
    await finish(ctx, active["batch_id"], True, "rollout healthy", "a")
    assert send.call_args.args[0].id == "a"
    batch = await claim(ctx, ids, "d", "approval D", coverage)
    send.reset_mock()
    with pytest.raises(ModelRetry, match="observed"):
        await finish(ctx, batch[0]["batch_id"], True, "rollout healthy", "b")
    send.assert_not_called()
    await finish(ctx, batch[0]["batch_id"], True, "rollout healthy", "d")
    assert [c.args[0].session_id for c in send.call_args_list] == list("bcd")
    assert await tools["list_coordination"](ctx) == []
    summary("all")
    assert notices[-1].count("succeeded") == 4
    (result,) = await tools["my_requests"](context("b"), True)
    assert result["observed_revision"] == "d" and result["revision"] == "b"


@pytest.mark.anyio
async def test_offline_recovery_and_pending_ownership(inbox, monkeypatch):
    tools, _, send, _, _ = inbox
    row = await tools["request_conductor"](context("a.btw-12345678"), "run tests", "app")
    assert "offline" in row["notification"]
    send.assert_not_called()
    with pytest.raises(ModelRetry):
        await tools["cancel_request"](context("b"), row["id"])
    with monkeypatch.context() as other:
        other.setenv("PCODE_PROFILE_ID", "another-profile")
        assert not await tools["list_coordination"](context("global"))
    assert (await tools["cancel_request"](context("a"), row["id"]))["status"] == "cancelled"
    with pytest.raises(ToolFailed, match="not workers"):
        await tools["list_coordination"](SimpleNamespace(agent=SimpleNamespace(name="worker")))
