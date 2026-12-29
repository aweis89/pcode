"""Tests for `pcode.mobile_usage`: profile-scoped usage reads and isolated refreshes."""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path

from pcode import auto_model, mobile_usage
from pcode.profiles import DEFAULT_PROFILE_ID, Profile, ProfilesConfig, save_profiles

WORK_ID = "11111111-1111-1111-1111-111111111111"


def _setup_profiles(tmp_path: Path, monkeypatch) -> Path:
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    save_profiles(
        ProfilesConfig(
            profiles=[
                Profile(id=DEFAULT_PROFILE_ID, name="Default", fallback_models=["claude:m"]),
                Profile(
                    id=WORK_ID,
                    name="Work",
                    directories=["/Users/me/work"],
                    fallback_models=["grok:m"],
                ),
            ]
        )
    )
    return tmp_path / "state" / "pcode"


def _write_cache(state_dir: Path, profile_id: str, percent: int) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    window = {"key": "5h", "label": "5h", "used_percent": percent, "reset_at": 1.0}
    entry = {"at": 10.0, "tried": 10.0, "error": "", "windows": [window], "groups": []}
    (state_dir / f"usage-{profile_id}.json").write_text(json.dumps({"claude": entry}))


def test_resolve_profile_strips_metadata_and_rejects_unknown(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)

    pid, profiles, error = mobile_usage.resolve_profile(None)
    assert error == ""
    assert pid == DEFAULT_PROFILE_ID
    assert profiles == [
        {"id": DEFAULT_PROFILE_ID, "name": "Default"},
        {"id": WORK_ID, "name": "Work"},
    ]

    pid, _, error = mobile_usage.resolve_profile(WORK_ID.lower())
    assert error == "" and pid == WORK_ID

    for bad in ("missing-id", 123, ["Work"]):
        pid, listed, error = mobile_usage.resolve_profile(bad)
        assert pid is None
        assert error == mobile_usage.UNKNOWN_PROFILE_ERROR
        assert listed == profiles


def test_usage_reader_reads_cached_per_profile_without_spawning(tmp_path, monkeypatch):
    state_dir = _setup_profiles(tmp_path, monkeypatch)
    _write_cache(state_dir, DEFAULT_PROFILE_ID, 20)
    _write_cache(state_dir, WORK_ID, 75)
    refreshed = []

    async def refresh(profile_id: str):
        refreshed.append(profile_id)
        return [], ""

    reader = mobile_usage.UsageReader(refresher=refresh)

    async def run():
        default_reply = await reader.read(None, refresh=False)
        work_reply = await reader.read(WORK_ID.lower(), refresh=False)
        bad_reply = await reader.read("gone", refresh=False)
        return default_reply, work_reply, bad_reply

    default_reply, work_reply, bad_reply = asyncio.run(run())
    assert refreshed == []
    assert default_reply["profile"] == DEFAULT_PROFILE_ID
    assert default_reply["plans"][0]["windows"][0]["used_percent"] == 20
    assert work_reply["profile"] == WORK_ID
    assert work_reply["plans"][0]["windows"][0]["used_percent"] == 75
    assert bad_reply["error"] == mobile_usage.UNKNOWN_PROFILE_ERROR
    assert bad_reply["profile"] == ""
    assert bad_reply["plans"] == []
    assert [p["id"] for p in bad_reply["profiles"]] == [DEFAULT_PROFILE_ID, WORK_ID]


def test_usage_reader_dedupes_same_profile_and_shields_from_cancellation(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)

    async def run():
        started: dict[str, asyncio.Event] = {
            DEFAULT_PROFILE_ID: asyncio.Event(),
            WORK_ID: asyncio.Event(),
        }
        release: dict[str, asyncio.Event] = {
            DEFAULT_PROFILE_ID: asyncio.Event(),
            WORK_ID: asyncio.Event(),
        }
        calls: list[str] = []

        async def refresh(profile_id: str):
            calls.append(profile_id)
            started[profile_id].set()
            await release[profile_id].wait()
            return [
                {
                    "provider": "claude",
                    "name": profile_id,
                    "at": 1,
                    "error": "",
                    "windows": [],
                    "groups": [],
                }
            ], ""

        reader = mobile_usage.UsageReader(refresher=refresh)
        first = asyncio.create_task(reader.read(DEFAULT_PROFILE_ID, refresh=True))
        second = asyncio.create_task(reader.read(DEFAULT_PROFILE_ID, refresh=True))
        other = asyncio.create_task(reader.read(WORK_ID, refresh=True))
        await started[DEFAULT_PROFILE_ID].wait()
        await started[WORK_ID].wait()
        # Cancelling one waiter must not cancel the shared refresh for the other.
        first.cancel()
        try:
            await first
        except asyncio.CancelledError:
            pass
        release[DEFAULT_PROFILE_ID].set()
        release[WORK_ID].set()
        res_second = await second
        res_other = await other
        await reader.close()
        assert calls.count(DEFAULT_PROFILE_ID) == 1
        assert calls.count(WORK_ID) == 1
        assert res_second["plans"][0]["name"] == DEFAULT_PROFILE_ID
        assert res_other["plans"][0]["name"] == WORK_ID

    asyncio.run(run())


