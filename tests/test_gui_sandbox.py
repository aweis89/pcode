"""GUI Sandbox tools send the `dev/gui-sandbox.md` actions and word the app's replies."""

import asyncio
import base64
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import BinaryContent, ToolReturn

from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
from pcode.gui_sandbox import format_gui_error, gui_app_first, gui_sandbox_capability
from pcode.host import HostView
from pcode.rpc import RemoteError

CTX = SimpleNamespace(tool_call_id="c", run_id="r", capabilities={})
PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64


class Recorder:
    def __init__(self, reply: dict | None = None) -> None:
        self.calls: list[tuple[str, dict]] = []
        self.reply = reply or {"ok": True, "message": "Done."}

    async def __call__(self, action: str, params: dict | None = None) -> dict:
        self.calls.append((action, params or {}))
        return self.reply


def tools(recorder: Recorder) -> dict:
    pcode = SimpleNamespace(id="ext.gui_sandbox", ui=ExtensionUI(gui_action=recorder))
    return gui_sandbox_capability(pcode).get_toolset().tools


def run(recorder: Recorder, name: str, *args, **kwargs):
    return asyncio.run(tools(recorder)[name].function(CTX, *args, **kwargs))


def test_capability_is_deferred_with_its_tools():
    cap = gui_sandbox_capability(SimpleNamespace(id="ext.gui_sandbox", ui=ExtensionUI()))
    assert cap.id == "ext.gui_sandbox"
    assert cap.defer_loading is True
    assert set(cap.get_toolset().tools) == {
        "gui_launch",
        "gui_screenshot",
        "gui_record",
        "gui_tree",
        "gui_click",
        "gui_type",
        "gui_press",
        "gui_paste",
        "gui_scroll",
        "gui_close",
    }


@pytest.mark.parametrize(
    ("name", "args", "kwargs", "sent"),
    [
        (
            "gui_launch",
            ("com.example.App",),
            {},
            ("launch", {"target": "com.example.App", "args": []}),
        ),
        (
            "gui_launch",
            ("/tmp/My.app",),
            {"args": ["--dev"]},
            ("launch", {"target": "/tmp/My.app", "args": ["--dev"]}),
        ),
        ("gui_tree", (), {}, ("tree", {"max_nodes": 120})),
        (
            "gui_tree",
            (),
            {"query": "Save", "max_nodes": 5},
            ("tree", {"query": "Save", "max_nodes": 5}),
        ),
        ("gui_click", (), {"ref": "@g3"}, ("click", {"ref": "@g3", "button": "left", "clicks": 1})),
        (
            "gui_click",
            (),
            {"x": 10, "y": 20, "button": "right", "clicks": 2},
            ("click", {"x": 10, "y": 20, "button": "right", "clicks": 2}),
        ),
        ("gui_type", ("hi",), {}, ("type", {"text": "hi", "submit": False})),
        (
            "gui_type",
            ("hi",),
            {"ref": "@g1", "submit": True},
            ("type", {"text": "hi", "ref": "@g1", "submit": True}),
        ),
        (
            "gui_press",
            ("s",),
            {"modifiers": ["cmd"]},
            ("press", {"key": "s", "modifiers": ["cmd"]}),
        ),
        (
            "gui_click",
            ("@g1",),
            {"action": "Reply…"},
            ("perform", {"ref": "@g1", "name": "Reply…"}),
        ),
        ("gui_paste", (["a.png"],), {}, ("paste", {"paths": ["a.png"]})),
        (
            "gui_paste",
            (["a.png", "b.png"],),
            {"ref": "@g1"},
            ("paste", {"paths": ["a.png", "b.png"], "ref": "@g1"}),
        ),
        ("gui_press", ("escape",), {}, ("press", {"key": "escape", "modifiers": []})),
        ("gui_scroll", (5, 6), {"dy": 100}, ("scroll", {"x": 5, "y": 6, "dx": 0, "dy": 100})),
        ("gui_screenshot", (), {}, ("screenshot", {})),
        ("gui_screenshot", (), {"close_up": True}, ("screenshot", {"close_up": True})),
        ("gui_close", (), {}, ("close", {})),
        ("gui_close", (), {"pid": 42}, ("close", {"pid": 42})),
    ],
)
def test_tools_send_their_action_with_unset_params_dropped(name, args, kwargs, sent):
    recorder = Recorder({"ok": True, "message": "Done.", "tree": "@g1 AXButton", "pid": 1})
    run(recorder, name, *args, **kwargs)
    assert recorder.calls == [sent]


