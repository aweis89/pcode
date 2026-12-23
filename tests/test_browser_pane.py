"""Tests for the Pcode.app side-pane WKWebView browser mode (`/browser pane`)."""

import asyncio
import base64
from unittest.mock import AsyncMock

import pytest
from pydantic import ValidationError
from pydantic_ai import BinaryContent, ToolReturn
from pydantic_ai.models.test import TestModel as BrowserTestModel

import pcode.browser as browser_state
from pcode.browser import BrowserState
from pcode.browser_pane import PANE_BROWSER_INSTRUCTIONS, pane_browser_capability
from pcode.ext import ExtensionUI, load_extensions


@pytest.fixture(autouse=True)
def fresh_state(monkeypatch):
    monkeypatch.setattr(browser_state, "STATE", BrowserState())
    monkeypatch.setattr("pcode.extensions.browser.STATE", browser_state.STATE, raising=False)
    yield browser_state.STATE


def _load_browser(workspace, ui=None):
    loaded = load_extensions(workspace, ui)
    (extension,) = [e for e in loaded.extensions if e.name == "browser"]
    assert extension.loaded, extension.error
    return loaded, extension


def test_browser_pane_command_enables_pane_tools_without_playwright(tmp_path, fresh_state):
    reloads: list[bool] = []
    notices: list[tuple[str, str]] = []
    actions: list[tuple[str, dict]] = []

    async def fake_action(action: str, params: dict | None = None) -> dict:
        actions.append((action, params or {}))
        return {"ok": True, "url": "", "title": ""}

    ui = ExtensionUI(
        lambda text, level: notices.append((text, level)),
        lambda: reloads.append(True),
        browser_action=fake_action,
    )
    _, ext = _load_browser(tmp_path, ui)
    (command,) = ext.commands

    assert "pane" in command.arguments
    command.handler("pane")
    assert fresh_state.enabled is True
    assert fresh_state.pane is True
    assert fresh_state.session is None
    assert reloads == [True]
    assert actions == [("open", {})]
    assert fresh_state.describe() == "on, Pcode.app side-pane browser"

    with pytest.raises(ValueError, match="already open"):
        command.handler("pane")
    with pytest.raises(ValueError, match="already open"):
        command.handler("launch")

    loaded, ext2 = _load_browser(tmp_path, ui)
    assert [c.id for c in ext2.capabilities] == ["browser", "ext.browser"]
    toolset = ext2.capabilities[0].get_toolset()
    expected = {
        "browser_navigate",
        "browser_snapshot",
        "browser_screenshot",
        "browser_resize_viewport",
        "browser_click",
        "browser_type",
        "browser_find",
        "browser_press",
        "browser_select",
        "browser_check",
        "browser_hover",
        "browser_drag",
        "browser_scroll_to",
        "browser_fill_form",
        "browser_click_at",
        "browser_history",
        "browser_wait_for",
        "browser_downloads",
        "browser_upload",
        "browser_network",
        "browser_timeline",
        "browser_workflow",
        "browser_scroll",
        "browser_console_logs",
        "browser_request_human",
        "browser_tabs",
        "browser_new_tab",
        "browser_switch_tab",
        "browser_close_tab",
    }
    assert set(toolset.tools) == expected
    # The pane picks the tab itself: only tab management names one.
    takes_tab = {
        name
        for name, tool in toolset.tools.items()
        if "tab_id" in tool.tool_def.parameters_json_schema.get("properties", {})
    }
    assert takes_tab == {"browser_switch_tab", "browser_close_tab"}
    assert len(loaded.subagents) == 1
    assert loaded.subagents[0].resolved_name == "browser"
    model = BrowserTestModel(call_tools=[])
    loaded.subagents[0].agent.run_sync("Check available tools", model=model)
    assert {t.name for t in model.last_model_request_parameters.function_tools} == expected

    command.handler("off")
    assert fresh_state.enabled is False
    assert fresh_state.pane is False


def test_browser_pane_rolls_back_when_app_unavailable(tmp_path, fresh_state):
    reloads: list[bool] = []
    notices: list[tuple[str, str]] = []
    ui = ExtensionUI(
        lambda text, level: notices.append((text, level)),
        lambda: reloads.append(True),
    )
    _, ext = _load_browser(tmp_path, ui)
    (command,) = ext.commands

    command.handler("pane")
    assert fresh_state.enabled is False
    assert fresh_state.pane is False
    assert any(level == "warning" and "Pcode.app" in text for text, level in notices)


