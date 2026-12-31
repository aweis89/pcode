"""Tests for unified named profiles (`pcode.profiles`)."""

from __future__ import annotations

import json
from pathlib import Path

from pcode import antigravity, profiles, sandbox


def test_claude_status_honors_cli_credentials_without_offering_logout(monkeypatch):
    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "claude")
    monkeypatch.setattr(
        "pcode.claude_sdk.login.auth_status",
        lambda _, env: {"loggedIn": bool(env.get("ANTHROPIC_API_KEY"))},
    )
    monkeypatch.setenv("ANTHROPIC_API_KEY", "synthetic")
    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "subscription")
    assert not profiles._claude_status()["signed_in"]
    monkeypatch.setenv("PCODE_CLAUDE_AUTH", "cli")
    assert profiles._claude_status() == {
        "signed_in": True,
        "detail": "Claude Code environment",
        "can_sign_out": False,
    }


def test_config_normalize_keeps_default_first_and_prunes_dangling_overrides():
    work_id = "11111111-1111-1111-1111-111111111111"
    missing_id = "22222222-2222-2222-2222-222222222222"
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.Profile(id=work_id.lower(), name="Work", directories=["~/work"]),
            profiles.Profile(id=work_id, name="Work Dup"),
        ],
        project_overrides={
            "/tmp/repo-a": work_id.lower(),
            "/tmp/repo-b": missing_id,
        },
    )
    assert cfg.profiles[0].id == profiles.DEFAULT_PROFILE_ID
    assert [p.id for p in cfg.profiles] == [profiles.DEFAULT_PROFILE_ID, work_id]
    assert cfg.project_overrides == {"/tmp/repo-a": work_id}


def test_save_and_load_roundtrip(tmp_path: Path):
    path = tmp_path / "profiles.json"
    work_id = "11111111-1111-1111-1111-111111111111"
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(id=work_id, name="Work", directories=["~/work"]),
        ],
        project_overrides={"/tmp/a": work_id},
    )
    profiles.save_profiles(cfg, path)
    loaded = profiles.load_profiles(path)
    assert loaded.profiles[0].is_default
    assert loaded.profiles[1].id == work_id
    assert loaded.profiles[1].name == "Work"
    assert loaded.profiles[1].directories == ["~/work"]
    assert loaded.project_overrides == {"/tmp/a": work_id}


def test_resolve_profile_precedence_and_component_boundaries(tmp_path: Path):
    work_root = tmp_path / "work"
    work_oss = work_root / "oss"
    workshop = tmp_path / "workshop"
    repo_work = work_root / "api"
    repo_oss = work_oss / "tool"
    repo_override_default = work_root / "personal-scratch"
    for directory in (repo_work, repo_oss, workshop, repo_override_default):
        directory.mkdir(parents=True)

    work_id = "11111111-1111-1111-1111-111111111111"
    oss_id = "22222222-2222-2222-2222-222222222222"
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(id=work_id, name="Work", directories=[str(work_root)]),
            profiles.Profile(id=oss_id, name="OSS", directories=[str(work_oss)]),
        ],
        project_overrides={str(repo_override_default): profiles.DEFAULT_PROFILE_ID},
    )

    # Matches Work directory.
    r1 = profiles.resolve_profile(repo_work, config=cfg)
    assert r1.profile.id == work_id
    assert r1.source == "directory"

    # Deepest directory match wins (work/oss beats work).
    r2 = profiles.resolve_profile(repo_oss, config=cfg)
    assert r2.profile.id == oss_id
    assert r2.source == "directory"

    # Component boundary: `workshop` must NOT match `work`.
    r3 = profiles.resolve_profile(workshop, config=cfg)
    assert r3.profile.is_default
    assert r3.source == "default"

    # Explicit override to Default beats parent `work` directory.
    r4 = profiles.resolve_profile(repo_override_default, config=cfg)
    assert r4.profile.is_default
    assert r4.source == "override"


def test_apply_profile_env_sets_and_scrubs(tmp_path: Path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    work_dir = tmp_path / "work"
    personal_dir = tmp_path / "personal"
    work_dir.mkdir()
    personal_dir.mkdir()

    work_id = "11111111-1111-1111-1111-111111111111"
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(id=work_id, name="Work", directories=[str(work_dir)]),
        ]
    )

    env: dict[str, str] = {}
    resolved = profiles.apply_profile_env(work_dir, config=cfg, env=env)
    assert resolved.profile.id == work_id
    assert env["PCODE_PROFILE_ID"] == work_id
    assert env["PCODE_PROFILE_NAME"] == "Work"
    assert env["CLAUDE_CONFIG_DIR"].endswith(f"{work_id.lower()}/claude")
    assert env["PCODE_CODEX_CREDENTIALS_FILE"].endswith(
        f"{work_id.lower()}/chatgpt-credentials.json"
    )
    assert env["CODEX_HOME"].endswith(f"{work_id.lower()}/codex")
    assert env["PCODE_ANTIGRAVITY_APP_DATA_DIR"].endswith(f"{work_id.lower()}/antigravity")
    assert profiles.active_profile_name(env) == "Work"

    # Switching back to a Default workspace scrubs stale profile vars.
    resolved_default = profiles.apply_profile_env(personal_dir, config=cfg, env=env)
    assert resolved_default.profile.is_default
    assert env["PCODE_PROFILE_ID"] == profiles.DEFAULT_PROFILE_ID
    assert profiles.active_profile_name(env) is None
    for key in profiles.CREDENTIAL_ENV_VARS:
        assert key not in env


