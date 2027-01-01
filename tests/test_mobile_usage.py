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

    for omitted in (None, "", "   "):
        pid, profiles, error = mobile_usage.resolve_profile(omitted)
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
        # Each read looks its profile up in a thread first, so one can arrive late.
        joining = asyncio.Semaphore(0)
        join = reader._refresh

        async def joined(profile_id: str):
            joining.release()
            return await join(profile_id)

        monkeypatch.setattr(reader, "_refresh", joined)
        first = asyncio.create_task(reader.read(DEFAULT_PROFILE_ID, refresh=True))
        second = asyncio.create_task(reader.read(DEFAULT_PROFILE_ID, refresh=True))
        other = asyncio.create_task(reader.read(WORK_ID, refresh=True))
        await started[DEFAULT_PROFILE_ID].wait()
        await started[WORK_ID].wait()
        for _ in range(3):
            await joining.acquire()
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
        lambda folder, environ=None: (
            None,
            f"`direnv exec {folder}` exited 1; is its .envrc allowed?",
        ),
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


def test_refresh_child_passes_direnv_env_pins_dirs_and_scrubs_parent_profile(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)
    monkeypatch.setenv("PCODE_PROFILE_ID", WORK_ID)
    monkeypatch.setenv("PCODE_PROFILE_NAME", "Work")
    monkeypatch.setenv(
        "CLAUDE_CONFIG_DIR", str(tmp_path / "config" / "profiles" / WORK_ID.lower() / "claude")
    )
    personal_claude = str(tmp_path / ".claude-p")
    seen: dict[str, object] = {}

    def fake_workspace_env(folder, environ=None):
        seen["base_env"] = environ
        return {
            **(environ or {}),
            "CLAUDE_CONFIG_DIR": personal_claude,
            "PCODE_CONFIG_DIR": str(tmp_path / "other-config"),
            "XDG_STATE_HOME": str(tmp_path / "other-state"),
        }, ""

    monkeypatch.setattr("pcode.remote.workspace_env", fake_workspace_env)

    class _FakeProcess:
        pid = 12345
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
            return (f"ignored log line\n{json.dumps(payload)}\n").encode(), b""

    async def fake_spawn(*args, **kwargs):
        seen["args"] = args
        seen["cwd"] = kwargs.get("cwd")
        seen["env"] = kwargs.get("env")
        seen["start_new_session"] = kwargs.get("start_new_session")
        return _FakeProcess()

    monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_spawn)
    plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
    assert error == ""
    assert [p["provider"] for p in plans] == ["claude"]
    assert seen["cwd"] == Path.home()
    assert seen["start_new_session"] is True
    assert f"--profile={DEFAULT_PROFILE_ID}" in seen["args"]
    # Inherited non-default profile state was scrubbed before direnv ran.
    base_env = seen["base_env"]
    assert "PCODE_PROFILE_ID" not in base_env
    assert "CLAUDE_CONFIG_DIR" not in base_env
    # Child received direnv's CLAUDE_CONFIG_DIR while keeping daemon config/state dirs pinned.
    child_env = seen["env"]
    assert child_env["CLAUDE_CONFIG_DIR"] == personal_claude
    assert child_env["PCODE_CONFIG_DIR"] == str(tmp_path / "config")
    assert child_env["XDG_STATE_HOME"] == str(tmp_path / "state")


