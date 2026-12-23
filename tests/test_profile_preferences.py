"""Tests for profile-scoped model and provider preferences."""

from __future__ import annotations

import argparse
import json
import stat
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from pcode import app_spawn, config, gateway, models, preferences, profiles
from pcode.controller import SessionController
from pcode.trust import set_trust

WORK_ID = "11111111-1111-1111-1111-111111111111"
OTHER_ID = "22222222-2222-2222-2222-222222222222"


def _setup_profiles(tmp_path: Path) -> tuple[Path, Path, Path]:
    work_dir = tmp_path / "calendly" / "api"
    other_dir = tmp_path / "other" / "repo"
    default_dir = tmp_path / "personal" / "app"
    for directory in (work_dir, other_dir, default_dir):
        directory.mkdir(parents=True)
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(id=WORK_ID, name="Calendly", directories=[str(work_dir.parent)]),
            profiles.Profile(id=OTHER_ID, name="Other", directories=[str(other_dir.parent)]),
        ]
    )
    profiles.save_profiles(cfg)
    return work_dir, other_dir, default_dir


def test_switching_provider_in_one_profile_does_not_leak_to_default_or_other_profiles(
    tmp_path: Path, monkeypatch
):
    work_dir, other_dir, default_dir = _setup_profiles(tmp_path)

    # Default profile starts on antigravity:gemini-4-neon.
    profiles.apply_profile_env(default_dir)
    SessionController.persist_defaults(Mock(), model="antigravity:gemini-4-neon")
    assert preferences.load_preferences()["model"] == "antigravity:gemini-4-neon"
    assert preferences.recent_providers() == ["antigravity"]

    # Switching provider in Calendly stores its model and recent providers under Calendly only.
    profiles.apply_profile_env(work_dir)
    SessionController.persist_defaults(Mock(), model="google-cloud:gemini-4-neon")
    assert preferences.load_preferences()["model"] == "google-cloud:gemini-4-neon"
    assert preferences.recent_providers() == ["google-cloud"]

    work_prefs_path = preferences.profile_preferences_path()
    assert work_prefs_path is not None
    assert work_prefs_path.is_file()
    assert stat.S_IMODE(work_prefs_path.parent.stat().st_mode) == 0o700
    assert stat.S_IMODE(work_prefs_path.stat().st_mode) == 0o600
    assert json.loads(work_prefs_path.read_text()) == {
        "model": "google-cloud:gemini-4-neon",
        "recent_providers": ["google-cloud"],
    }

    # Creating a new session in Default still gets Default's provider and recent order.
    profiles.apply_profile_env(default_dir)
    assert preferences.load_preferences()["model"] == "antigravity:gemini-4-neon"
    assert preferences.recent_providers() == ["antigravity"]
    assert json.loads(preferences.preferences_path().read_text())["model"] == (
        "antigravity:gemini-4-neon"
    )

    # Switching Default later does not overwrite Calendly's saved provider.
    SessionController.persist_defaults(Mock(), model="google:gemini-4-neon")
    assert preferences.load_preferences()["model"] == "google:gemini-4-neon"
    profiles.apply_profile_env(work_dir)
    assert preferences.load_preferences()["model"] == "google-cloud:gemini-4-neon"
    assert preferences.recent_providers() == ["google-cloud"]

    # An untouched third profile falls back to global model, but does not inherit recent_providers.
    profiles.apply_profile_env(other_dir)
    assert preferences.load_preferences()["model"] == "google:gemini-4-neon"
    assert preferences.recent_providers() == []
    SessionController.persist_defaults(Mock(), model="claude:claude-opus-5-5")
    assert preferences.load_preferences()["model"] == "claude:claude-opus-5-5"

    # Calendly and Default remain untouched by Other.
    profiles.apply_profile_env(work_dir)
    assert preferences.load_preferences()["model"] == "google-cloud:gemini-4-neon"
    profiles.apply_profile_env(default_dir)
    assert preferences.load_preferences()["model"] == "google:gemini-4-neon"


