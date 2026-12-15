"""Per-profile variables and secrets, per-profile MCP sign-ins and defaults."""

from __future__ import annotations

import io
import json
import os
import subprocess
import sys
from types import SimpleNamespace

import pytest

from pcode import mcp, profile_secrets, profiles

WORK = "11111111-1111-1111-1111-111111111111"
HOME = "22222222-2222-2222-2222-222222222222"


@pytest.fixture
def two_profiles():
    cfg = profiles.ProfilesConfig(
        profiles=[
            profiles.default_profile(),
            profiles.Profile(id=WORK, name="Work"),
            profiles.Profile(id=HOME, name="Home"),
        ]
    )
    profiles.save_profiles(cfg)
    return cfg


def test_variables_are_owner_only_and_never_listed_with_values():
    profile_secrets.set_variable(WORK, "API_TOKEN", "s3cret")
    path = profile_secrets.path(WORK)
    assert oct(path.stat().st_mode & 0o777) == "0o600"
    assert oct(path.parent.stat().st_mode & 0o777) == "0o700"
    assert profile_secrets.load(WORK)["API_TOKEN"] == profile_secrets.Variable("s3cret")
    rows = profile_secrets.describe(WORK, env={})
    assert rows == [{"name": "API_TOKEN", "shell": False, "state": "inactive"}]
    assert "s3cret" not in json.dumps(rows)


def test_replacing_a_value_keeps_its_visibility():
    profile_secrets.set_variable(WORK, "A", "1", shell=True)
    profile_secrets.set_variable(WORK, "A", "2")
    assert profile_secrets.load(WORK)["A"] == profile_secrets.Variable("2", shell=True)


@pytest.mark.parametrize("name", ["PATH", "PCODE_X", "1BAD", "A-B", "CLAUDE_CONFIG_DIR", "DYLD_X"])
def test_reserved_and_invalid_names_are_refused(name):
    with pytest.raises(ValueError):
        profile_secrets.set_variable(WORK, name, "x")


def test_apply_sets_hides_and_leaves_the_environment_alone():
    profile_secrets.set_variable(WORK, "HIDDEN", "h")
    profile_secrets.set_variable(WORK, "SHOWN", "s", shell=True)
    profile_secrets.set_variable(WORK, "FROM_ENVRC", "profile")
    env = {"FROM_ENVRC": "envrc"}
    assert sorted(profile_secrets.apply(WORK, env)) == ["HIDDEN", "SHOWN"]
    assert env["HIDDEN"] == "h" and env["SHOWN"] == "s"
    assert env["FROM_ENVRC"] == "envrc"  # More specific than the profile.
    assert profile_secrets.hidden_names(env) == ["HIDDEN"]
    states = {row["name"]: row["state"] for row in profile_secrets.describe(WORK, env)}
    assert states == {"FROM_ENVRC": "overridden", "HIDDEN": "active", "SHOWN": "active"}


def test_switching_profiles_withdraws_the_first_profiles_values():
    profile_secrets.set_variable(WORK, "TOKEN", "work")
    profile_secrets.set_variable(WORK, "ONLY_WORK", "w")
    profile_secrets.set_variable(HOME, "TOKEN", "home")
    env: dict[str, str] = {}
    profile_secrets.apply(WORK, env)
    # A child under the same env, but a directory whose `.envrc` reset one.
    env["ONLY_WORK"] = "from-envrc"
    profile_secrets.apply(HOME, env)
    assert env["TOKEN"] == "home"
    assert env["ONLY_WORK"] == "from-envrc"  # Not ours any more: left alone.
    profile_secrets.apply(profiles.DEFAULT_PROFILE_ID, env)
    assert "TOKEN" not in env
    assert profile_secrets.APPLIED_ENV not in env and profile_secrets.HIDDEN_ENV not in env