def test_pane_browser_tools_dispatch_and_handle_screenshot(tmp_path):
    png_bytes = b"\x89PNG\r\n\x1a\nfakepng"
    fake_action = AsyncMock(
        side_effect=[
            {
                "ok": True,
                "url": "http://localhost:3000/login",
                "title": "Sign in",
                "has_password_field": True,
            },
            {
                "ok": True,
                "url": "http://localhost:3000/login",
                "title": "Sign in",
                "elements": '@e1 [input:password] "Password" value=[REDACTED]',
                "text": "Sign in to continue",
            },
            {
                "ok": True,
                "url": "http://localhost:3000/login",
                "png_base64": base64.b64encode(png_bytes).decode("ascii"),
            },
            {
                "ok": False,
                "error": "Refused to type into a password or sensitive field (@e1).",
            },
            {
                "ok": True,
                "status": "resumed",
                "url": "http://localhost:3000/dashboard",
                "title": "Dashboard",
            },
            {
                "ok": True,
                "entries": [{"level": "error", "message": "TypeError: oops"}],
            },
        ]
    )

    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    ui = ExtensionUI(browser_action=fake_action)
    pcode_api = type("FakePcode", (), {"ui": ui})()
    cap = pane_browser_capability(pcode_api)
    tools = cap.get_toolset().tools

    async def scenario():
        nav = await tools["browser_navigate"].function("localhost:3000/login")
        assert "http://localhost:3000/login" in nav
        assert "browser_request_human" in nav

        snap = await tools["browser_snapshot"].function()
        assert "[REDACTED]" in snap
        assert "Sign in to continue" in snap

        shot = await tools["browser_screenshot"].function()
        assert isinstance(shot, ToolReturn)
        assert isinstance(shot.content[0], BinaryContent)
        assert shot.content[0].data == png_bytes

        typed = await tools["browser_type"].function("@e1", "secret", False)
        assert typed.startswith("Error:")
        assert "password" in typed

        handoff = await tools["browser_request_human"].function("Sign in to localhost:3000")
        assert "resumed" in handoff
        assert "Dashboard" in handoff

        logs = await tools["browser_console_logs"].function(True)
        assert "[ERROR] TypeError: oops" in logs

    asyncio.run(scenario())


def test_pane_browser_tab_tools_dispatch_and_format():
    a, b = "AAAA-1111", "BBBB-2222"
    fake_action = AsyncMock(
        side_effect=[
            {
                "ok": True,
                "tabs": [
                    {"id": a, "title": "Docs", "url": "https://example.com/", "active": False},
                    {"id": b, "title": "", "url": "", "active": True},
                ],
            },
            {"ok": True, "tab": {"id": "CCCC", "title": "", "url": "", "active": True}},
            {
                "ok": True,
                "tab_id": "DDDD",
                "url": "http://localhost:3000/",
                "title": "App",
                "auth_wall": {"status": "resumed", "host": "localhost"},
            },
            {"ok": False, "error": "Page load timed out.", "tab_id": "EEEE"},
            {
                "ok": True,
                "tab": {"id": a, "title": "Docs", "url": "https://example.com/", "active": True},
            },
            {"ok": False, "error": "No browser tab with id nope. Call `tabs` to list open tabs."},
            {
                "ok": True,
                "closed": a,
                "active_tab": {"id": b, "title": "", "url": "", "active": True},
            },
        ]
    )
    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools

    async def scenario():
        listing = await tools["browser_tabs"].function()
        assert listing.splitlines() == [
            f"{a}: Docs — https://example.com/",
            f"{b} (active): (untitled) — about:blank",
        ]

        blank = await tools["browser_new_tab"].function()
        assert "CCCC" in blank and "blank" in blank

        opened = await tools["browser_new_tab"].function("localhost:3000")
        assert opened.startswith("Opened tab DDDD: http://localhost:3000/ — App")
        assert "has resumed you" in opened

        failed = await tools["browser_new_tab"].function("slow.example")
        assert failed == "Error: Page load timed out. (tab EEEE is open and active)"

        switched = await tools["browser_switch_tab"].function(a)
        assert switched == f"Switched to {a} (active): Docs — https://example.com/"

        missing = await tools["browser_switch_tab"].function("nope")
        assert missing.startswith("Error: No browser tab with id nope")

        closed = await tools["browser_close_tab"].function(a)
        assert closed.startswith(f"Closed tab {a}. Active tab: {b} (active)")

    asyncio.run(scenario())
    assert [c.args for c in fake_action.await_args_list] == [
        ("tabs", {}),
        ("new_tab", {}),
        ("new_tab", {"url": "localhost:3000"}),
        ("new_tab", {"url": "slow.example"}),
        ("switch_tab", {"tab_id": a}),
        ("switch_tab", {"tab_id": "nope"}),
        ("close_tab", {"tab_id": a}),
    ]