def test_ui_preferences_stay_global_while_provider_settings_stay_profile_scoped(tmp_path: Path):
    work_dir, _, default_dir = _setup_profiles(tmp_path)

    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(
        model="antigravity:gemini-4-neon",
        model_providers="antigravity,claude",
        advisor_model="anthropic:claude-fable-5-2",
        subagent_models="claude:claude-opus-5-5",
        manager_worker_model="claude:claude-sonnet-5-5",
        theme="dark",
    )

    profiles.apply_profile_env(work_dir)
    preferences.update_preferences(
        {
            "model": "google-cloud:gemini-4-neon",
            "model_providers": "google-cloud",
            "advisor_model": "google-cloud:gemini-4-neon",
            "subagent_models": "google-cloud:gemini-4-neon",
            "manager_worker_model": "google-cloud:gemini-4-neon",
            "theme": "light",
        }
    )

    work_prefs = preferences.load_preferences()
    assert work_prefs["model"] == "google-cloud:gemini-4-neon"
    assert work_prefs["model_providers"] == "google-cloud"
    assert work_prefs["advisor_model"] == "google-cloud:gemini-4-neon"
    assert work_prefs["subagent_models"] == "google-cloud:gemini-4-neon"
    assert work_prefs["manager_worker_model"] == "google-cloud:gemini-4-neon"
    assert work_prefs["theme"] == "light"

    # Theme updated globally, while every provider setting stayed isolated from Default.
    profiles.apply_profile_env(default_dir)
    default_prefs = preferences.load_preferences()
    assert default_prefs["theme"] == "light"
    assert default_prefs["model"] == "antigravity:gemini-4-neon"
    assert default_prefs["model_providers"] == "antigravity,claude"
    assert default_prefs["advisor_model"] == "anthropic:claude-fable-5-2"
    assert default_prefs["subagent_models"] == "claude:claude-opus-5-5"
    assert default_prefs["manager_worker_model"] == "claude:claude-sonnet-5-5"


def test_model_catalog_recent_provider_order_is_isolated_per_profile(tmp_path: Path):
    work_dir, _, default_dir = _setup_profiles(tmp_path)
    providers = {"antigravity", "google", "google-cloud"}

    profiles.apply_profile_env(default_dir)
    SessionController.persist_defaults(Mock(), model="antigravity:gemini-4-neon")

    profiles.apply_profile_env(work_dir)
    SessionController.persist_defaults(Mock(), model="google-cloud:gemini-4-neon")
    assert models.model_catalog(providers)[0].startswith("google-cloud:")

    profiles.apply_profile_env(default_dir)
    assert models.model_catalog(providers)[0].startswith("antigravity:")


def test_trusted_project_overlay_still_wins_over_profile_override(
    tmp_path: Path, shipped_folder_trust
):
    work_dir, _, _ = _setup_profiles(tmp_path)
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")

    proj_file = work_dir / ".pcode" / "preferences.json"
    proj_file.parent.mkdir(parents=True)
    proj_file.write_text(json.dumps({"model": "claude:claude-opus-5-5"}))
    preferences.set_project_root(work_dir)

    # Untrusted folder ignores TRUSTED_PROJECT_ONLY keys and keeps the profile model.
    assert preferences.load_preferences()["model"] == "google-cloud:gemini-4-neon"

    set_trust(work_dir, True)
    assert preferences.load_preferences()["model"] == "claude:claude-opus-5-5"


def test_spawn_for_app_resolves_workspace_profile_even_from_other_profile_env(tmp_path: Path):
    work_dir, _, default_dir = _setup_profiles(tmp_path)

    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(model="antigravity:gemini-4-neon")
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")

    def make_args(workspace: Path) -> argparse.Namespace:
        return argparse.Namespace(
            spawn_only="skip",
            workspace=workspace,
            resume=None,
            fork=False,
            fork_turn=None,
            fork_keep_turn=False,
            task=None,
            session_dir=None,
            model=None,
            no_save=False,
            worktree=None,
            no_worktree=True,
            sandbox=False,
            no_sandbox=False,
        )

    spawned_models: list[str | None] = []

    def fake_spawn_host(**kwargs):
        spawned_models.append(kwargs["model"])
        return ("host-1", SimpleNamespace(pid=1234), tmp_path / "host.log")

    # Currently in Calendly env, spawning a new session in Default must pick Default's model.
    with (
        patch("pcode.remote.spawn_host", side_effect=fake_spawn_host),
        patch("pcode.host_protocol.socket_path", return_value=Path("/tmp/host-1.sock")),
    ):
        app_spawn.spawn_for_app(make_args(default_dir))
    assert spawned_models[-1] == "antigravity:gemini-4-neon"

    # Now in Default env, spawning a new session in Calendly must pick Calendly's model.
    with (
        patch("pcode.remote.spawn_host", side_effect=fake_spawn_host),
        patch("pcode.host_protocol.socket_path", return_value=Path("/tmp/host-1.sock")),
    ):
        app_spawn.spawn_for_app(make_args(work_dir))
    assert spawned_models[-1] == "google-cloud:gemini-4-neon"