@pytest.mark.parametrize(
    "kwargs",
    [
        {},
        {"x": 1},
        {"y": 1},
        {"ref": "@g1", "x": 1, "y": 2},
        {"ref": "@g1", "x": 1},
        {"action": "Reply"},
        {"x": 1, "y": 2, "action": "Reply"},
        {"ref": "@g1", "x": 1, "y": 2, "action": "Reply"},
    ],
)
def test_click_needs_a_ref_or_a_full_point_but_not_both(kwargs):
    recorder = Recorder()
    result = run(recorder, "gui_click", **kwargs)
    assert result.startswith("Error: ")
    assert recorder.calls == []


def test_tool_schemas_bound_max_nodes_and_clicks():
    schemas = {name: tool.function_schema.json_schema for name, tool in tools(Recorder()).items()}
    max_nodes = schemas["gui_tree"]["properties"]["max_nodes"]
    assert (max_nodes["minimum"], max_nodes["maximum"]) == (1, 400)
    clicks = schemas["gui_click"]["properties"]["clicks"]
    assert (clicks["minimum"], clicks["maximum"]) == (1, 3)
    assert schemas["gui_press"]["properties"]["modifiers"]["anyOf"][0]["items"]["enum"] == [
        "cmd",
        "shift",
        "option",
        "control",
        "fn",
    ]


def test_replies_are_worded_from_the_app():
    launched = run(
        Recorder({"ok": True, "pid": 7, "name": "Demo", "windows": 1, "message": "Ready."}),
        "gui_launch",
        "/tmp/Demo.app",
    )
    assert launched == "Launched Demo (pid 7, 1 windows). Ready."
    tree = run(
        Recorder({"ok": True, "tree": '@g1 AXButton "Save"', "count": 1, "truncated": True}),
        "gui_tree",
    )
    assert tree.startswith('@g1 AXButton "Save"') and "truncated" in tree
    assert run(Recorder({"ok": True}), "gui_click", ref="@g1") == "Clicked."
    open_copy = {"ok": True, "pid": 9, "already_open": True, "message": "Slack was open."}
    assert run(Recorder(open_copy), "gui_launch", "com.example.chat") == "Slack was open."
    assert run(Recorder({"ok": True, "closed": [3, 4]}), "gui_close") == "Closed: 3, 4."


def test_screenshot_decodes_into_binary_content():
    reply = {"ok": True, "png_base64": base64.b64encode(PNG).decode(), "width": 1440, "height": 810}
    result = run(Recorder(reply), "gui_screenshot")
    assert isinstance(result, ToolReturn)
    assert "1440x810" in result.return_value
    (content,) = result.content
    assert isinstance(content, BinaryContent)
    assert content.data == PNG and content.media_type == "image/png"
    # A model can only show the user a picture it has a path for.
    assert Path(result.return_value.rpartition("Saved to ")[2]).read_bytes() == PNG


@pytest.mark.parametrize("encoded", [None, "", "not base64!"])
def test_screenshot_rejects_missing_or_bad_data(encoded):
    result = run(Recorder({"ok": True, "png_base64": encoded}), "gui_screenshot")
    assert isinstance(result, str) and result.startswith("Error: ")


def test_failed_reply_comes_back_as_an_error_string():
    result = run(
        Recorder({"ok": False, "code": "stale_ref", "error": "Ref @g9 is gone."}),
        "gui_click",
        ref="@g9",
    )
    assert result == "Error: Ref @g9 is gone. Call `gui_tree` again for fresh refs."