def test_pane_browser_tab_awaiting_page_approval_is_not_shown_as_blank():
    from pcode.browser_pane import format_tab

    # A profile that needs approval for each page sends only the id: the tab isn't at about:blank.
    hidden = {"id": "A", "active": True, "agent_allowed": True}
    line = format_tab(hidden, "A")
    assert line == "A (active) (your tab): (page details withheld; snapshot it to see the page)"
    assert "withheld" not in format_tab({})


def test_pane_browser_profiles_and_trust_blocks_reach_the_agent():
    blocked_profile = "This tab's profile (Banking) doesn't allow agent control."
    fake_action = AsyncMock(
        side_effect=[
            {
                "ok": True,
                "tabs": [
                    {
                        "id": "A",
                        "title": "Docs",
                        "url": "https://example.com/",
                        "profile": "Default",
                        "agent_allowed": True,
                        "active": False,
                    },
                    {
                        "id": "B",
                        "title": "Bank",
                        "url": "https://bank.example/",
                        "profile": "Banking",
                        "agent_allowed": False,
                        "active": True,
                    },
                    {
                        "id": "C",
                        "title": "",
                        "url": "",
                        "profile": "Work",
                        "agent_allowed": True,
                        "active": False,
                    },
                ],
            },
            {"ok": False, "error": blocked_profile},
            {
                "ok": False,
                "error": "The user blocked navigation to evil.example.",
                "blocked_host": "evil.example",
            },
            {
                "ok": False,
                "error": "The user blocked navigation to evil.example.",
                "url": "https://example.com/",
            },
            {
                "ok": False,
                "error": "The user blocked navigation to evil.example.",
                "tab_id": "D",
            },
        ]
    )
    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools

    async def scenario():
        listing = await tools["browser_tabs"].function()
        assert listing.splitlines() == [
            "A: Docs — https://example.com/",
            "B (active): (hidden) [profile: Banking; agent control off]",
            "C: (untitled) — about:blank [profile: Work]",
        ]

        switched = await tools["browser_switch_tab"].function("B")
        assert switched == f"Error: {blocked_profile}"

        nav = await tools["browser_navigate"].function("https://evil.example")
        assert nav == "Error: The user blocked navigation to evil.example."

        click = await tools["browser_click"].function("@e1")
        assert click == "Error: The user blocked navigation to evil.example."

        opened = await tools["browser_new_tab"].function("evil.example")
        assert opened.startswith("Error: The user blocked navigation to evil.example.")

    asyncio.run(scenario())


def _pinning_tools(responses):
    fake_action = AsyncMock(side_effect=responses)
    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools
    return tools, fake_action


def test_protected_login_returns_reviewed_text_instead_of_action_output():
    page = {"ok": True, "tab_id": "A", "read_only": True, "elements": "Account overview"}
    tools, _ = _pinning_tools([page, page, page])
    nav = asyncio.run(tools["browser_navigate"].function("https://fixture.invalid/"))
    shot = asyncio.run(tools["browser_screenshot"].function())
    new = asyncio.run(tools["browser_new_tab"].function("https://fixture.invalid/"))
    expected = "User-reviewed page text only (no interactive access):\nAccount overview"
    assert nav == shot == new == expected


def test_shared_login_returns_reviewed_refs_without_claiming_navigation():
    page = {"ok": True, "tab_id": "A", "reviewed_page": True, "elements": "@e42 Expand"}
    tools, _ = _pinning_tools([page, page])
    nav = asyncio.run(tools["browser_navigate"].function("https://fixture.invalid/login"))
    snapshot = asyncio.run(tools["browser_snapshot"].function())
    assert nav == snapshot
    assert "confirmed click" in nav and "@e42 Expand" in nav and "/login" not in nav


def test_pane_snapshot_filters_find_and_annotated_screenshot():
    page = {"ok": True, "tab_id": "A", "elements": "@e1 Save", "text": "Save"}
    tools, rpc = _pinning_tools([page, page, {"ok": True, "png_base64": "cG5n"}])
    filters = dict(scope="dialog", ref="@e2", query="Save", changes_only=True, offset=120)
    assert "@e1 Save" in asyncio.run(tools["browser_snapshot"].function(**filters))
    assert "@e1 Save" in asyncio.run(tools["browser_find"].function("Save"))
    screenshot = asyncio.run(tools["browser_screenshot"].function(annotate=True))
    assert screenshot.content[0].data == b"png"
    assert [c.args for c in rpc.await_args_list] == [
        ("snapshot", filters),
        ("snapshot", {"query": "Save", "tab_id": "A"}),
        ("screenshot", {"annotate": True, "tab_id": "A"}),
    ]