def test_apply_profile_env_loads_secrets_and_scopes_mcp_sign_ins(two_profiles):
    profile_secrets.set_variable(WORK, "WORK_KEY", "k")
    env: dict[str, str] = {}
    profiles.apply_profile_env(profile_id=WORK, env=env, config=two_profiles)
    assert env["WORK_KEY"] == "k"
    expected = profiles.profile_dir(WORK) / "mcp-credentials.json"
    assert env[profiles.MCP_CREDENTIALS_ENV] == str(expected)
    profiles.apply_profile_env(profile_id=profiles.DEFAULT_PROFILE_ID, env=env, config=two_profiles)
    assert "WORK_KEY" not in env
    assert profiles.MCP_CREDENTIALS_ENV not in env


def test_mcp_credentials_follow_the_profile(monkeypatch, tmp_path):
    shared = mcp.credentials_path()
    assert shared.name == "mcp-credentials.json"
    monkeypatch.setenv(mcp.CREDENTIALS_ENV, str(tmp_path / "work.json"))
    from pcode.mcp_oauth import CredentialStore, credentials_path

    assert credentials_path() == tmp_path / "work.json"
    assert CredentialStore()._path == tmp_path / "work.json"


def test_sandbox_denies_a_profile_credentials_file_outside_profiles(monkeypatch, tmp_path):
    from pcode import sandbox

    outside = tmp_path / "elsewhere" / "mcp.json"
    monkeypatch.setenv(mcp.CREDENTIALS_ENV, str(outside))
    policy = sandbox.Policy.build([tmp_path], config={})
    assert str(outside) in policy.deny_read


def test_shell_and_outside_commands_do_not_see_hidden_variables(monkeypatch, tmp_path):
    from pcode.agent import _job_shell

    profile_secrets.set_variable(WORK, "HIDDEN_TOKEN", "h")
    profile_secrets.set_variable(WORK, "SHELL_TOKEN", "s", shell=True)
    monkeypatch.delenv("HIDDEN_TOKEN", raising=False)
    monkeypatch.delenv("SHELL_TOKEN", raising=False)
    profile_secrets.apply(WORK)
    try:
        shell = _job_shell(tmp_path)
        assert "HIDDEN_TOKEN" in shell.denied_env_patterns
        assert "SHELL_TOKEN" not in shell.denied_env_patterns
        env = profile_secrets.command_env()
        assert "HIDDEN_TOKEN" not in env and env["SHELL_TOKEN"] == "s"
        from pcode.antigravity import child_env

        assert "HIDDEN_TOKEN" not in child_env() and "SHELL_TOKEN" in child_env()
    finally:
        profile_secrets.withdraw(os.environ)


def test_agent_commands_never_inherit_vault_authorization(monkeypatch, tmp_path):
    from dataclasses import replace

    from pcode.agent import _job_shell

    vault = dict.fromkeys(
        [
            "BW_SESSION",
            "BW_PASSWORD",
            "BW_CLIENTSECRET",
            "OP_SESSION_demo",
            "OP_SERVICE_ACCOUNT_TOKEN",
            "OP_CONNECT_TOKEN",
        ],
        "synthetic",
    )
    for name, value in vault.items():
        monkeypatch.setenv(name, value)
    shell = _job_shell(tmp_path)
    assert vault.keys().isdisjoint(shell.env)
    assert vault.keys().isdisjoint(profile_secrets.command_env())
    # A later environment overlay still passes through Harness's denied list.
    tool = replace(shell, env={**vault, "KEEP": "yes"}).get_toolset()
    assert tool._resolve_env() == {"KEEP": "yes"}


def write_servers(servers):
    path = mcp.config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"mcpServers": servers}))
    return path