@pytest.mark.parametrize(
    ("reply", "needle"),
    [
        ({"code": "permission", "permission": "accessibility"}, "Accessibility permission"),
        ({"code": "permission", "permission": "screen_recording"}, "Screen Recording permission"),
        ({"code": "permission"}, "System Settings > Privacy & Security, then"),
        (
            {"code": "permission", "pane": "Device Control", "steps": "Turn on Pcode."},
            "Privacy & Security > Device Control (Turn on Pcode.), then",
        ),
        ({"code": "disabled"}, "Settings > Agents > GUI Sandbox"),
        ({"code": "not_allowed"}, "launched with `gui_launch`"),
        ({"code": "stale_ref"}, "`gui_tree` again"),
        ({"code": "paused"}, "wait for them"),
        ({"code": "secure_field"}, "password fields"),
        ({"code": "no_app"}, "`gui_launch` first"),
        ({"code": "declined"}, "Don't retry"),
        ({"code": "denied"}, "Settings > Agents > GUI Sandbox"),
        ({"code": "in_use"}, "try again later"),
        ({"code": "unanswered"}, "answer the GUI Sandbox prompt"),
        ({"code": "locked"}, "ask the user to unlock"),
    ],
)
def test_error_codes_get_actionable_hints(reply, needle):
    text = format_gui_error({"ok": False, "error": "App says no.", **reply})
    assert text.startswith("Error: App says no.")
    assert needle in text


def test_unknown_code_keeps_the_apps_sentence_and_has_a_fallback():
    assert format_gui_error({"ok": False, "code": "bad_args", "error": "x out of range."}) == (
        "Error: x out of range."
    )
    assert format_gui_error({"ok": False}) == "Error: GUI Sandbox action failed."


def test_extension_ui_gui_action_defaults_when_unbound_or_silent():
    unbound = asyncio.run(ExtensionUI().gui_action("status"))
    assert unbound["ok"] is False and unbound["code"] == "unavailable"
    assert "Pcode.app" in unbound["error"]

    async def silent(action, params=None):
        return None

    reply = asyncio.run(ExtensionUI(gui_action=silent).gui_action("status"))
    assert reply["ok"] is False and "did not respond" in reply["error"]

    recorder = Recorder({"ok": True, "enabled": True})
    assert asyncio.run(ExtensionUI(gui_action=recorder).gui_action("status")) == {
        "ok": True,
        "enabled": True,
    }
    assert recorder.calls == [("status", {})]


def load(workspace, *, is_worker=False, ui=None):
    return load_extension(
        Extension("gui_sandbox", BUNDLED_DIR / "gui_sandbox.py", "bundled"),
        workspace,
        ui or ExtensionUI(),
        set(),
        set(),
        is_worker=is_worker,
    )


def test_extension_adds_the_capability_on_macos_only(tmp_path, monkeypatch):
    monkeypatch.setattr("sys.platform", "darwin")
    extension = load(tmp_path)
    assert extension.error is None
    (cap,) = extension.capabilities
    assert cap.id == "ext.gui_sandbox" and "gui_launch" in cap.get_toolset().tools

    assert load(tmp_path, is_worker=True).capabilities == []
    monkeypatch.setattr("sys.platform", "linux")
    assert load(tmp_path).capabilities == []


def test_worker_rebind_keeps_the_parent_gui_action(tmp_path, monkeypatch):
    from pcode.ext import LoadedExtensions

    monkeypatch.setattr("sys.platform", "darwin")
    recorder = Recorder()
    extension = load(tmp_path, ui=ExtensionUI(gui_action=recorder))
    loaded = LoadedExtensions(extensions=[extension])
    child = tmp_path / "worker"
    child.mkdir()

    import pcode.ext

    bound = []
    real_load = pcode.ext.load_extension

    def spy(extension, workspace, ui, *args, **kwargs):
        bound.append(ui._gui_action)
        return real_load(extension, workspace, ui, *args, **kwargs)

    monkeypatch.setattr(pcode.ext, "load_extension", spy)

    async def scenario():
        async with loaded.capabilities.for_workspace(child) as caps:
            # Workers get no GUI tools, but the rebind still carries the binding.
            assert list(caps) == []

    asyncio.run(scenario())
    assert bound == [recorder]