@pytest.mark.parametrize(
    "action, params",
    [
        ("press", {"ref": "@e1", "key": "Enter"}),
        ("select", {"ref": "@e1", "value": "one"}),
        ("check", {"ref": "@e1", "checked": False}),
        ("hover", {"ref": "@e1"}),
        ("drag", {"ref": "@e1", "target": "@e2"}),
        ("scroll_to", {"ref": "@e1"}),
        ("fill_form", {"fields": [{"ref": "@e1", "value": "x"}, {"ref": "@e2", "value": True}]}),
        ("click_at", {"x": 12.5, "y": 35}),
        ("history", {"direction": "back"}),
        ("downloads", {}),
        ("upload", {"ref": "@e1", "paths": ["example.txt"]}),
        ("network", {"failed_only": True, "clear": False, "preview": True}),
        ("timeline", {"clear": True}),
        ("wait_for", {"ref": "@e1", "state": "enabled", "dialog": False, "timeout_ms": 20_000}),
        ("click", {"ref": "@e1", "wait_for": {"download": True}, "return_snapshot": True}),
    ],
)
def test_pane_actions_use_pinned_tab_and_report_results(action, params):
    tools, rpc = _pinning_tools(
        [
            {"ok": True, "tab_id": "A"},
            {"ok": True, "message": "Page updated", "auth_wall": {"host": "example.org"}},
            {"ok": False, "error": "Refused"},
        ]
    )
    asyncio.run(tools["browser_snapshot"].function())
    tool = tools[f"browser_{action}"]
    validated = tool.function_schema.validator.validate_python(params)
    result = asyncio.run(tool.function(**validated))
    assert result.startswith("Page updated") and "has resumed you" in result
    rpc.assert_awaited_with(action, dict(params, tab_id="A"))
    assert asyncio.run(tool.function(**validated)) == "Error: Refused"


def test_wait_conditions_omit_nulls_and_limit_timeout():
    tools, rpc = _pinning_tools([{"ok": True}, {"ok": True}])
    wait = tools["browser_wait_for"]
    click = tools["browser_click"]
    asyncio.run(wait.function(text="Saved", gone=None))
    rpc.assert_awaited_with("wait_for", {"text": "Saved", "timeout_ms": 5000})
    asyncio.run(click.function("@e1", wait_for={"text": None, "dialog": False}))
    rpc.assert_awaited_with("click", {"ref": "@e1", "wait_for": {"dialog": False}})
    for bad in [{"timeout_ms": 20001}, {"state": "unknown"}, {"typo": True}]:
        with pytest.raises(ValidationError):
            wait.function_schema.validator.validate_python(bad)
        with pytest.raises(ValidationError):
            click.function_schema.validator.validate_python({"ref": "@e1", "wait_for": bad})


def test_background_tabs_target_handoffs_without_claiming_foreground():
    tab = {"id": "B", "status": "waiting_for_human", "handoff_kind": "login"}
    tools, rpc = _pinning_tools(
        [
            {"ok": True, "tab_id": "A"},
            {"ok": True},
            {"ok": True, "tab": tab},
            {"ok": True},
            {"ok": True, "tabs": [tab, {"id": "A", "status": "paused"}]},
        ]
    )
    handoff = dict(
        reason="Sign in",
        kind="login",
        ref="@e1",
        resume_on_navigation=True,
        next_step="Read dashboard",
    )
    opened = asyncio.run(tools["browser_new_tab"].function(background=True))
    assert "background" in opened and "active" not in opened
    asyncio.run(tools["browser_request_human"].function(**handoff))
    handoff.pop("resume_on_navigation")  # A login always needs explicit resume.
    asyncio.run(tools["browser_switch_tab"].function("B", background=True))
    asyncio.run(
        tools["browser_request_human"].function(
            "Confirm", kind="approval", resume_on_navigation=True
        )
    )
    listing = asyncio.run(tools["browser_tabs"].function())
    assert "B (your tab) (waiting_for_human: login)" in listing and "A (paused)" in listing
    assert [c.args for c in rpc.await_args_list] == [
        ("new_tab", {"background": True}),
        ("request_human", dict(handoff, tab_id="A")),
        ("switch_tab", {"tab_id": "B", "background": True}),
        ("request_human", {"reason": "Confirm", "kind": "approval", "tab_id": "B"}),
        ("tabs", {}),
    ]