def test_antigravity_acp_extra_args(monkeypatch):
    monkeypatch.delenv("PCODE_ANTIGRAVITY_APP_DATA_DIR", raising=False)
    assert antigravity.acp_extra_args() == []
    monkeypatch.setenv("PCODE_ANTIGRAVITY_APP_DATA_DIR", "/tmp/pcode-agy")
    assert antigravity.acp_extra_args() == ["--app-data-dir", "/tmp/pcode-agy"]


def test_sandbox_denies_profiles_dir(tmp_path: Path, monkeypatch):
    cfg_dir = tmp_path / "cfg"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg_dir))
    policy = sandbox.Policy.build([tmp_path], config={})
    profile_dir = cfg_dir / "profiles" / "11111111-1111-1111-1111-111111111111"
    secret = profile_dir / "chatgpt-credentials.json"
    assert not policy.can_read(secret)


def test_profile_auth_cli_status(tmp_path: Path, monkeypatch, capsys):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setattr(
        profiles,
        "provider_auth_statuses",
        lambda is_default: {
            "claude": {"signed_in": False, "detail": "Not signed in"},
            "openai-codex": {"signed_in": True, "detail": "Signed in"},
            "antigravity": {"signed_in": False, "detail": "Not signed in"},
        },
    )
    code = profiles.run_profile_auth_cli(["status"])
    assert code == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["profile_id"] == profiles.DEFAULT_PROFILE_ID
    assert payload["providers"]["openai-codex"]["signed_in"] is True

    # Explicit unknown --profile fails rather than falling back to Default.
    bad_code = profiles.run_profile_auth_cli(
        ["logout", "claude", "--profile", "99999999-9999-9999-9999-999999999999"]
    )
    assert bad_code == 2


def test_apply_profile_env_scrubs_leaked_profile_dir_even_with_default_id(
    tmp_path: Path, monkeypatch
):
    cfg_dir = tmp_path / "cfg"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg_dir))
    personal_dir = tmp_path / "personal"
    personal_dir.mkdir()
    leaked_claude = str(cfg_dir / "profiles" / "11111111-1111-1111-1111-111111111111" / "claude")
    env = {
        "PCODE_PROFILE_ID": profiles.DEFAULT_PROFILE_ID,
        "CLAUDE_CONFIG_DIR": leaked_claude,
    }
    profiles.apply_profile_env(personal_dir, config=profiles.ProfilesConfig(), env=env)
    assert "CLAUDE_CONFIG_DIR" not in env


def test_profile_fallback_models_roundtrip_and_cli_catalog(tmp_path: Path, monkeypatch, capsys):
    import pytest

    from pcode.fallback_chains import save_chain

    cfg_dir = tmp_path / "cfg"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg_dir))
    work_id = "11111111-1111-1111-1111-111111111111"
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(
                id=work_id,
                name="Work",
                directories=["~/work"],
                fallback_models=[
                    "claude:claude-opus-4-6",
                    "antigravity:gemini-4-neon",
                    "claude:claude-opus-4-6",
                    "  ",
                ],
            ),
        ]
    )
    # Normalize deduplicates and strips whitespace.
    assert cfg.profile(work_id).fallback_models == [
        "claude:claude-opus-4-6",
        "antigravity:gemini-4-neon",
    ]
    profiles.save_profiles(cfg)
    raw = json.loads(profiles.profiles_path().read_text())
    # Default with empty backups omits `fallback_models` cleanly.
    assert "fallback_models" not in raw["profiles"][0]
    assert raw["profiles"][1]["fallback_models"] == [
        "claude:claude-opus-4-6",
        "antigravity:gemini-4-neon",
    ]

    # Active profile helper reads the active profile's backups from disk.
    assert profiles.active_profile_fallback_models({"PCODE_PROFILE_ID": work_id}) == [
        "claude:claude-opus-4-6",
        "antigravity:gemini-4-neon",
    ]
    assert profiles.active_profile_fallback_models({}) == []

    # set_profile_fallback_models validates, deduplicates, and saves.
    saved = profiles.set_profile_fallback_models(
        work_id,
        ["antigravity:gemini-4-neon", "openai-codex:gpt-5.4", "chain:extra"],
    )
    assert saved == ["antigravity:gemini-4-neon", "openai-codex:gpt-5.4", "chain:extra"]
    assert profiles.active_profile_fallback_models({"PCODE_PROFILE_ID": work_id}) == saved

    with pytest.raises(ValueError, match="Invalid model entry"):
        profiles.set_profile_fallback_models(work_id, ["not-a-model"])

    # `--profile-auth fallback-catalog` returns chains, active models, and provider labels.
    save_chain("extra", ["claude:claude-opus-4-6", "openai-codex:gpt-5.4"])
    monkeypatch.setattr("pcode.models.active_providers", lambda _cur: {"claude", "antigravity"})
    code = profiles.run_profile_auth_cli(["fallback-catalog", "--profile", work_id])
    assert code == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["profile_id"] == work_id
    assert payload["chains"] == [
        {"name": "extra", "members": ["claude:claude-opus-4-6", "openai-codex:gpt-5.4"]}
    ]
    assert any(m.startswith("claude:") for m in payload["models"])
    assert any(m.startswith("antigravity:") for m in payload["models"])
    assert payload["providers"]["claude"] == "Claude Code"
    assert payload["providers"]["antigravity"] == "Antigravity"
    assert payload["providers"]["openai-codex"] == "ChatGPT plan"