class _Peer:
    def __init__(self, reply=None, error: Exception | None = None) -> None:
        self.reply, self.error = reply, error
        self.requests: list[tuple] = []

    async def request(self, *args):
        self.requests.append(args)
        if self.error is not None:
            raise self.error
        return self.reply


class _Host:
    def __init__(self, *clients) -> None:
        self.running_command = None
        self.clients = {i: c for i, c in enumerate(clients)}
        self.waits: list[bool] = []

    def latest_client(self):
        return next(iter(self.clients.values()), None)

    def awaiting_user(self):
        import contextlib

        self.waits.append(True)
        return contextlib.nullcontext()


def _client(peer, headless=False):
    return SimpleNamespace(peer=peer, headless=headless, has_gui_apps=False)


def test_host_gui_action_routes_to_the_app_and_waits_only_for_launch():
    peer = _Peer({"ok": True, "message": "Clicked."})
    host = _Host(_client(_Peer({"ok": True}), headless=True), _client(peer))
    view = HostView(host)
    assert asyncio.run(view.gui_action("click", {"ref": "@g1"})) == {
        "ok": True,
        "message": "Clicked.",
    }
    assert peer.requests == [("gui_action", "click", {"ref": "@g1"})]
    assert host.waits == []
    asyncio.run(view.gui_action("launch", {"target": "x"}))
    assert host.waits == [True]


def test_an_action_held_up_by_a_prompt_counts_as_waiting_for_the_user(monkeypatch):
    monkeypatch.setattr("pcode.host.GUI_PROMPT_SECONDS", 0.01)

    class Slow(_Peer):
        async def request(self, *args):
            await asyncio.sleep(0.1)
            return await super().request(*args)

    host = _Host(_client(Slow({"ok": True})))
    asyncio.run(HostView(host).gui_action("screenshot"))
    assert host.waits == [True]
    asyncio.run(HostView(host).gui_action("record", {"on": False}))
    assert host.waits == [True]


def test_host_gui_action_falls_through_failing_clients_and_reports_no_app():
    good = _Peer({"ok": True})
    host = _Host(
        _client(_Peer(error=RemoteError("AttributeError", "unknown method"))), _client(good)
    )
    assert asyncio.run(HostView(host).gui_action("status")) == {"ok": True}

    reply = asyncio.run(HostView(_Host(_client(_Peer(), headless=True))).gui_action("status"))
    assert reply["ok"] is False and reply["code"] == "unavailable"
    assert "Pcode.app" in reply["error"]

    failing = _Host(_client(_Peer(error=ConnectionError("gone"))))
    reply = asyncio.run(HostView(failing).gui_action("status"))
    assert reply == {"ok": False, "code": "unavailable", "error": "gone"}


@pytest.mark.parametrize("holding", [{"apps": [{"pid": 7}]}, {"apps": [], "uncollected": True}])
def test_actions_go_to_the_app_that_launched_not_the_one_used_last(holding):
    class App(_Peer):
        async def request(self, *args):
            await super().request(*args)
            return {"ok": True, **self.reply} if args[1] == "status" else {"ok": True}

    newer, terminal, older = App({"apps": []}), _Peer({"code": "unavailable"}), App(holding)
    host = _Host(_client(newer), _client(terminal), _client(older))
    asyncio.run(HostView(host).gui_action("close", {}))
    assert ("gui_action", "close", {}) in older.requests
    assert [r[1] for r in newer.requests + terminal.requests] == ["status", "status"]


def test_an_app_that_never_answers_does_not_hold_up_the_one_that_does(monkeypatch):
    monkeypatch.setattr("pcode.gui_sandbox._STATUS_SECONDS", 0.01)

    class Hung(_Peer):
        async def request(self, *args):
            await asyncio.sleep(60)

    good = _Peer({"ok": True, "apps": [{"pid": 7}]})
    host = _Host(_client(Hung()), _client(good))
    reply = asyncio.run(asyncio.wait_for(HostView(host).gui_action("tree"), 5))
    assert reply["ok"]

    # The one that ran the apps when it last answered is only busy, not without them.
    busy = _client(Hung())
    busy.has_gui_apps = True
    empty = _client(_Peer({"ok": True, "apps": []}))
    assert asyncio.run(gui_app_first([empty, busy])) == [busy, empty]


