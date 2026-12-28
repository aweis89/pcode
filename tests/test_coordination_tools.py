"""Exercise the bundled session and Conductor surfaces together, without real deployments."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.exceptions import ToolFailed

from pcode import coordination_tools as coordination
from pcode.conductor_tools import conductor_state_dir, load_conductor_extensions
from pcode.coordination import Coordination
from pcode.ext import ExtensionUI
from pcode.host_protocol import HostEntry
from pcode.profiles import active_profile_id
from pcode.remote import HostError
from pcode.rpc import RemoteError


def context(session):
    return SimpleNamespace(conversation_id=session, agent=None)


@pytest.fixture
def inbox(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    hosts = []
    monkeypatch.setattr(coordination, "list_hosts", lambda **kwargs: hosts)

    async def fake_ensure(profile_id: str) -> HostEntry:
        return HostEntry("cond", 1, "m", "global", conductor=True, profile_id=profile_id)

    ensure = AsyncMock(side_effect=fake_ensure)
    monkeypatch.setattr(coordination, "ensure_conductor", ensure)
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
    return tools, hosts, ensure, send, notices, summary


@pytest.mark.anyio
async def test_leave_active_deploy_alone_then_batch_pending(inbox, tmp_path):
    tools, hosts, ensure, send, notices, summary = inbox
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
        assert row["notification"] == "sent"
        assert ensure.call_args.args == (active_profile_id(),)
        assert send.call_args.args[0].profile_id == active_profile_id()
        assert send.call_args.args[0].conductor is True
        assert "ensure live" not in send.call_args.args[1]
        assert send.call_args.kwargs == {"mode": "queue", "source": f"conductor:{name}"}
        return row["id"]

    first = await submit("a")
    claim = tools["claim_requests"]
    finish = tools["finish_requests"]
    (active,) = await claim(ctx, [first], "a", "approval A", {first: "identical"})

    # Duplicate of an active request does not re-ensure or re-notify Conductor.
    ensure.reset_mock()
    send.reset_mock()
    dup = await tools["request_conductor"](context("a"), "ensure live", "staging", "a")
    assert dup["id"] == first and dup["status"] == "active" and "notification" not in dup
    ensure.assert_not_awaited()
    send.assert_not_awaited()

    ids = [await submit(name) for name in "bcd"]
    coverage = dict.fromkeys(ids, "checked against artifact manifest D")
    with pytest.raises(ModelRetry, match="active"):
        await claim(ctx, ids, "d", "approval D", coverage)
    summary("")
    assert notices[-1].count("pending") == 3 and "active" in notices[-1]

    ensure.reset_mock()
    await finish(ctx, active["batch_id"], True, "rollout healthy", "a")
    ensure.assert_not_awaited()
    assert send.call_args.args[0].id == "a"
    assert send.call_args.kwargs["source"] == "conductor:global"
    assert "rollout healthy" not in send.call_args.args[1]

    batch = await claim(ctx, ids, "d", "approval D", coverage)
    send.reset_mock()
    with pytest.raises(ModelRetry, match="observed"):
        await finish(ctx, batch[0]["batch_id"], True, "rollout healthy", "b")
    send.assert_not_called()
    await finish(ctx, batch[0]["batch_id"], True, "rollout healthy", "d")
    ensure.assert_not_awaited()
    assert [c.args[0].session_id for c in send.call_args_list] == list("bcd")
    assert await tools["list_coordination"](ctx) == []
    summary("all")
    assert notices[-1].count("succeeded") == 4
    (result,) = await tools["my_requests"](context("b"), True)
    assert result["observed_revision"] == "d" and result["revision"] == "b"


@pytest.mark.anyio
async def test_same_owner_receives_one_receipt_for_covered_outcomes(inbox):
    tools, _, _, send, _, _ = inbox
    owner, conductor = context("a"), context("global")
    registered = await tools["project_resources"](owner, "shared", ["tmp/build.lock"])
    assert any(r["name"] == "shared" for r in registered)
    requests = [
        await tools["request_conductor"](owner, "install", target, rev, "includes")
        for target, rev in [("shared", "revA"), ("tmp/build.lock", "revB")]
    ]
    ids = [row["id"] for row in requests]
    assert {r["target"] for r in requests} == {"shared"}
    active = await tools["claim_requests"](
        conductor, ids, "revB", "approved scope", dict.fromkeys(ids, "manifest B")
    )
    hosts = inbox[1]
    hosts.append(
        HostEntry("local", 1, "m", "workspace", session_id="a", profile_id=active_profile_id())
    )
    send.reset_mock()
    rows = await tools["finish_requests"](
        conductor,
        active[0]["batch_id"],
        True,
        "verified install",
        "revC",
        dict.fromkeys(ids, "approved revC manifest shows both inputs"),
    )
    assert all(r["status"] == "succeeded" for r in rows)
    send.assert_awaited_once()
    receipt = send.call_args.args[1]
    assert all(key in receipt for key in [*ids, "revC"])
    assert "verified install" not in receipt


@pytest.mark.anyio
async def test_persists_pending_request_before_launching_conductor(inbox, monkeypatch):
    tools, _, ensure, send, _, _ = inbox
    monkeypatch.setenv("PCODE_PROFILE_ID", "work-profile")
    seen_before_launch = []

    async def check_saved(profile_id: str) -> HostEntry:
        store = Coordination(conductor_state_dir(profile_id) / "coordination.sqlite3")
        seen_before_launch.extend(store.list_requests())
        # Profile comparison is case-insensitive.
        return HostEntry("cond-work", 2, "m", "global", conductor=True, profile_id="work-profile")

    ensure.side_effect = check_saved

    # Validation failures never attempt to launch Conductor.
    with pytest.raises(ModelRetry):
        await tools["request_conductor"](context("a"), "deploy", "", "rev1")
    ensure.assert_not_awaited()

    row = await tools["request_conductor"](context("a"), "run tests", "app")
    assert row["status"] == "pending" and row["notification"] == "sent"
    ensure.assert_awaited_once_with("WORK-PROFILE")
    assert len(seen_before_launch) == 1
    assert seen_before_launch[0]["id"] == row["id"]
    assert seen_before_launch[0]["status"] == "pending"
    assert send.call_args.args[0].id == "cond-work"


@pytest.mark.anyio
async def test_launch_failure_preserves_request_and_ownership(inbox, monkeypatch):
    tools, _, ensure, send, _, _ = inbox
    ensure.side_effect = HostError("No model configured for Conductor; set conductor_model.")

    row = await tools["request_conductor"](context("a.btw-12345678"), "run tests", "app")
    assert row["status"] == "pending"
    assert "No model configured for Conductor; set conductor_model" in row["notification"]
    assert "saved" in row["notification"].lower()
    assert row["notification"] not in ("sent", "queued")
    ensure.assert_awaited_once_with(active_profile_id())
    send.assert_not_called()

    (saved,) = await tools["my_requests"](context("a"))
    assert saved["id"] == row["id"] and saved["status"] == "pending"
    with pytest.raises(ModelRetry):
        await tools["cancel_request"](context("b"), row["id"])
    with monkeypatch.context() as other:
        other.setenv("PCODE_PROFILE_ID", "another-profile")
        assert not await tools["list_coordination"](context("global"))
    assert (await tools["cancel_request"](context("a"), row["id"]))["status"] == "cancelled"
    with pytest.raises(ToolFailed, match="not workers"):
        await tools["list_coordination"](SimpleNamespace(agent=SimpleNamespace(name="worker")))


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("returned", "expected_fragment"),
    [
        (HostEntry("c", 1, "m", "global", conductor=True, profile_id="OTHER"), "profile mismatch"),
        (HostEntry("c", 1, "m", "global", conductor=True, profile_id=""), "profile mismatch"),
        (
            HostEntry("h", 1, "m", "global", conductor=False, profile_id=active_profile_id()),
            "not return a Conductor host",
        ),
    ],
)
async def test_rejects_mismatched_or_non_conductor_host(inbox, returned, expected_fragment):
    tools, _, ensure, send, _, _ = inbox
    ensure.side_effect = None
    ensure.return_value = returned

    row = await tools["request_conductor"](context("a"), "build app", "app-build")
    assert row["status"] == "pending"
    assert expected_fragment in row["notification"]
    assert "saved" in row["notification"].lower()
    ensure.assert_awaited_once_with(active_profile_id())
    send.assert_not_called()
    (saved,) = await tools["my_requests"](context("a"))
    assert saved["id"] == row["id"]


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("error", "expected_reason"),
    [
        (HostError("connection reset by peer"), "connection reset by peer"),
        (RemoteError("RuntimeError", "queue busy"), "queue busy"),
        (OSError("broken pipe"), "broken pipe"),
        (TimeoutError(), "TimeoutError"),
    ],
)
async def test_ambiguous_delivery_reports_reason_without_relaunch(inbox, error, expected_reason):
    tools, _, ensure, send, _, _ = inbox
    send.side_effect = error

    row = await tools["request_conductor"](context("a"), "deploy", "staging", "rev1")
    assert row["status"] == "pending"
    assert "delivery unconfirmed" in row["notification"]
    assert expected_reason in row["notification"]
    assert "saved" in row["notification"].lower()
    # Must never relaunch Conductor or resend when delivery may have reached it.
    ensure.assert_awaited_once_with(active_profile_id())
    send.assert_awaited_once()
    (saved,) = await tools["my_requests"](context("a"))
    assert saved["id"] == row["id"]


@pytest.mark.anyio
async def test_completion_never_launches_offline_requester(inbox, tmp_path):
    tools, hosts, ensure, send, _, _ = inbox
    # Only a wrong-profile host and a Conductor host exist, not the live requester.
    hosts.extend(
        [
            HostEntry("wrong", 1, "m", str(tmp_path), session_id="a", profile_id="OTHER"),
            HostEntry(
                "cond",
                2,
                "m",
                "global",
                session_id="a",
                conductor=True,
                profile_id=active_profile_id(),
            ),
        ]
    )
    row = await tools["request_conductor"](context("a"), "run tests", "app")
    (active,) = await tools["claim_requests"](context("global"), [row["id"]])

    ensure.reset_mock()
    send.reset_mock()
    (done,) = await tools["finish_requests"](context("global"), active["batch_id"], True, "passed")
    assert done["status"] == "succeeded"
    assert "offline" in done["notification"]
    ensure.assert_not_awaited()
    send.assert_not_awaited()

    # Live requester delivery error is also reported truthfully without relaunching.
    hosts.append(
        HostEntry("live-b", 3, "m", str(tmp_path), session_id="b", profile_id=active_profile_id())
    )
    row_b = await tools["request_conductor"](context("b"), "run tests", "app")
    (active_b,) = await tools["claim_requests"](context("global"), [row_b["id"]])
    ensure.reset_mock()
    send.reset_mock()
    send.side_effect = TimeoutError("timed out")
    (done_b,) = await tools["finish_requests"](
        context("global"), active_b["batch_id"], False, "failed check"
    )
    assert done_b["status"] == "failed"
    assert "delivery unconfirmed" in done_b["notification"]
    assert "timed out" in done_b["notification"]
    ensure.assert_not_awaited()
    send.assert_awaited_once()
