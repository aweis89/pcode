"""Tests for `pcode.notifications` and the bundled `notify` extension."""

from __future__ import annotations

import asyncio
import json
import os
import time
from types import SimpleNamespace

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.exceptions import ToolFailed

from pcode import notifications as notif
from pcode.aside_guard import AsideGuard
from pcode.ext import ExtensionAPI
from pcode.extensions import notify as notify_ext
from pcode.sessions import SavedSession


class _FakeUI:
    def __init__(self) -> None:
        self.notices: list[tuple[str, str]] = []

    def notify(self, text: str, level: str = "info") -> None:
        self.notices.append((text, level))


def _make_api(tmp_path, *, is_worker: bool = False):
    session_dir = tmp_path / "sessions"
    session_dir.mkdir(exist_ok=True)
    ui = _FakeUI()
    api = ExtensionAPI(
        "notify",
        tmp_path / "repo",
        ui=ui,
        is_worker=is_worker,
        session_dir=session_dir,
    )
    notify_ext.setup(api)
    return api, ui, session_dir


def _tool_fn(api: ExtensionAPI, name: str = "notify_user"):
    for cap in api.capabilities():
        inner = getattr(cap, "wrapped", cap)
        tools = getattr(inner, "tools", ())
        for tool in tools:
            if getattr(tool, "name", None) == name:
                return tool.function
    raise AssertionError(f"{name} tool not registered")


def test_publish_writes_attention_and_event_and_clears(tmp_path, monkeypatch):
    session_dir = tmp_path / "sessions"
    sid = "sess-123"
    (session_dir / sid).mkdir(parents=True)
    event_dir = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(event_dir))

    ev = notif.publish(
        session_dir=session_dir,
        session_id=sid,
        kind="question",
        message="  CI failed on   master  ",
        question="Should I merge anyway?",
        options=["Merge anyway", "Hold", "Merge anyway", ""],
        workspace="/tmp/repo",
        title="Fix build",
    )

    assert ev.kind == "question"
    assert ev.message == "CI failed on master"
    assert ev.question == "Should I merge anyway?"
    assert ev.options == ("Merge anyway", "Hold")

    loaded = notif.load_attention(session_dir, sid)
    assert loaded == ev

    events = list(event_dir.glob("*.json"))
    assert len(events) == 1
    payload = json.loads(events[0].read_text())
    assert payload["id"] == ev.id
    assert payload["options"] == ["Merge anyway", "Hold"]

    assert notif.clear_attention(session_dir, sid) is True
    assert notif.load_attention(session_dir, sid) is None
    assert notif.clear_attention(session_dir, sid) is False


