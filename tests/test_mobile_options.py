"""What the phone's New Session sheet shows, and a session started with what was set there."""

import asyncio
import json
import os

import pytest
from mobile_phone import phone_connected
from test_mobile import receive
from test_mobile import session_dir as session_dir
from test_session_host import Script, start_host, stop_host
from test_session_host import host_dir as host_dir

from pcode import mobile, mobile_start
from pcode.mobile_options import limit_context, start_options, start_problem
from pcode.preferences import save_model_effort, update_preferences
from pcode.remote import request_host


@pytest.fixture(autouse=True)
def window(monkeypatch):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "300000")


def options(project, model="function:script") -> dict:
    return asyncio.run(start_options(str(project), model))


def test_options_are_the_saved_defaults_within_the_models_window(tmp_path):
    full = {"limit": 300_000, "minimum": 50_000, "maximum": 300_000}
    asked = {"model": "function:script", "effort": ""}
    assert options(tmp_path) == {**asked, "context": full}
    update_preferences({"autocompact_tokens": "200000"})
    assert options(tmp_path) == {**asked, "context": {**full, "limit": 200_000}}
    # Off, it fills the window.
    update_preferences({"autocompact": "off"})
    assert options(tmp_path)["context"] == full


def test_a_projects_own_settings_win_and_an_empty_model_is_the_saved_one(tmp_path):
    (tmp_path / ".pcode").mkdir()
    (tmp_path / ".pcode" / "preferences.json").write_text('{"autocompact_tokens": "100000"}')
    update_preferences({"model": "function:script", "autocompact_tokens": "200000"})
    found = options(tmp_path, "")
    assert (found["model"], found["context"]["limit"]) == ("function:script", 100_000)


def test_the_model_and_effort_are_the_ones_a_session_would_run_on(tmp_path):
    opus = "claude:claude-opus-5-6"

    def asked(model: str = "") -> tuple[str, str]:
        found = options(tmp_path, model)
        return found["model"], found["effort"]

    assert asked() == ("", "")
    update_preferences({"model": opus})
    assert asked() == (opus, "default")
    update_preferences({"effort": "high"})
    assert asked() == asked(opus) == (opus, "high")
    update_preferences({"team": "gone"})
    assert asked() == (opus, "high")
    save_model_effort(opus, "low")
    assert asked() == (opus, "low")
    (tmp_path / ".pcode").mkdir()
    own = {
        "model": "openai-codex:gpt-6.3-astra",
        "model_efforts": {"openai-codex:gpt-6.3-astra": "medium"},
    }
    (tmp_path / ".pcode" / "preferences.json").write_text(json.dumps(own))
    assert asked() == ("openai-codex:gpt-6.3-astra", "medium")
    # Which one Auto picks, and so its effort, isn't known yet.
    assert asked("auto") == ("auto", "")


def test_a_window_that_is_not_known_has_no_limit_to_set(tmp_path, monkeypatch):
    monkeypatch.delenv("PCODE_CONTEXT_WINDOW")
    assert options(tmp_path, "function:script")["context"] is None
    assert options(tmp_path, "team:gone")["context"] is None


def test_only_sound_values_reach_the_host():
    assert start_problem({}) == start_problem({"context_limit": 60_000}) == ""
    for limit in ("60000", 1, True, 60_000.0):
        assert "context limit" in start_problem({"context_limit": limit})


def test_a_limit_set_before_the_window_is_known_is_kept(tmp_path, host_dir, monkeypatch):
    monkeypatch.delenv("PCODE_CONTEXT_WINDOW")

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            assert await limit_context(host.entry, 120_000) == ""
            assert (await request_host(host.entry, "peek"))["context_limit"] is None
            monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "300000")
            state = (await request_host(host.entry, "peek"))["context_limit"]
            assert (state["limit"], state["own"]) == (120_000, True)
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_a_session_starts_with_what_was_set_on_the_phone(tmp_path, host_dir, monkeypatch):
    project = str(tmp_path)

    async def run():
        host, spawned = None, []

        async def spawn(folder, *flags) -> dict:
            nonlocal host
            spawned.append(flags)
            host = await start_host("aaaa1111", tmp_path, Script())
            return {"id": "aaaa1111", "pid": os.getpid(), "log": ""}

        monkeypatch.setattr(mobile_start, "_spawn_host", spawn)
        monkeypatch.setattr(mobile, "list_projects", lambda: [{"path": project, "name": "p"}])
        try:
            async with mobile.listen(0) as server, phone_connected(server) as socket:

                async def ask(**message) -> dict:
                    await socket.send(json.dumps({"tag": "t", **message}))
                    return await receive(socket, "done")

                found = await ask(type="options", project=project, model="function:script")
                assert found["error"] == "" and found["options"]["context"]["maximum"] == 300_000
                # Only of the projects it was told of.
                refused = await ask(type="options", project="/etc", model="")
                assert refused["error"] and "options" not in refused

                start = {"type": "start", "project": project, "text": "hi"}
                assert "context limit" in (await ask(**start, context_limit=5))["error"]
                assert spawned == []
                done = await ask(**start, context_limit=120_000)
                assert done["error"] == ""
                assert spawned == [("--workspace", project)]
                state = (await request_host(host.entry, "peek"))["context_limit"]
                assert (state["limit"], state["own"]) == (120_000, True)
        finally:
            if host is not None:
                await stop_host(host)

    asyncio.run(run())