def test_workflow_observes_pane_actions_and_respects_disable(fresh_state):
    page = {
        "ok": True,
        "tab_id": "A",
        "url": "https://example.org",
        "elements": "@e1 Next",
        "target_ids": {"@e1": "a"},
    }
    tools, rpc = _pinning_tools([page, {"ok": True}])
    workflow = tools["browser_workflow"].function
    asyncio.run(workflow("start", "next"))
    asyncio.run(tools["browser_click"].function("@e1"))
    asyncio.run(workflow("stop"))
    assert "next: 1 steps" in asyncio.run(workflow("list"))
    fresh_state.enabled = False
    assert asyncio.run(workflow("replay", "next")) == "Replay cancelled."
    assert [c.args for c in rpc.await_args_list] == [
        ("snapshot", {"workflow": True}),
        ("click", {"ref": "@e1", "tab_id": "A"}),
    ]


def test_pane_browser_pins_the_first_tab_it_acts_on():
    tools, fake_action = _pinning_tools(
        [
            {"ok": True, "tab_id": "A", "url": "https://a.test/", "elements": "@e1 [button]"},
            {"ok": True, "tab_id": "A", "message": "Clicked @e1."},
            {"ok": True, "tab_id": "A", "message": "Typed."},
            {"ok": True, "tab_id": "A", "url": "https://a.test/next", "title": "Next"},
            {"ok": True, "tab_id": "A", "status": "resumed", "url": "", "title": ""},
            {"ok": True, "tab_id": "A", "entries": []},
            {"ok": True, "tab_id": "A", "message": "Scrolled down."},
            {"ok": True, "tab_id": "A", "png_base64": base64.b64encode(b"png").decode()},
            {
                "ok": True,
                "tabs": [
                    {"id": "A", "title": "A", "url": "https://a.test/", "active": False},
                    {"id": "B", "title": "B", "url": "https://b.test/", "active": True},
                ],
            },
        ]
    )

    async def scenario():
        await tools["browser_snapshot"].function()
        # The user switches the pane to another tab here: the agent's refs stay on A.
        await tools["browser_click"].function("@e1")
        await tools["browser_type"].function("@e1", "hi")
        await tools["browser_navigate"].function("https://a.test/next")
        await tools["browser_request_human"].function("help")
        await tools["browser_console_logs"].function()
        await tools["browser_scroll"].function()
        await tools["browser_screenshot"].function()
        return await tools["browser_tabs"].function()

    listing = asyncio.run(scenario())
    calls = [c.args for c in fake_action.await_args_list]
    # Nothing is pinned before the first result, so the first call uses the active tab.
    assert calls[0] == ("snapshot", {})
    assert all(params.get("tab_id") == "A" for _, params in calls[1:8])
    assert calls[8] == ("tabs", {})
    assert listing.splitlines()[0] == "A (your tab): A — https://a.test/"
    assert listing.splitlines()[1] == "B (active): B — https://b.test/"


def test_pane_browser_new_and_switched_tabs_become_the_pinned_tab():
    tools, fake_action = _pinning_tools(
        [
            {"ok": True, "tab_id": "A", "elements": ""},
            {"ok": True, "tab": {"id": "B", "title": "", "url": "", "active": True}, "tab_id": "B"},
            {"ok": True, "tab_id": "B", "elements": ""},
            {"ok": False, "error": "Page load timed out.", "tab_id": "C"},
            {"ok": True, "tab_id": "C", "elements": ""},
            {"ok": True, "tab": {"id": "A", "title": "A", "url": "", "active": True}},
            {"ok": True, "tab_id": "A", "elements": ""},
            {"ok": False, "error": "No browser tab with id nope."},
            {"ok": True, "tab_id": "A", "elements": ""},
            {"ok": True, "closed": "A", "active_tab": {"id": "C", "active": True}},
            {"ok": True, "tab_id": "C", "elements": ""},
            {"ok": True, "tab_id": "C", "elements": ""},
        ]
    )

    async def scenario():
        await tools["browser_snapshot"].function()
        await tools["browser_new_tab"].function()
        await tools["browser_snapshot"].function()
        # A tab whose page failed to load is still open and becomes the agent's.
        await tools["browser_new_tab"].function("slow.example")
        await tools["browser_snapshot"].function()
        await tools["browser_switch_tab"].function("A")
        await tools["browser_snapshot"].function()
        # A failed switch keeps the pinned tab.
        await tools["browser_switch_tab"].function("nope")
        await tools["browser_snapshot"].function()
        # Closing the agent's own tab unpins it: the next tool uses (and pins) the active tab.
        await tools["browser_close_tab"].function("A")
        await tools["browser_snapshot"].function()
        await tools["browser_snapshot"].function()

    asyncio.run(scenario())
    assert [c.args for c in fake_action.await_args_list] == [
        ("snapshot", {}),
        ("new_tab", {}),
        ("snapshot", {"tab_id": "B"}),
        ("new_tab", {"url": "slow.example"}),
        ("snapshot", {"tab_id": "C"}),
        ("switch_tab", {"tab_id": "A"}),
        ("snapshot", {"tab_id": "A"}),
        ("switch_tab", {"tab_id": "nope"}),
        ("snapshot", {"tab_id": "A"}),
        ("close_tab", {"tab_id": "A"}),
        ("snapshot", {}),
        ("snapshot", {"tab_id": "C"}),
    ]