def test_partial_answers_are_bound_to_the_open_request(tmp_path):
    from pcode.host import _Client
    from pcode.mobile_sessions import _question_payload

    directory = tmp_path / "session"
    directory.mkdir()
    event = notif.publish(
        session_dir=tmp_path,
        session_id=directory.name,
        kind="question",
        message="Store, Checks",
        event_dir=tmp_path / "events",
        questions=(notif.AskedQuestion("Which?", "Store"), notif.AskedQuestion("Run?", "Checks")),
        tool_call_id="call-1",
    )
    session = SimpleNamespace(directory=directory, info=SimpleNamespace(id=directory.name))
    sent = []

    def submit(text, mode, *, source):
        assert source == "question_reply"
        if text == "fail":
            raise RuntimeError("not accepted")
        sent.append((text, mode))
        notif.message_arrived(tmp_path, directory.name, source)

    controller = SimpleNamespace(runtime=SimpleNamespace(session=session), submit=submit)
    host = SimpleNamespace(
        entry=SimpleNamespace(session_id=session.info.id),
        controller=controller,
        touch=lambda _: None,
    )
    client = _Client(host, 1)
    checks = {"header": "Checks", "question": "Run?", "picked": [], "typed": "", "skipped": True}
    store = {
        "header": "Store",
        "question": "Which?",
        "picked": [],
        "typed": "File",
        "skipped": False,
    }
    with pytest.raises(RuntimeError, match="not accepted"):
        client.submit("fail", "steering", event.id, 0, {"1": checks})
    assert notif.load_attention(tmp_path, directory.name) == event
    client.submit("first", "steering", event.id, 0, {"1": checks})
    notif.message_arrived(tmp_path, directory.name, "job")
    saved = notif.load_attention(tmp_path, directory.name)
    assert saved.id == event.id and saved.tool_call_id == "call-1"
    assert saved.sent_answers == {"1": checks}
    mobile = _question_payload(saved, directory.name)
    assert mobile["id"] != event.id and mobile["partial"] and not mobile["context"]
    assert [q["header"] for q in mobile["questions"]] == ["Store"]
    for identity, count in [(event.id, 0), (event.id, 1), ("other", 1)]:
        with pytest.raises(ValueError, match="changed"):
            client.submit("duplicate", "queue", identity, count, {"1": checks})
    with pytest.raises(ValueError, match="changed"):
        client.submit("stale phone reply", "steering", event.id, 0)
    client.submit("last", "queue", event.id, 1, {"0": store})
    assert sent == [("first", "steering"), ("last", "queue")]
    assert notif.load_attention(tmp_path, directory.name) is None
    with pytest.raises(ValueError, match="changed"):
        client.submit("phone duplicate", "steering", event.id, 0)

    newer = notif.publish(
        session_dir=tmp_path,
        session_id=directory.name,
        kind="question",
        message="New decision",
        event_dir=tmp_path / "events",
        questions=event.questions,
    )
    notif.message_arrived(tmp_path, directory.name, "question_reply")
    assert notif.load_attention(tmp_path, directory.name) == newer
    client.submit("phone", "steering", newer.id, 0)
    with pytest.raises(ValueError, match="changed"):
        client.submit("mac duplicate", "steering", newer.id, 0, {"0": store, "1": checks})

    latest = notif.publish(
        session_dir=tmp_path,
        session_id=directory.name,
        kind="question",
        message="Last decision",
        event_dir=tmp_path / "events",
        questions=event.questions,
    )
    client.submit("partial", "steering", latest.id, 0, {"1": checks})
    notif.message_arrived(tmp_path, directory.name)  # Plain text closes the rest.
    assert not notif.has_open_question(tmp_path, directory.name)
    with pytest.raises(ValueError, match="changed"):
        client.submit("stale", "queue", latest.id, 1, {"0": store})


def test_info_kind_emits_event_without_attention_flag(tmp_path, monkeypatch):
    session_dir = tmp_path / "sessions"
    sid = "sess-info"
    (session_dir / sid).mkdir(parents=True)
    event_dir = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(event_dir))

    ev = notif.publish(
        session_dir=session_dir,
        session_id=sid,
        kind="info",
        message="Deployment completed cleanly",
    )

    assert notif.load_attention(session_dir, sid) is None
    events = list(event_dir.glob("*.json"))
    assert len(events) == 1
    assert json.loads(events[0].read_text())["id"] == ev.id


def test_path_traversal_and_nul_session_id_are_rejected(tmp_path):
    assert notif.attention_path(tmp_path, "../escape") is None
    assert notif.attention_path(tmp_path, "a/b") is None
    assert notif.attention_path(tmp_path, "bad\x00id") is None
    assert notif.load_attention(tmp_path, "../escape") is None
    assert notif.load_attention(tmp_path, "bad\x00id") is None


def test_long_options_deduplicate_after_truncation(tmp_path, monkeypatch):
    session_dir = tmp_path / "sessions"
    sid = "sess-long"
    (session_dir / sid).mkdir(parents=True)
    event_dir = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(event_dir))

    prefix = "A" * notif.MAX_OPTION_CHARS
    ev = notif.publish(
        session_dir=session_dir,
        session_id=sid,
        kind="question",
        message="Choose",
        options=[prefix + " first", prefix + " second", "Short"],
    )
    assert ev.options == (prefix, "Short")


def test_symlink_drop_dir_is_skipped(tmp_path):
    real_dir = tmp_path / "real"
    real_dir.mkdir()
    link_dir = tmp_path / "link"
    link_dir.symlink_to(real_dir)

    notif.publish(
        session_dir=None,
        session_id="",
        kind="info",
        message="Hello",
        event_dir=link_dir,
    )
    assert list(real_dir.iterdir()) == []


def test_prune_events_drops_old_and_keeps_fresh(tmp_path):
    old = tmp_path / "old.json"
    fresh = tmp_path / "fresh.json"
    old.write_text("{}")
    fresh.write_text("{}")
    stale_time = time.time() - 900
    os.utime(old, (stale_time, stale_time))

    notif.prune_events(tmp_path, max_age=600.0)
    assert not old.exists()
    assert fresh.exists()


def test_extension_skips_workers_and_bridges_to_acp(tmp_path):
    worker_api, _, _ = _make_api(tmp_path, is_worker=True)
    assert worker_api.capabilities() == []

    main_api, _, _ = _make_api(tmp_path, is_worker=False)
    assert main_api.bridge_to_acp is True
    assert _tool_fn(main_api) is not None