def test_refresh_child_handles_no_direnv_errors_timeout_and_cancel(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)
    monkeypatch.setattr("pcode.remote.workspace_env", lambda folder, environ=None: (None, ""))

    class _ExitProcess:
        def __init__(self, code: int, out: bytes = b"", err: bytes = b""):
            self.pid = 99999
            self.returncode = code
            self._out = out
            self._err = err

        async def communicate(self):
            return self._out, self._err

    # Exit code 65 means deleted profile; exit code 2 (argparse) or 1 is a generic error.
    for code, expected in (
        (mobile_usage._PROFILE_NOT_FOUND_EXIT, mobile_usage.UNKNOWN_PROFILE_ERROR),
        (2, "Your Mac could not read your usage."),
        (1, "Your Mac could not read your usage."),
    ):

        async def spawn_exit(*args, _c=code, **kwargs):
            return _ExitProcess(_c, err=b"boom\n")

        monkeypatch.setattr(asyncio, "create_subprocess_exec", spawn_exit)
        plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
        assert plans == [] and error == expected

    # Malformed or empty stdout on exit 0.
    for bad_out in (b"", b"not json\n", b'{"plans": "wrong"}\n'):

        async def spawn_bad(*args, _o=bad_out, **kwargs):
            return _ExitProcess(0, out=_o)

        monkeypatch.setattr(asyncio, "create_subprocess_exec", spawn_bad)
        plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
        assert plans == [] and error == "Your Mac could not read your usage."

    # Timeout kills child and returns timeout message.
    terminated: list[int] = []

    class _SlowProcess:
        pid = 54321
        returncode = None

        async def communicate(self):
            await asyncio.sleep(10)
            return b"", b""

        def kill(self):
            self.returncode = -9

        async def wait(self):
            return self.returncode

    async def fake_terminate(proc):
        terminated.append(proc.pid)
        proc.kill()

    async def spawn_slow(*args, **kwargs):
        return _SlowProcess()

    monkeypatch.setattr(mobile_usage, "REFRESH_SECONDS", 0.02)
    monkeypatch.setattr(mobile_usage, "_terminate", fake_terminate)
    monkeypatch.setattr(asyncio, "create_subprocess_exec", spawn_slow)
    plans, error = asyncio.run(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
    assert plans == [] and "too long" in error and terminated == [54321]

    # Cancellation also terminates child.
    async def run_cancel():
        task = asyncio.create_task(mobile_usage._run_refresh_child(DEFAULT_PROFILE_ID))
        await asyncio.sleep(0.01)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass

    monkeypatch.setattr(mobile_usage, "REFRESH_SECONDS", 10.0)
    asyncio.run(run_cancel())
    assert terminated == [54321, 54321]


def test_usage_reader_handles_mid_refresh_deletion_exception_and_close(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)

    # 1. Profile deleted mid-refresh triggers fresh profile list without the deleted profile.
    async def deleted_mid_refresh(profile_id: str):
        save_profiles(ProfilesConfig(profiles=[Profile(id=DEFAULT_PROFILE_ID, name="Default")]))
        return [], mobile_usage.UNKNOWN_PROFILE_ERROR

    reader = mobile_usage.UsageReader(refresher=deleted_mid_refresh)
    reply = asyncio.run(reader.read(WORK_ID, refresh=True))
    assert reply["error"] == mobile_usage.UNKNOWN_PROFILE_ERROR
    assert reply["profile"] == "" and reply["plans"] == []
    assert [p["id"] for p in reply["profiles"]] == [DEFAULT_PROFILE_ID]

    # 2. Unexpected refresher exception is caught and evicted so a retry succeeds.
    calls = 0

    async def flaky_refresh(profile_id: str):
        nonlocal calls
        calls += 1
        if calls == 1:
            raise RuntimeError("boom")
        return [
            {
                "provider": "claude",
                "name": "Claude",
                "at": 1,
                "error": "",
                "windows": [],
                "groups": [],
            }
        ], ""

    reader2 = mobile_usage.UsageReader(refresher=flaky_refresh)
    first = asyncio.run(reader2.read(DEFAULT_PROFILE_ID, refresh=True))
    second = asyncio.run(reader2.read(DEFAULT_PROFILE_ID, refresh=True))
    assert first["error"] == "Your Mac could not read your usage."
    assert second["error"] == "" and len(second["plans"]) == 1

    # 3. close() cancels in-flight refreshes.
    cancelled = False

    async def run_close():
        nonlocal cancelled
        started = asyncio.Event()

        async def stuck(profile_id: str):
            nonlocal cancelled
            started.set()
            try:
                await asyncio.sleep(10)
            except asyncio.CancelledError:
                cancelled = True
                raise
            return [], ""

        r = mobile_usage.UsageReader(refresher=stuck)
        waiter = asyncio.create_task(r.read(DEFAULT_PROFILE_ID, refresh=True))
        await started.wait()
        await r.close()
        waiter.cancel()
        try:
            await waiter
        except asyncio.CancelledError:
            pass

    asyncio.run(run_close())
    assert cancelled is True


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

    assert mobile_usage.main(["--profile", "unknown"]) == mobile_usage._PROFILE_NOT_FOUND_EXIT


def test_auto_model_cache_path_validation_and_refresh_guard(tmp_path, monkeypatch):
    import pytest

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    assert auto_model.cache_path_for(WORK_ID.lower()) == (
        tmp_path / "state" / "pcode" / f"usage-{WORK_ID}.json"
    )
    for bad in ("", "   ", "../escape", "-bad"):
        with pytest.raises(ValueError, match="Invalid profile id"):
            auto_model.cache_path_for(bad)
    # Refreshing another profile in-process is refused so credentials can't poison its cache.
    with pytest.raises(ValueError, match="another profile"):
        auto_model.plan_usage(refresh=True, profile_id=WORK_ID)


def test_plan_usage_forwards_manage_url_and_hint_and_clears_stale_hint(tmp_path, monkeypatch):
    _setup_profiles(tmp_path, monkeypatch)
    path = auto_model.cache_path_for(DEFAULT_PROFILE_ID)

    # Fallback without windows still surfaces ChatGPT with its settings link and hint.
    auto_model.record_usage(
        "openai-codex",
        {
            "windows": [],
            "manage_url": "https://chatgpt.com/#settings/Usage",
            "manage_hint": "Or run codex login for live meters",
        },
        path=path,
    )
    plans = auto_model.plan_usage(refresh=False, profile_id=DEFAULT_PROFILE_ID)
    assert len(plans) == 1
    assert plans[0]["provider"] == "openai-codex"
    assert plans[0]["name"] == "ChatGPT"
    assert plans[0]["windows"] == []
    assert plans[0]["manage_url"] == "https://chatgpt.com/#settings/Usage"
    assert plans[0]["manage_hint"] == "Or run codex login for live meters"

    # Once live meters arrive, the stale hint is cleared.
    auto_model.record_usage(
        "openai-codex",
        {
            "windows": [{"key": "weekly", "label": "wk", "used_percent": 33, "reset_at": 9000.0}],
            "manage_url": "https://chatgpt.com/#settings/Usage",
        },
        path=path,
    )
    plans = auto_model.plan_usage(refresh=False, profile_id=DEFAULT_PROFILE_ID)
    assert plans[0]["windows"][0]["used_percent"] == 33
    assert "manage_hint" not in plans[0]

    # A transient UsageUnavailable with manage_url preserves prior live windows and `at`.
    def fail_transient(_provider: str) -> dict:
        raise auto_model.UsageUnavailable(
            "Could not read Codex CLI usage.",
            manage_url="https://chatgpt.com/#settings/Usage",
        )

    before = json.loads(path.read_text())["openai-codex"]["at"]
    monkeypatch.setattr(auto_model, "usage_summary", fail_transient)
    auto_model._read("openai-codex", path)
    plans = auto_model.plan_usage(refresh=False, profile_id=DEFAULT_PROFILE_ID)
    assert plans[0]["windows"][0]["used_percent"] == 33
    assert plans[0]["at"] == before
    assert "Could not read" in plans[0]["error"]

    # On a first-read transient failure with no prior windows, manage_url still surfaces.
    fresh = auto_model.cache_path_for(WORK_ID)
    auto_model._read("openai-codex", fresh)
    fresh_plans = auto_model.plan_usage(refresh=False, profile_id=WORK_ID)
    assert len(fresh_plans) == 1
    assert fresh_plans[0]["manage_url"] == "https://chatgpt.com/#settings/Usage"
    assert "Could not read" in fresh_plans[0]["error"]

    # Signing out hides the plan even if manage_url was previously cached.
    auto_model._write_usage(
        "openai-codex",
        {"error": "No ChatGPT login; run /login openai-codex."},
        path,
    )
    assert auto_model.plan_usage(refresh=False, profile_id=DEFAULT_PROFILE_ID) == []