def test_gateway_start_host_uses_target_workspace_profile_without_mutating_env(
    tmp_path: Path, monkeypatch
):
    import asyncio

    work_dir, _, default_dir = _setup_profiles(tmp_path)
    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(model="antigravity:gemini-4-neon")
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")

    seen: list[str | None] = []
    sock = tmp_path / "h1.sock"
    sock.write_text("")

    def fake_spawn_host(**kwargs):
        seen.append(kwargs["model"])
        return ("h1", SimpleNamespace(poll=lambda: None), tmp_path / "h1.log")

    monkeypatch.setattr(gateway, "spawn_host", fake_spawn_host)
    monkeypatch.setattr(gateway, "_reap", lambda proc: None)
    monkeypatch.setattr(gateway, "socket_path", lambda identity, directory=None: sock)
    monkeypatch.setattr(
        gateway, "find_host", lambda identity, directory=None: SimpleNamespace(id=identity)
    )

    # Caller is running in Calendly env, starting a host in Default workspace.
    asyncio.run(gateway.start_session(default_dir, profile=None))
    assert seen == ["antigravity:gemini-4-neon"]
    assert profiles.active_profile_id() == WORK_ID


def test_config_cli_and_browser_reflect_profile_overrides(tmp_path: Path):
    work_dir, _, default_dir = _setup_profiles(tmp_path)

    profiles.apply_profile_env(default_dir)
    config.configure(["set", "model", "antigravity:gemini-4-neon"])

    profiles.apply_profile_env(work_dir)
    saved_msg = config.configure(["set", "model", "google-cloud:gemini-4-neon"])
    assert "Saved profile default (Calendly)" in saved_msg
    assert config.configure(["get", "model"]) == "google-cloud:gemini-4-neon"
    assert "model = google-cloud:gemini-4-neon (default unset, from profile)" in config.configure(
        ["diff"]
    )

    from pcode.config_ui import ConfigBrowser

    browser = ConfigBrowser(save=config.configure)
    assert browser.effective("model") == ("google-cloud:gemini-4-neon", "profile")
    # Pressing Enter to edit prefills Calendly's override, not Default's global model.
    browser.selected = browser.matches.index("model")
    assert "Profile override" in browser.details()
    assert "google-cloud:gemini-4-neon" in browser.details()
    browser.begin_edit()
    assert browser.value.text == "google-cloud:gemini-4-neon"
    browser.end_edit()

    # Unsetting removes only Calendly's override and falls back to Default's global model.
    unset_msg = config.configure(["unset", "model"])
    assert "Removed profile default (Calendly)" in unset_msg
    assert "antigravity:gemini-4-neon" in unset_msg
    assert config.configure(["get", "model"]) == "antigravity:gemini-4-neon"

    # Unsetting again when no profile override exists reports that it is inheriting.
    noop_msg = config.configure(["unset", "model"])
    assert "No profile default (Calendly)" in noop_msg
    browser.reload()
    browser.selected = browser.matches.index("model")
    assert "Profile override" in browser.details()
    assert "none (inherited)" in browser.details()

    # Re-set in Calendly, then reset clears Calendly's override with 0o600 lock permissions.
    config.configure(["set", "model", "google-cloud:gemini-4-neon"])
    work_lock = Path(str(preferences.profile_preferences_path()) + ".lock")
    work_lock.unlink(missing_ok=True)
    reset_msg = config.configure(["reset"])
    assert "model" in reset_msg
    assert "Calendly" in reset_msg
    assert config.configure(["get", "model"]) == "null"
    assert stat.S_IMODE(work_lock.stat().st_mode) == 0o600


def test_load_preferences_workspace_isolates_project_overlay_and_trust(
    tmp_path: Path, shipped_folder_trust
):
    work_dir, _, default_dir = _setup_profiles(tmp_path)
    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(model="antigravity:gemini-4-neon")
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")

    # Caller's active _project_root is trusted Calendly repo with a project model override.
    (work_dir / ".pcode").mkdir()
    (work_dir / ".pcode" / "preferences.json").write_text(
        json.dumps({"model": "claude:claude-opus-5-5"})
    )
    set_trust(work_dir, True)
    preferences.set_project_root(work_dir)

    # Reading for Default workspace must NOT inherit Calendly's project override or profile.
    assert preferences.load_preferences(workspace=default_dir)["model"] == (
        "antigravity:gemini-4-neon"
    )

    # Reading for Default workspace DOES apply Default's own trusted project overlay.
    (default_dir / ".pcode").mkdir()
    (default_dir / ".pcode" / "preferences.json").write_text(
        json.dumps({"model": "openai-codex:gpt-5"})
    )
    assert preferences.load_preferences(workspace=default_dir)["model"] == (
        "antigravity:gemini-4-neon"
    )
    set_trust(default_dir, True)
    assert preferences.load_preferences(workspace=default_dir)["model"] == "openai-codex:gpt-5"