def test_extension_tool_and_side_guard(tmp_path, monkeypatch):
    from pcode.aside_guard import REFUSED_TOOLS

    assert "notify_user" in REFUSED_TOOLS
    event_dir = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(event_dir))
    api, ui, session_dir = _make_api(tmp_path)
    sid = "sess-main"
    (session_dir / sid).mkdir(parents=True)
    fn = _tool_fn(api)

    ctx = SimpleNamespace(conversation_id=sid, agent=None, capabilities={})

    # Empty message triggers ModelRetry
    with pytest.raises(ModelRetry):
        asyncio.run(fn(ctx, "   "))

    # Side question is refused
    side_ctx = SimpleNamespace(
        conversation_id=sid,
        agent=None,
        capabilities={"aside": AsideGuard()},
    )
    with pytest.raises(ToolFailed):
        asyncio.run(fn(side_ctx, "Hello"))

    # Normal question call persists attention + emits event + ui notice
    reply = asyncio.run(
        fn(
            ctx,
            "Need deployment target",
            kind="question",
            question="Deploy to staging or prod?",
            options=["Staging", "Production"],
        )
    )
    assert "Notified user (question)" in reply
    assert len(ui.notices) == 1
    assert "Need deployment target" in ui.notices[0][0]
    attn = notif.load_attention(session_dir, sid)
    assert attn is not None
    assert attn.options == ("Staging", "Production")

    # Clearing removes persisted attention cleanly
    assert notif.clear_attention(session_dir, sid) is True
    assert notif.load_attention(session_dir, sid) is None


def test_conductor_fallback_elevates_attention_to_waiting(tmp_path, monkeypatch):
    from pcode import conductor_tools
    from pcode.host_protocol import HostEntry

    session_dir = tmp_path / "sessions"
    sid = "sess-attn"
    (session_dir / sid).mkdir(parents=True)
    event_dir = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_SESSION_DIR", str(session_dir))
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(event_dir))

    notif.publish(
        session_dir=session_dir,
        session_id=sid,
        kind="question",
        message="Need decision",
        question="A or B?",
        options=["A", "B"],
    )

    entry = HostEntry(
        id="h1",
        pid=os.getpid(),
        model="preview",
        workspace=str(tmp_path),
        session_id=sid,
        state="idle",
        title="My task",
        outcome="done",
    )
    monkeypatch.setattr(conductor_tools, "discover_hosts", lambda: [entry])
    monkeypatch.setattr(conductor_tools, "list_stopped", lambda: [])

    res = conductor_tools._fallback_sessions(state="waiting")
    assert res["count"] == 1
    assert res["sessions"][0]["activity"] == "waiting"
    assert res["sessions"][0]["attention"]["question"] == "A or B?"


def _ask(tmp_path, monkeypatch, questions, **kwargs):
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(tmp_path / "notifications"))
    api, ui, session_dir = _make_api(tmp_path)
    (session_dir / "sess-ask").mkdir()
    ctx = SimpleNamespace(conversation_id="sess-ask", agent=None, capabilities={})
    asked = [notify_ext.Question(**{"multi_select": False, **question}) for question in questions]
    result = asyncio.run(_tool_fn(api, "ask_user")(ctx, asked, **kwargs))
    return result, ui, notif.load_attention(session_dir, "sess-ask")


def test_ask_user_records_one_question_for_every_surface(tmp_path, monkeypatch):
    result, ui, flag = _ask(
        tmp_path,
        monkeypatch,
        [
            {
                "question": "Which store?",
                "options": [
                    {"label": "SQLite", "description": "One file", "recommended": True},
                    {"label": "Postgres"},
                ],
            }
        ],
        context="The cache needs a home.",
    )
    assert "displayed inline" in result
    assert "new user messages" in result
    assert flag.kind == "question"
    assert flag.message == "The cache needs a home."
    # The menu bar and macOS alerts read only these two.
    assert flag.question == "Which store?"
    assert flag.options == ("SQLite", "Postgres")
    assert flag.questions[0].options[0] == notif.QuestionOption("SQLite", "One file", True)
    text = ui.notices[0][0]
    assert "1. SQLite (recommended) — One file" in text
    assert "2. Postgres" in text