def test_profile_defaults_override_mcp_json(monkeypatch):
    path = write_servers({"a": {"command": "x", "enabled": True}, "b": {"command": "y"}})
    assert mcp.default_servers(profiles.DEFAULT_PROFILE_ID) == ["a"]
    mcp.save_profile_default(WORK, "a", False)
    mcp.save_profile_default(WORK, "b", True)
    assert mcp.default_servers(WORK) == ["b"]
    assert mcp.default_servers(profiles.DEFAULT_PROFILE_ID) == ["a"]  # mcp.json untouched.
    mcp.save_profile_default(WORK, "a", None)
    assert mcp.default_servers(WORK) == ["a", "b"]
    # `--save` follows the active profile.
    monkeypatch.setenv(profiles.PROFILE_ID_ENV, WORK)
    assert mcp.save_default("b", False) == mcp.profile_defaults_path(WORK)
    assert mcp.default_servers() == ["a"]
    assert "enabled" not in json.loads(path.read_text())["mcpServers"]["b"]
    monkeypatch.delenv(profiles.PROFILE_ID_ENV)
    assert mcp.save_default("b", True) == mcp.config_path()
    assert json.loads(path.read_text())["mcpServers"]["b"]["enabled"] is True


def test_add_and_remove_remote_servers():
    write_servers({})
    mcp.add_server(
        "drive",
        "https://mcp.example.com/mcp",
        oauth=True,
        client_id="cid",
        client_secret_var="DRIVE_SECRET",
        description="  Google   Drive ",
    )
    entry = mcp.configured_servers()["drive"]
    assert entry == {
        "url": "https://mcp.example.com/mcp",
        "auth": "oauth",
        "client_id": "cid",
        "client_secret": "${DRIVE_SECRET}",
        "description": "Google Drive",
    }
    with pytest.raises(ValueError, match="already exists"):
        mcp.add_server("drive", "https://x.example.com")
    with pytest.raises(ValueError):
        mcp.add_server("ftp", "ftp://x.example.com")
    with pytest.raises(ValueError):
        mcp.add_server("noauth", "https://x.example.com", client_id="cid")
    mcp.remove_server("drive")
    assert mcp.configured_servers() == {}


def test_withholds_schemas_follows_a_fallback_chains_first_model():
    inner = SimpleNamespace(tool_deferral_mode="standalone")
    chain = SimpleNamespace(models=[inner, SimpleNamespace(tool_deferral_mode=None)])
    assert mcp._withholds_schemas(SimpleNamespace(wrapped=chain))
    assert not mcp._withholds_schemas(SimpleNamespace(tool_deferral_mode=None))


def test_has_proxied_servers_ignores_direct_only_configs():
    write_servers({})
    assert not mcp.has_proxied_servers()
    write_servers({"fetch": {"command": "echo", "direct": True}})
    assert not mcp.has_proxied_servers()
    write_servers({"fetch": {"command": "echo", "direct": True}, "docs": {"command": "echo"}})
    assert mcp.has_proxied_servers()


def _cli(*args, stdin: str = ""):
    return subprocess.run(
        [
            sys.executable,
            "-c",
            "import sys; from pcode.cli import main; sys.exit(main())",
            "--profile-auth",
            *args,
        ],
        input=stdin,
        capture_output=True,
        text=True,
        timeout=60,
        env=os.environ.copy(),
    )


def test_settings_cli_round_trip(two_profiles):
    write_servers({"docs": {"command": "x", "enabled": True}})
    assert _cli("env-set", "TOKEN", "--profile", WORK, stdin="v@lue\n").returncode == 0
    assert profile_secrets.load(WORK)["TOKEN"] == profile_secrets.Variable("v@lue")
    listed = _cli("env-list", "--profile", WORK)
    assert json.loads(listed.stdout)["vars"] == [{"name": "TOKEN", "shell": False}]
    assert "v@lue" not in listed.stdout + listed.stderr
    assert _cli("env-shell", "TOKEN", "on", "--profile", WORK).returncode == 0
    assert profile_secrets.load(WORK)["TOKEN"].shell
    refused = _cli("env-set", "PATH", "--profile", WORK, stdin="x")
    assert refused.returncode != 0 and "PATH" in refused.stderr
    assert _cli("mcp-default", "docs", "off", "--profile", WORK).returncode == 0
    status = json.loads(_cli("mcp-status", "--profile", WORK).stdout)
    assert status["servers"][0] | {} == {
        "name": "docs",
        "transport": "stdio",
        "url": None,
        "oauth": False,
        "signed_in": None,
        "default_on": False,
        "default_source": "profile",
        "description": None,
    }
    assert _cli("env-unset", "TOKEN", "--profile", WORK).returncode == 0
    assert profile_secrets.load(WORK) == {}