def test_advisor_off_save_in_profile_shadows_global_advisor_without_changing_default(
    tmp_path: Path,
):
    import asyncio

    from pcode.advisor import AdvisorChoice, saved_advisor

    work_dir, _, default_dir = _setup_profiles(tmp_path)
    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(advisor_model="anthropic:claude-fable-5-2")
    assert saved_advisor() == "anthropic:claude-fable-5-2"

    profiles.apply_profile_env(work_dir)
    assert saved_advisor() == "anthropic:claude-fable-5-2"

    controller = SessionController(view=Mock(), activity=Mock())
    controller.workspace = work_dir
    controller.session_model.start_on("google-cloud:gemini-4-neon")
    controller.advisor = AdvisorChoice(name="anthropic:claude-fable-5-2", chosen=False)
    asyncio.run(controller.set_advisor("off --save"))

    # Calendly now starts with no advisor, while Default keeps its saved advisor.
    assert saved_advisor() is None
    assert config.configure(["get", "advisor_model"]) == "null"
    profiles.apply_profile_env(default_dir)
    assert saved_advisor() == "anthropic:claude-fable-5-2"


def test_malformed_profile_id_is_rejected_and_ignored_from_env(tmp_path: Path, monkeypatch):
    import pytest

    with pytest.raises(ValueError, match="Invalid profile id"):
        profiles.profile_dir("../escape")
    with pytest.raises(ValueError, match="Invalid profile id"):
        profiles.profile_dir("/tmp/escape")

    monkeypatch.setenv("PCODE_PROFILE_ID", "../escape")
    assert preferences.profile_preferences_path() is None


def test_hosted_attach_and_has_model_resolve_target_profile(tmp_path: Path, monkeypatch):
    from pcode import app as pcode_app

    work_dir, _, default_dir = _setup_profiles(tmp_path)
    # Only Calendly has a default model; Default has none.
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")
    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(session_host="on")

    # Launching with -C work_dir from Default env sees Calendly's model for `has_model`.
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("sys.stdout.isatty", lambda: True)
    monkeypatch.setattr("sys.argv", ["pcode", "-C", str(work_dir), "--no-worktree"])
    with patch("pcode.app._run_hosted") as run_hosted:
        pcode_app.main()
    assert run_hosted.called

    # Attaching to a Calendly host from Default env switches the terminal's profile to Calendly.
    entry = SimpleNamespace(
        id="h1",
        session_id="s1",
        model="google-cloud:gemini-4-neon",
        workspace=str(work_dir),
    )
    args = argparse.Namespace(
        attach="h1",
        resume=None,
        workspace=default_dir,
        theme="dark",
        session_dir=None,
        prompt=None,
    )
    with (
        patch("pcode.app._pick_host", return_value=entry),
        patch("pcode.remote.HostLaunch.running", return_value=Mock()),
        patch("pcode.app.PreviewApp") as preview_app,
    ):
        preview_app.return_value.hosted = False
        pcode_app._run_hosted(args)
    assert profiles.active_profile_id() == WORK_ID
    assert preferences.project_preferences_path() == work_dir / ".pcode" / "preferences.json"


def test_cli_main_uses_workspace_profile_model_and_config(tmp_path: Path, monkeypatch, capsys):
    from pcode import app as pcode_app

    work_dir, _, default_dir = _setup_profiles(tmp_path)
    profiles.apply_profile_env(default_dir)
    preferences.save_preferences(model="antigravity:gemini-4-neon")
    profiles.apply_profile_env(work_dir)
    preferences.save_preferences(model="google-cloud:gemini-4-neon")

    # Even while env holds Calendly's profile, `pcode -C default_dir config get model` sees Default.
    monkeypatch.setattr("sys.argv", ["pcode", "-C", str(default_dir), "config", "get", "model"])
    pcode_app.main()
    assert capsys.readouterr().out.strip() == "antigravity:gemini-4-neon"

    # And launching in Calendly from Default's env picks Calendly's model, not Default's.
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("sys.stdout.isatty", lambda: True)
    monkeypatch.setattr("sys.argv", ["pcode", "-C", str(work_dir), "--no-worktree"])
    with patch("pcode.app.PreviewApp") as preview_app:
        pcode_app.main()
    assert preview_app.call_args.kwargs["model"] == "google-cloud:gemini-4-neon"

    # Launching in Default from Calendly's env picks Default's model.
    monkeypatch.setattr("sys.argv", ["pcode", "-C", str(default_dir), "--no-worktree"])
    with patch("pcode.app.PreviewApp") as preview_app:
        pcode_app.main()
    assert preview_app.call_args.kwargs["model"] == "antigravity:gemini-4-neon"