def test_pane_browser_closed_pinned_tab_tells_the_agent_to_list_tabs():
    tools, fake_action = _pinning_tools(
        [
            {"ok": True, "tab_id": "A", "elements": ""},
            {"ok": False, "error": "Browser tab A was closed.", "tab_closed": True},
            {"ok": True, "tab_id": "B", "elements": ""},
        ]
    )

    async def scenario():
        await tools["browser_snapshot"].function()
        clicked = await tools["browser_click"].function("@e1")
        assert clicked.startswith("Error: Browser tab A was closed.")
        assert "`browser_tabs`" in clicked
        # Unpinned: the next tool falls back to the active tab and pins it.
        await tools["browser_snapshot"].function()

    asyncio.run(scenario())
    assert [c.args for c in fake_action.await_args_list] == [
        ("snapshot", {}),
        ("click", {"ref": "@e1", "tab_id": "A"}),
        ("snapshot", {}),
    ]


def test_pane_browser_instructions_cover_profiles_and_trust():
    text = PANE_BROWSER_INSTRUCTIONS
    assert "agent control" in text
    assert "trusted" in text
    assert "don't retry" in text
    assert "even if the user switches tabs" in text
    assert "your tab is closed" in text


def test_pane_browser_tools_report_auth_wall_pauses():
    fake_action = AsyncMock(
        side_effect=[
            {
                "ok": True,
                "url": "https://github.com/dashboard",
                "title": "Dashboard",
                "auth_wall": {"status": "resumed", "host": "github.com"},
            },
            {
                "ok": True,
                "message": "Clicked @e2 (a).",
                "url": "https://github.com/settings",
                "title": "Settings",
                "auth_wall": {"status": "resumed", "host": "github.com"},
            },
            {
                "ok": False,
                "error": "The user did not complete sign-in on github.com (handoff cancelled).",
                "auth_wall": {"status": "cancelled", "host": "github.com"},
            },
            {"ok": True, "message": "Typed into @e3 and submitted."},
        ]
    )
    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools

    async def scenario():
        nav = await tools["browser_navigate"].function("https://github.com/login")
        assert "has resumed you" in nav
        assert "https://github.com/dashboard" in nav
        assert "browser_request_human" not in nav

        click = await tools["browser_click"].function("@e2")
        assert click.startswith("Clicked @e2")
        assert "Settings" in click

        cancelled = await tools["browser_click"].function("@e4")
        assert cancelled.startswith("Error:")
        assert "did not complete sign-in" in cancelled

        typed = await tools["browser_type"].function("@e3", "query", True)
        assert typed == "Typed into @e3 and submitted."

    asyncio.run(scenario())


def test_extension_ui_browser_action_fallback_and_worker_inheritance(tmp_path, fresh_state):
    ui = ExtensionUI()
    result = asyncio.run(ui.browser_action("open"))
    assert result["ok"] is False
    assert "Pcode.app" in result["error"]

    calls: list[str] = []

    async def fake_action(action: str, params: dict | None = None) -> dict:
        calls.append(action)
        return {"ok": True, "url": "https://example.com", "title": "Example"}

    fresh_state.enabled = True
    fresh_state.pane = True
    parent_ui = ExtensionUI(browser_action=fake_action)
    loaded, _ = _load_browser(tmp_path, parent_ui)
    child = tmp_path / "worker"
    child.mkdir()

    async def run_worker():
        async with loaded.capabilities.for_workspace(child) as worker_caps:
            cap = next(c for c in worker_caps if getattr(c, "id", None) == "browser")
            nav = await cap.get_toolset().tools["browser_navigate"].function("https://example.com")
            assert "Example" in nav

    asyncio.run(run_worker())
    assert calls == ["navigate"]