def test_env_command_saves_a_masked_value(monkeypatch):
    from rich.console import Console

    from pcode.app import PreviewApp

    output = io.StringIO()
    app = PreviewApp(model="test:local", console=Console(file=output, width=140))

    async def read_secret(title, prompt, detail=""):
        return "typed-value"

    monkeypatch.setattr(app.controller.view, "read_secret", read_secret, raising=False)
    monkeypatch.delenv("NEW_TOKEN", raising=False)
    import asyncio

    try:
        asyncio.run(app.controller.profile_env("set NEW_TOKEN"))
        assert profile_secrets.load(profiles.DEFAULT_PROFILE_ID)["NEW_TOKEN"].value == (
            "typed-value"
        )
        assert os.environ["NEW_TOKEN"] == "typed-value"  # pcode itself sees it now.
        asyncio.run(app.controller.profile_env("list"))
        assert "NEW_TOKEN: hidden from commands" in output.getvalue()
        assert "typed-value" not in output.getvalue()
    finally:
        profile_secrets.withdraw(os.environ)


def test_markers_with_value_fingerprints_are_kept_from_commands(monkeypatch, tmp_path):
    from pcode.agent import _job_shell

    profile_secrets.set_variable(WORK, "PIN", "1234")
    monkeypatch.delenv("PIN", raising=False)
    profile_secrets.apply(WORK)
    try:
        env = profile_secrets.command_env()
        assert profile_secrets.APPLIED_ENV not in env and profile_secrets.HIDDEN_ENV not in env
        denied = _job_shell(tmp_path).denied_env_patterns
        assert {profile_secrets.APPLIED_ENV, profile_secrets.HIDDEN_ENV} <= set(denied)
    finally:
        profile_secrets.withdraw(os.environ)


def test_an_unreadable_store_is_never_overwritten():
    profile_secrets.set_variable(WORK, "KEEP", "k")
    path = profile_secrets.path(WORK)
    path.write_text("{truncated")
    with pytest.raises(ValueError, match="fix or remove"):
        profile_secrets.set_variable(WORK, "NEW", "x")
    assert path.read_text() == "{truncated"
    assert profile_secrets.load(WORK) == {}  # Readers still degrade quietly.
    write_servers({"a": {"command": "x"}})
    defaults = mcp.profile_defaults_path(WORK)
    defaults.write_text("not json")
    with pytest.raises(ValueError, match="fix or remove"):
        mcp.save_profile_default(WORK, "a", True)
    assert defaults.read_text() == "not json"


def test_mcp_status_prints_the_url_as_written(two_profiles, monkeypatch):
    write_servers({"svc": {"url": "https://example.invalid/mcp?key=${SVC_KEY}", "auth": "oauth"}})
    profile_secrets.set_variable(WORK, "SVC_KEY", "s3cr3t-value")
    monkeypatch.delenv("SVC_KEY", raising=False)
    result = _cli("mcp-status", "--profile", WORK)
    assert "s3cr3t-value" not in result.stdout + result.stderr
    assert json.loads(result.stdout)["servers"][0]["url"].endswith("${SVC_KEY}")


def test_settings_cli_explicit_visibility_and_flag_like_text(two_profiles):
    write_servers({})
    assert _cli("env-set", "T", "--shell", "--profile", WORK, stdin="a").returncode == 0
    assert _cli("env-set", "T", "--no-shell", "--profile", WORK, stdin="b").returncode == 0
    assert profile_secrets.load(WORK)["T"] == profile_secrets.Variable("b", shell=False)
    added = _cli(
        "mcp-add", "docs", "https://y.example.com", "--description=--profile=X", "--profile", WORK
    )
    assert added.returncode == 0, added.stderr
    assert mcp.configured_servers()["docs"]["description"] == "--profile=X"