def test_refresh_child_does_not_fall_back_when_direnv_fails(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)
    monkeypatch.setattr(
        "pcode.remote.workspace_env",
        lambda folder: (None, f"`direnv exec {folder}` exited 1; is its .envrc allowed?"),
    )
    spawned = []

    async def fake_spawn(*args, **kwargs):
        spawned.append((args, kwargs))
        raise AssertionError("should not spawn child when workspace_env fails")

    monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_spawn)
    plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
    assert spawned == []
    assert plans == []
    assert "direnv exec" in error


def test_refresh_child_passes_direnv_env_and_profile_flag(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)
    expected_env = {**os.environ, "CLAUDE_CONFIG_DIR": str(tmp_path / ".claude-p")}
    monkeypatch.setattr("pcode.remote.workspace_env", lambda folder: (expected_env, ""))
    seen: dict[str, object] = {}

    class _FakeProcess:
        returncode = 0

        async def communicate(self):
            payload = {
                "plans": [
                    {
                        "provider": "claude",
                        "name": "Claude",
                        "at": 1,
                        "error": "",
                        "windows": [],
                        "groups": [],
                    }
                ]
            }
            return (json.dumps(payload) + "\n").encode(), b""

    async def fake_spawn(*args, **kwargs):
        seen["args"] = args
        seen["cwd"] = kwargs.get("cwd")
        seen["env"] = kwargs.get("env")
        return _FakeProcess()

    monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_spawn)
    plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
    assert error == ""
    assert [p["provider"] for p in plans] == ["claude"]
    assert seen["cwd"] == Path.home()
    assert seen["env"] is expected_env
    assert "--profile" in seen["args"] and DEFAULT_PROFILE_ID in seen["args"]


def test_child_main_preserves_direnv_for_default_and_isolates_named_profile(
    tmp_path, monkeypatch, capsys
):
    _setup_profiles(tmp_path, monkeypatch)
    personal_claude = str(tmp_path / ".claude-p")
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", personal_claude)
    observed: list[tuple[str | None, str | None]] = []

    def fake_plan_usage(*, refresh: bool, max_age: float = 60.0):
        assert refresh is True
        observed.append((os.environ.get("PCODE_PROFILE_ID"), os.environ.get("CLAUDE_CONFIG_DIR")))
        return [
            {
                "provider": "claude",
                "name": "Claude",
                "at": 1,
                "error": "",
                "windows": [],
                "groups": [],
            }
        ]

    monkeypatch.setattr(mobile_usage, "plan_usage", fake_plan_usage)

    assert mobile_usage.main(["--profile", DEFAULT_PROFILE_ID]) == 0
    out = json.loads(capsys.readouterr().out)
    assert out["plans"][0]["provider"] == "claude"
    assert observed[-1] == (DEFAULT_PROFILE_ID, personal_claude)

    assert mobile_usage.main(["--profile", WORK_ID]) == 0
    out = json.loads(capsys.readouterr().out)
    assert out["plans"][0]["provider"] == "claude"
    expected_work_claude = str(tmp_path / "config" / "profiles" / WORK_ID.lower() / "claude")
    assert observed[-1] == (WORK_ID, expected_work_claude)

    assert mobile_usage.main(["--profile", "unknown"]) == 2


def test_auto_model_cache_path_for_explicit_profile(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    assert auto_model.cache_path_for(WORK_ID.lower()) == (
        tmp_path / "state" / "pcode" / f"usage-{WORK_ID}.json"
    )