def test_several_questions_offer_no_flat_options(tmp_path, monkeypatch):
    _, _, flag = _ask(
        tmp_path,
        monkeypatch,
        [
            {"question": "Which store?", "header": "Store", "options": [{"label": "SQLite"}]},
            {
                "question": "Which checks?",
                "header": "Checks",
                "options": [{"label": "Lint"}, {"label": "Tests"}],
                "multi_select": True,
            },
        ],
    )
    # One of these buttons would answer only half of what was asked.
    assert flag.options == ()
    assert flag.question == ""
    assert flag.message == "Store, Checks"
    assert [question.multi_select for question in flag.questions] == [False, True]


def test_multi_select_question_offers_no_flat_options(tmp_path, monkeypatch):
    options = [{"label": "Lint"}, {"label": "Tests"}]
    _, _, flag = _ask(
        tmp_path,
        monkeypatch,
        [{"question": "Which checks?", "options": options, "multi_select": True}],
    )
    assert flag.options == ()
    assert flag.question == "Which checks?"


def test_an_agent_must_say_whether_answers_go_together():
    schema = notify_ext.Question.model_json_schema()
    assert "multi_select" in schema["required"]
    assert schema["properties"]["multi_select"]["description"]


@pytest.mark.parametrize("questions", [[], [{"question": " "}], [{"question": "Q?"}] * 5])
def test_ask_user_rejects_unusable_questions(tmp_path, monkeypatch, questions):
    with pytest.raises(ModelRetry):
        _ask(tmp_path, monkeypatch, questions)


def test_ask_user_refuses_side_questions(tmp_path):
    api, _, _ = _make_api(tmp_path)
    ctx = SimpleNamespace(
        conversation_id="s", agent=None, capabilities={"aside_guard": AsideGuard()}
    )
    with pytest.raises(ToolFailed):
        asyncio.run(
            _tool_fn(api, "ask_user")(
                ctx, [notify_ext.Question(question="Why?", multi_select=False)]
            )
        )


def test_malformed_saved_questions_are_dropped():
    raw = {
        "kind": "question",
        "message": "Pick",
        "questions": [None, {"question": ""}, {"question": "Q?", "options": ["A", "A", 3, {}]}],
    }
    loaded = notif.SessionNotification.from_dict(raw)
    assert [question.question for question in loaded.questions] == ["Q?"]
    assert [option.label for option in loaded.questions[0].options] == ["A", "3"]


def test_only_a_real_message_settles_a_question(tmp_path, monkeypatch):
    _ask(tmp_path, monkeypatch, [{"question": "Which store?"}])
    session_dir = tmp_path / "sessions"
    for source in ("job", "schedule", "side", "side:abcd1234"):
        notif.message_arrived(session_dir, "sess-ask", source)
        assert notif.has_open_question(session_dir, "sess-ask")
    notif.message_arrived(session_dir, "sess-ask")
    assert not notif.has_open_question(session_dir, "sess-ask")
    # Work moving again does settle a blocker.
    notif.publish(session_dir=session_dir, session_id="sess-ask", kind="blocked", message="No key")
    notif.message_arrived(session_dir, "sess-ask", "job")
    assert notif.load_attention(session_dir, "sess-ask") is None


def test_a_dead_hosts_hand_over_is_dropped_when_the_session_opens(tmp_path):
    saved = SavedSession.create("test", tmp_path, tmp_path / "sessions")
    directory, root, identity = saved.directory, saved.directory.parent, saved.info.id
    for kind, kept in (("handover", False), ("question", True)):
        notif.publish(session_dir=root, session_id=identity, kind=kind, message="Sign in")
        saved.close()
        saved = SavedSession(directory, saved.info)
        assert (notif.load_attention(root, identity) is not None) == kept
    saved.close()


def test_an_open_question_is_not_replaced(tmp_path, monkeypatch):
    _, _, first = _ask(tmp_path, monkeypatch, [{"question": "Which store?"}])
    api, _, session_dir = _make_api(tmp_path)
    ctx = SimpleNamespace(conversation_id="sess-ask", agent=None, capabilities={})
    with pytest.raises(ToolFailed, match="Not asked"):
        asyncio.run(
            _tool_fn(api, "ask_user")(
                ctx, [notify_ext.Question(question="And now?", multi_select=False)]
            )
        )
    with pytest.raises(ToolFailed, match="Not sent"):
        asyncio.run(_tool_fn(api)(ctx, "No access", kind="blocked"))
    asyncio.run(_tool_fn(api)(ctx, "Halfway there", kind="info"))
    assert notif.load_attention(session_dir, "sess-ask") == first