def test_controller_set_browser_pane_syncs_state_and_reloads(tmp_path, fresh_state):
    from pcode.controller import SessionController
    from pcode.queue_holds import QueueHolds
    from pcode.session_model import SessionModel

    view_events: list[str] = []
    browser_actions: list[tuple[str, dict]] = []

    class FakeView:
        def note(self, text: str) -> None:
            view_events.append(f"note:{text}")

        def warning(self, text: str) -> None:
            view_events.append(f"warning:{text}")

        def error(self, text: str, title: str = "") -> None:
            view_events.append(f"error:{title}:{text}")

        def session_changed(self) -> None:
            view_events.append("session_changed")

        async def browser_action(self, action: str, params: dict | None = None) -> dict:
            browser_actions.append((action, params or {}))
            return {"ok": True}

    controller = object.__new__(SessionController)
    controller.holds = QueueHolds()
    controller._browser_pane_lock = asyncio.Lock()
    controller.view = FakeView()
    controller.session_model = SessionModel(controller)
    controller.session_model.start_on("anthropic:claude-sonnet-4-5")
    controller.runtime = type("FakeRuntime", (), {"replace_agent": lambda self, a: None})()
    controller.activity = type("FakeActivity", (), {"busy": False, "queued_prompts": []})()
    controller.reload_requested = False
    controller.reload_pending = False
    reloads = 0

    async def fake_reload():
        nonlocal reloads
        reloads += 1
        controller.reload_requested = False

    controller.reload_extensions = fake_reload

    assert controller._browser_pane_enabled() is False

    enabled = asyncio.run(controller.set_browser_pane(True))
    assert enabled == {"ok": True, "enabled": True}
    assert fresh_state.enabled is True
    assert fresh_state.pane is True
    assert controller._browser_pane_enabled() is True
    assert reloads == 1
    assert "session_changed" in view_events

    # Turning off clears STATE, cancels any handoff, and reloads extensions.
    disabled = asyncio.run(controller.set_browser_pane(False))
    assert disabled == {"ok": True, "enabled": False}
    assert fresh_state.enabled is False
    assert fresh_state.pane is False
    assert controller._browser_pane_enabled() is False
    assert reloads == 2
    assert browser_actions == [("open", {}), ("cancel_handoff", {})]

    # Refuses when another browser mode (Chrome) is already active.
    fresh_state.enabled = True
    fresh_state.pane = False
    refused = asyncio.run(controller.set_browser_pane(True))
    assert refused["ok"] is False
    assert refused["enabled"] is False
    assert fresh_state.pane is False
    assert refused["error"] == "Open /browser to disconnect the external browser first."


def test_controller_browser_external_state(fresh_state):
    from pcode.controller import SessionController

    controller = object.__new__(SessionController)
    assert controller._browser_external_state() == {"active": False, "attached": False}

    fresh_state.enabled = True
    fresh_state.pane = True
    assert controller._browser_external_state() == {"active": False, "attached": False}

    fresh_state.pane = False
    assert controller._browser_external_state() == {"active": True, "attached": False}

    fresh_state.attach = True
    assert controller._browser_external_state() == {"active": True, "attached": True}

    # A session still closing after `/browser off` has nothing left to disconnect.
    fresh_state.enabled = False
    fresh_state.session = object()
    assert controller._browser_external_state() == {"active": False, "attached": False}


def test_pane_browser_capability_blocks_actions_when_disabled_mid_turn(fresh_state):
    fresh_state.enabled = True
    fresh_state.pane = True
    fake_action = AsyncMock(return_value={"ok": True, "tabs": []})
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools

    # Flip off mid-turn: both page and tab tools refuse immediately without calling RPC.
    fresh_state.enabled = False
    fresh_state.pane = False

    async def scenario():
        nav = await tools["browser_navigate"].function("https://example.com")
        tabs = await tools["browser_tabs"].function()
        assert "Side-pane browser control is off." in nav
        assert "Side-pane browser control is off." in tabs

    asyncio.run(scenario())
    fake_action.assert_not_called()