def test_a_sub_agents_wait_does_not_hold_up_the_main_agent():
    async def app(action, params=None):
        if action == "launch":
            await asyncio.sleep(60)
        return {"ok": True, "tree": ""}

    async def scenario():
        made = tools(app)
        worker = SimpleNamespace(tool_call_id="w", run_id="worker", capabilities={})
        waiting = asyncio.create_task(made["gui_launch"].function(worker, "/tmp/My.app"))
        await asyncio.sleep(0)
        await asyncio.wait_for(made["gui_tree"].function(CTX), 5)
        waiting.cancel()

    asyncio.run(scenario())


def test_calls_made_together_run_in_the_order_the_model_wrote_them():
    """Even when something else, such as a hook, holds up the first one."""
    from pydantic_ai import Agent
    from pydantic_ai.capabilities import AbstractCapability
    from pydantic_ai.messages import ModelResponse, TextPart, ToolCallPart
    from pydantic_ai.models.function import FunctionModel

    class SlowStart(AbstractCapability):
        async def before_tool_execute(self, ctx, *, call, tool_def, args):
            await asyncio.sleep(0.05 if call.tool_name == "gui_close" else 0)
            return args

    def model(messages, info):
        if len(messages) > 1:
            return ModelResponse([TextPart("Done.")])
        return ModelResponse(
            [
                ToolCallPart("gui_close", {}),
                ToolCallPart("gui_launch", {"app_path_or_bundle": "/tmp/My.app"}),
                ToolCallPart("gui_press", {"key": "s"}),
            ]
        )

    recorder = Recorder({"ok": True, "message": "Done."})
    pcode = SimpleNamespace(id="ext.gui_sandbox", ui=ExtensionUI(gui_action=recorder))
    sandbox = gui_sandbox_capability(pcode)
    sandbox.defer_loading = False
    Agent(FunctionModel(model), capabilities=[sandbox, SlowStart()]).run_sync("Go")
    assert [action for action, _ in recorder.calls] == ["close", "launch", "press"]


def test_record_starts_and_stops_and_says_how_to_show_the_video():
    recorder = Recorder({"ok": True, "message": "Recording."})
    assert run(recorder, "gui_record", "start") == "Recording."
    assert recorder.calls == [("record", {"on": True})]

    recorder = Recorder({"ok": True, "message": "Recording."})
    run(recorder, "gui_record", "start", smooth=True)
    assert recorder.calls == [("record", {"on": True, "smooth": True})]

    path = "/Users/me/.local/state/pcode/recordings/gui-20261223-abc123.mp4"
    recorder = Recorder({"ok": True, "path": path, "message": f"Saved a 0:12 recording to {path}."})
    text = run(recorder, "gui_record", "stop")
    assert recorder.calls == [("record", {"on": False})]
    assert text.startswith(f"Saved a 0:12 recording to {path}.")
    assert f"![what the video shows](<{path}>)" in text


def test_closing_the_last_app_hands_over_its_recording():
    reply = {"ok": True, "closed": [7], "message": "Closed 1 app(s).", "path": "/tmp/gui-1.mp4"}
    assert "](</tmp/gui-1.mp4>)" in run(Recorder(reply), "gui_close")
    assert run(Recorder({**reply, "path": None}), "gui_close") == "Closed 1 app(s)."


@pytest.mark.parametrize("still_running", [True, False])
def test_an_app_the_user_was_using_is_not_closed_behind_their_back(monkeypatch, still_running):
    """Handed back, it may hold their work: look first. One they quit has nothing to look at."""
    monkeypatch.setattr("pcode.gui_sandbox._POLL_SECONDS", 0)
    calls = []

    async def app(action, params):
        calls.append(action)
        if action == "status":
            return {"ok": True, "paused": False, "apps": [{"pid": 3}] if still_running else []}
        if calls.count("close") == 1:
            return {"ok": False, "code": "paused", "error": "The user is using the app."}
        return {"ok": True, "closed": [], "message": "Nothing to close."}

    said = run(app, "gui_close")
    assert calls.count("close") == (1 if still_running else 2)
    assert ("look" in said) is still_running