def test_pane_browser_redacts_sensitive_urls_console_and_errors(fresh_state):
    fresh_state.enabled = True
    fresh_state.pane = True
    png_bytes = b"\x89PNG\r\n\x1a\nfakepng"
    fake_action = AsyncMock(
        side_effect=[
            {
                "ok": True,
                "url": "https://user:pw@app.test/cb?code=secret1&accessToken=tok2&page=2#id_token=frag3",
                "title": "Done https://auth.test/?password=pw4&ok=1",
            },
            {
                "ok": True,
                "url": "https://app.test/cb?otp=999111&page=2",
                "png_base64": base64.b64encode(png_bytes).decode("ascii"),
            },
            {
                "ok": True,
                "entries": [
                    {
                        "level": "log",
                        "message": "redirect https://app.test/cb?api_key=k5&totp=888777&page=3#sec",
                    },
                    {"level": "error", "message": "failed with Bearer eyJsecret.token"},
                ],
            },
            {
                "ok": False,
                "error": "Failed to open https://app.test/cb?reset_token=rst6&view=list",
            },
        ]
    )
    ui = ExtensionUI(browser_action=fake_action)
    tools = pane_browser_capability(type("FakePcode", (), {"ui": ui})()).get_toolset().tools

    async def scenario():
        snap = await tools["browser_snapshot"].function()
        assert "https://app.test/cb?page=2" in snap
        for leaked in ("user:pw", "secret1", "tok2", "frag3", "pw4"):
            assert leaked not in snap
        assert "ok=1" in snap

        shot = await tools["browser_screenshot"].function()
        assert isinstance(shot, ToolReturn)
        assert "999111" not in shot.return_value
        assert "page=2" in shot.return_value

        logs = await tools["browser_console_logs"].function(False)
        for leaked in ("k5", "888777", "#sec", "eyJsecret.token"):
            assert leaked not in logs
        assert "page=3" in logs
        assert "[REDACTED_TOKEN]" in logs

        nav_err = await tools["browser_navigate"].function("https://app.test/cb?reset_token=rst6")
        assert "rst6" not in nav_err
        assert "view=list" in nav_err

    asyncio.run(scenario())


def test_python_redaction_covers_schemeless_urls_acronyms_nested_and_json():
    from pcode.browser_redact import sanitize_agent_text, sanitize_agent_url

    # Scheme-less URLs with userinfo, sensitive params, and fragments are still scrubbed.
    bare = sanitize_agent_url("user:pw@app.test/cb?OTPToken=a1&MFACode=b2&page=2#id_token=c3")
    for leaked in ("user:pw", "a1", "b2", "c3"):
        assert leaked not in bare
    assert "page=2" in bare

    # Nested redirect URLs and PKCE/SAML params are redacted.
    nested = sanitize_agent_url(
        "https://app.test/cb?code_verifier=v1&SAMLResponse=s2"
        "&next=https%3A%2F%2Fapp.test%2Fin%3Ftoken%3Dt3%26ok%3D1&tab=home"
    )
    for leaked in ("v1", "s2", "t3"):
        assert leaked not in nested
    assert "tab=home" in nested

    # Inline JSON (string and numeric) and key=value secrets in console/errors are redacted.
    scrubbed = sanitize_agent_text(
        '{"password": "pw1", "token": "tk2", "otp": 123456, "passcode": 987654} otp=654321 msg=ok'
    )
    for leaked in ("pw1", "tk2", "123456", "987654", "654321"):
        assert leaked not in scrubbed
    assert "msg=ok" in scrubbed

    # Depth > 2 and malformed URL fallbacks strip userinfo as well as query/fragment.
    deep = sanitize_agent_url("https://alice:secret@app.test/cb?token=t1#frag", _depth=3)
    for leaked in ("alice", "secret", "t1", "frag"):
        assert leaked not in deep
    assert deep == "https://app.test/cb"

    malformed = sanitize_agent_url("http://bob:hunter2@[bad-ipv6/path?code=999#sec")
    for leaked in ("bob", "hunter2", "999", "sec"):
        assert leaked not in malformed


def test_pane_resize_viewport_validates_sizes_and_mentions_itself():
    assert "browser_resize_viewport" in PANE_BROWSER_INSTRUCTIONS
    fake_action = AsyncMock(return_value={"ok": True, "message": "Viewport reset to responsive."})
    browser_state.STATE.enabled = True
    browser_state.STATE.pane = True
    pcode_api = type("FakePcode", (), {"ui": ExtensionUI(browser_action=fake_action)})()
    tools = pane_browser_capability(pcode_api).get_toolset().tools
    schema = tools["browser_resize_viewport"].tool_def.parameters_json_schema
    assert set(schema["properties"]) == {"preset", "width", "height"}
    assert schema["properties"]["width"]["anyOf"][0] == {
        "maximum": 4000,
        "minimum": 200,
        "type": "integer",
    }
    shot_schema = tools["browser_screenshot"].tool_def.parameters_json_schema
    assert "viewport" in shot_schema["properties"]

    reply = asyncio.run(tools["browser_resize_viewport"].function(preset="reset"))
    assert reply == "Viewport reset to responsive."
    action, params = fake_action.await_args.args
    assert action == "resize_viewport"
    assert params["preset"] == "reset"
