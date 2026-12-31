"""Tests for multi-account profiles (`PROVIDER@PROFILE`, `PROVIDER@*`) and `/accounts`."""

from __future__ import annotations

import asyncio
import os
import stat
from io import StringIO
from types import SimpleNamespace

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.models.function import FunctionModel
from rich.console import Console

from pcode import codex_login
from pcode.accounts import (
    ParsedModelSpec,
    all_configured_accounts,
    base_provider,
    configured_profiles,
    expand_wildcard_profiles,
    parse_model_spec,
    profile_credentials_path,
    read_api_key_profile,
    register_profile,
    remove_profile,
    rename_profile,
    reorder_profiles,
    save_api_key_profile,
    should_rotate_account,
    strip_profile,
)
from pcode.agent import codex_model, resolve_model
from pcode.app import PreviewApp
from pcode.aside import SideTarget, prompt_target
from pcode.auth import LoginError
from pcode.cache_settings import model_settings
from pcode.commands import SlashCompleter
from pcode.fallback_chains import (
    FailoverCandidate,
    FailoverModel,
    expand_failover_plan,
    save_chain,
)
from pcode.live import AgentRuntime
from pcode.models import active_providers, has_provider
from pcode.preferences import effort_setting
from pcode.runtime import Message, TextDelta


def _tokens(account_id: str = "acct-default"):
    return codex_login.Credentials(
        client_id="issued",
        subject=account_id,
        access_token=f"access-{account_id}",
        refresh_token=f"refresh-{account_id}",
        id_token="id",
        scopes=["chatgpt.tokens.use.direct"],
        expires_at=9999999999,
    )


def _make_app(model: str = "openai-codex:gpt-5.6-luna"):
    buffer = StringIO()
    runtime = SimpleNamespace(agent=SimpleNamespace(model="original"), history=[])
    app = PreviewApp(model=model, runtime=runtime, console=Console(file=buffer, color_system=None))
    return app, runtime, buffer


def _complete(app: PreviewApp, text: str) -> list[str]:
    completer = SlashCompleter(app.registry)
    return [c.text for c in completer.get_completions(Document(text), CompleteEvent())]


# --- Parsing & helpers ---


@pytest.mark.parametrize(
    ("spec", "expected"),
    [
        ("openai-codex@work:gpt-5.6-luna", ParsedModelSpec("openai-codex", "work", "gpt-5.6-luna")),
        ("openai@work:gpt-5", ParsedModelSpec("openai", "work", "gpt-5")),
        (
            "anthropic@personal:claude-sonnet-5",
            ParsedModelSpec("anthropic", "personal", "claude-sonnet-5"),
        ),
        ("openai-codex@*:gpt-5.6-luna", ParsedModelSpec("openai-codex", "*", "gpt-5.6-luna")),
        (
            "openrouter@team_1:anthropic/claude-sonnet-5",
            ParsedModelSpec("openrouter", "team_1", "anthropic/claude-sonnet-5"),
        ),
        ("openai:gpt-5", ParsedModelSpec("openai", None, "gpt-5")),
        ("ollama:llama3:8b", ParsedModelSpec("ollama", None, "llama3:8b")),
    ],
)
def test_parse_model_spec(spec, expected):
    parsed = parse_model_spec(spec)
    assert parsed == expected
    assert base_provider(spec) == expected.provider
    assert has_provider(spec) is True
    assert strip_profile(spec) == f"{expected.provider}:{expected.model_id}"


def test_a_target_in_a_quoted_line_is_only_text():
    quote = "> From your reply to “use +low”:\n>\n> run it with $openai-codex:gpt-5.6-luna+high"
    assert prompt_target(f"why?\n\n{quote}") == (None, f"why?\n\n{quote}")
    target, rest = prompt_target(f"why? +high\n\n{quote}")
    assert target == SideTarget(effort="high")
    assert rest == f"why?\n\n{quote}"


def test_profile_aware_settings_effort_and_inline_prompt_target():
    assert model_settings("openai-codex@work:gpt-5.6-luna") == {
        "openai_reasoning_summary": "detailed"
    }
    assert model_settings("anthropic@personal:claude-sonnet-5")["anthropic_cache"] == "5m"
    assert effort_setting("openai-codex@work:gpt-5.6-luna") == "openai_reasoning_effort"
    assert effort_setting("openai-codex@*:gpt-5.6-luna") == "openai_reasoning_effort"

    target, rest = prompt_target("$openai-codex@work:gpt-5.6-luna+high explain this")
    assert target == SideTarget("openai-codex@work:gpt-5.6-luna", "high")
    assert rest == "explain this"

    wild, rest2 = prompt_target("$anthropic@*:claude-sonnet-5 check tests")
    assert wild == SideTarget("anthropic@*:claude-sonnet-5", "")
    assert rest2 == "check tests"


# --- Credential storage, ordering, rename, remove ---


def test_api_key_profile_storage_permissions_and_resolution(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)

    path_work = save_api_key_profile("openai", "work", "sk-work-key-123456")
    path_personal = save_api_key_profile("anthropic", "personal", "sk-ant-personal-123456")

    assert path_work.stat().st_mode & 0o777 == 0o600
    assert path_personal.stat().st_mode & 0o777 == 0o600
    assert read_api_key_profile("openai", "work") == "sk-work-key-123456"
    assert read_api_key_profile("anthropic", "personal") == "sk-ant-personal-123456"

    # Active providers includes providers that only have named profiles.
    active = active_providers(None)
    assert "openai" in active
    assert "anthropic" in active

    # Resolve models using stored profile keys.
    openai_m = resolve_model("openai@work:gpt-5")
    assert openai_m.provider.client.api_key == "sk-work-key-123456"

    anthropic_m = resolve_model("anthropic@personal:claude-sonnet-5")
    assert anthropic_m.provider.client.api_key == "sk-ant-personal-123456"

    # Missing profile fails cleanly without leaking details.
    with pytest.raises(LoginError, match="No usable stored API key for openai@missing"):
        resolve_model("openai@missing:gpt-5")


def test_codex_named_profile_coexists_with_default_login(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path / "no-cli"))
    monkeypatch.delenv("PCODE_LLM_PROXY", raising=False)

    default_path = profile_credentials_path("openai-codex", "default")
    assert default_path == tmp_path / "chatgpt-credentials.json"
    codex_login.write_credentials(default_path, _tokens("acct-default"))

    # Add a named profile beside it.
    work_path = profile_credentials_path("openai-codex", "work")
    codex_login.write_credentials(work_path, _tokens("acct-work"))
    register_profile("openai-codex", "work")

    assert work_path == tmp_path / "accounts/openai-codex/work/chatgpt-credentials.json"
    assert configured_profiles("openai-codex") == ["default", "work"]

    default_model = codex_model("openai-codex:gpt-5.6-luna")
    work_model = codex_model("openai-codex@work:gpt-5.6-luna")
    assert default_model.provider._auth.path == default_path
    assert work_model.provider._auth.path == work_path

    with pytest.raises(ValueError, match="ChatGPT"):
        resolve_model("openai-codex@*:gpt-5.6-luna")

    registration = work_path.with_suffix(".registration.json")
    registration.write_text("{}")
    rename_profile("openai-codex", "work", "office")
    office = profile_credentials_path("openai-codex", "office")
    assert codex_login.read_credentials(office).subject == "acct-work"
    revoked = []
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *args: revoked.append(args) or True)
    assert remove_profile("openai-codex", "office")
    assert revoked == [("issued", "refresh-acct-work")]
    assert office.with_name(registration.name).is_file()
    assert configured_profiles("openai-codex") == ["default"]
    assert codex_login.read_credentials(default_path).subject == "acct-default"


def test_codex_accounts_ignore_legacy_and_cli_files(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path))
    (tmp_path / "auth.json").touch()
    (tmp_path / "codex-credentials.json").touch()
    legacy = tmp_path / "accounts/openai-codex/work.json"
    legacy.parent.mkdir(parents=True)
    legacy.touch()
    assert configured_profiles("openai-codex") == []
    assert not remove_profile("openai-codex", "work")
    assert legacy.exists()


def test_profile_order_rename_and_remove(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)

    save_api_key_profile("openai", "alpha", "sk-alpha-111111")
    save_api_key_profile("openai", "beta", "sk-beta-222222")
    save_api_key_profile("openai", "gamma", "sk-gamma-333333")

    assert configured_profiles("openai") == ["alpha", "beta", "gamma"]
    assert expand_wildcard_profiles("openai@*:gpt-5") == [
        "openai@alpha:gpt-5",
        "openai@beta:gpt-5",
        "openai@gamma:gpt-5",
    ]

    # Reorder priority (unspecified remaining profiles stay after).
    new_order = reorder_profiles("openai", ["gamma", "alpha"])
    assert new_order == ["gamma", "alpha", "beta"]
    assert expand_wildcard_profiles("openai@*:gpt-5") == [
        "openai@gamma:gpt-5",
        "openai@alpha:gpt-5",
        "openai@beta:gpt-5",
    ]

    # Rename preserves priority position and credentials.
    rename_profile("openai", "alpha", "work")
    assert configured_profiles("openai") == ["gamma", "work", "beta"]
    assert read_api_key_profile("openai", "work") == "sk-alpha-111111"

    # Remove drops credential file and order entry.
    assert remove_profile("openai", "beta") is True
    assert configured_profiles("openai") == ["gamma", "work"]
    assert all_configured_accounts()["openai"] == ["gamma", "work"]


def test_wildcard_with_no_configured_accounts_raises(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    with pytest.raises(ValueError, match="No configured accounts for openai"):
        expand_wildcard_profiles("openai@*:gpt-5")


# --- Account rotation on streaming errors ---


@pytest.mark.parametrize(
    ("error", "expected"),
    [
        (ModelHTTPError(429, "m", {"error": {"type": "rate_limit_error"}}), True),
        (ModelHTTPError(401, "m", {"error": {"message": "invalid_api_key"}}), True),
        (ModelHTTPError(403, "m", {"error": {"message": "5-hour limit reached"}}), True),
        (ModelHTTPError(402, "m", {"error": {"message": "insufficient_quota"}}), True),
        (LoginError("expired token"), True),
        (ModelHTTPError(400, "m", {"error": {"message": "bad request"}}), False),
        (ModelHTTPError(500, "m", {"error": {"message": "internal server error"}}), False),
    ],
)
def test_should_rotate_account_classification(error, expected):
    assert should_rotate_account(error) is expected


def test_wildcard_account_rotation_on_rate_limit_and_quota():
    calls: list[str] = []
    notices: list[str] = []

    async def acct1_stream(messages, info):
        calls.append("work")
        raise ModelHTTPError(
            status_code=429,
            model_name="gpt-5.6-luna",
            body={"error": {"type": "rate_limit_error", "message": "5-hour limit reached"}},
        )
        yield "never"

    async def acct2_stream(messages, info):
        calls.append("personal")
        yield "answered on personal account"

    fm = FailoverModel.from_models(
        "openai@*:gpt-5.6-luna",
        [
            (
                "openai@work:gpt-5.6-luna",
                FunctionModel(stream_function=acct1_stream, model_name="gpt-5.6-luna"),
            ),
            (
                "openai@personal:gpt-5.6-luna",
                FunctionModel(stream_function=acct2_stream, model_name="gpt-5.6-luna"),
            ),
        ],
        account_rotation=True,
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        return [e async for e in runtime.stream("hi")]

    events = asyncio.run(run())
    assert calls == ["work", "personal"]
    assert len(notices) == 1
    assert "openai@work:gpt-5.6-luna" in notices[0]
    assert "Rotating to account openai@personal:gpt-5.6-luna" in notices[0]
    assert any(
        isinstance(e, (TextDelta, Message))
        and "answered on personal account" in getattr(e, "text", getattr(e, "markdown", ""))
        for e in events
    )


def test_wildcard_account_does_not_rotate_on_400_bad_request():
    calls: list[str] = []

    async def acct1_stream(messages, info):
        calls.append("work")
        raise ModelHTTPError(
            status_code=400,
            model_name="gpt-5",
            body={"error": {"message": "invalid parameter"}},
        )
        yield "never"

    async def acct2_stream(messages, info):
        calls.append("personal")
        yield "should not run"

    fm = FailoverModel.from_models(
        "openai@*:gpt-5",
        [
            ("openai@work:gpt-5", FunctionModel(stream_function=acct1_stream, model_name="gpt-5")),
            (
                "openai@personal:gpt-5",
                FunctionModel(stream_function=acct2_stream, model_name="gpt-5"),
            ),
        ],
        account_rotation=True,
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0

    async def run():
        with pytest.raises(ModelHTTPError) as exc:
            async for _ in runtime.stream("hi"):
                pass
        return exc.value

    caught = asyncio.run(run())
    assert caught.status_code == 400
    assert calls == ["work"]


def test_combined_chain_with_wildcard_rotates_accounts_or_skips_group_on_outage(
    tmp_path, monkeypatch
):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)

    save_api_key_profile("openai", "work", "sk-work-111111")
    save_api_key_profile("openai", "personal", "sk-pers-222222")
    save_chain("combo", ["openai@*:gpt-5", "anthropic:claude-sonnet-5"])

    plan = expand_failover_plan("chain:combo")
    assert plan == [
        FailoverCandidate("openai@work:gpt-5", group=0, is_account_rotation=True),
        FailoverCandidate("openai@personal:gpt-5", group=0, is_account_rotation=True),
        FailoverCandidate("anthropic:claude-sonnet-5", group=1, is_account_rotation=False),
    ]

    # On 503 outage, skip remaining openai accounts and jump straight to anthropic.
    calls: list[str] = []
    notices: list[str] = []

    async def outage(messages, info):
        calls.append("openai-work")
        raise ModelHTTPError(
            status_code=503, model_name="gpt-5", body={"error": {"message": "down"}}
        )
        yield "never"

    async def unused_acct(messages, info):
        calls.append("openai-personal")
        yield "never"

    async def anthropic_ok(messages, info):
        calls.append("anthropic")
        yield "anthropic took over"

    m_work = FunctionModel(stream_function=outage, model_name="gpt-5")
    m_pers = FunctionModel(stream_function=unused_acct, model_name="gpt-5")
    m_anth = FunctionModel(stream_function=anthropic_ok, model_name="claude-sonnet-5")
    fm = FailoverModel(
        "chain:combo",
        plan,
        [m_work, m_pers, m_anth],
        prebound_models={0: m_work, 1: m_pers, 2: m_anth},
    )
    runtime = AgentRuntime(Agent(fm))
    runtime.retry_attempts = 0
    runtime.retry_notice = notices.append

    async def run():
        return [e async for e in runtime.stream("hi")]

    asyncio.run(run())
    assert calls == ["openai-work", "anthropic"]
    assert "Falling back to anthropic:claude-sonnet-5" in notices[0]


# --- /login PROVIDER@PROFILE, /logout PROVIDER@PROFILE, /accounts ---


def test_login_codex_named_profile_and_logout(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path / "no-cli"))
    app, runtime, buffer = _make_app("openai-codex@work:gpt-5.6-luna")
    seen_paths = []

    async def fake_login(*, path=None, notify=None, **kwargs):
        seen_paths.append(path)
        codex_login.write_credentials(path, _tokens("acct-work"))
        if notify:
            notify("https://auth.openai.com/oauth/authorize?state=work")

    monkeypatch.setattr(codex_login, "login", fake_login)
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *_: True)
    monkeypatch.setattr("pcode.agent.resolve_model", lambda m: f"rebuilt {m}")

    app.handle("/login openai-codex@work")
    assert app.controller.logins.requested == "openai-codex@work"
    asyncio.run(app.controller.logins.perform_login())

    assert seen_paths == [profile_credentials_path("openai-codex", "work")]
    assert runtime.agent.model == "rebuilt openai-codex@work:gpt-5.6-luna"
    assert "profile 'work'" in buffer.getvalue()
    assert configured_profiles("openai-codex") == ["work"]

    # Logout named profile.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/logout openai-codex@work")
    assert app.controller.logins.logout_requested == "openai-codex@work"
    asyncio.run(app.controller.logins.perform_logout())
    assert "Removed stored profile openai-codex@work" in buffer.getvalue()
    assert configured_profiles("openai-codex") == []
    assert seen_paths[0].with_suffix(".registration.json").is_file()


def test_login_api_key_profile_via_secret_prompt(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    app, _, buffer = _make_app("anthropic:claude-sonnet-5")

    async def fake_read_secret(title, prompt, detail=""):
        assert "Anthropic" in title and "work" in title
        return "sk-ant-secret-999999"

    monkeypatch.setattr(app.controller.view, "read_secret", fake_read_secret)
    app.handle("/login anthropic@work")
    assert app.controller.logins.requested == "anthropic@work"
    asyncio.run(app.controller.logins.perform_login())

    output = buffer.getvalue()
    assert "Saved API key for anthropic@work" in output
    # Secret must never be echoed to output.
    assert "sk-ant-secret-999999" not in output
    assert read_api_key_profile("anthropic", "work") == "sk-ant-secret-999999"


def test_accounts_slash_command_dispatch_and_completions(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path / "no-cli"))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    app, _, buffer = _make_app("openai:gpt-5")

    # Empty list.
    app.handle("/accounts")
    assert "No configured multi-account profiles" in buffer.getvalue()

    save_api_key_profile("openai", "work", "sk-work-111111")
    save_api_key_profile("openai", "personal", "sk-pers-222222")

    # List.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/accounts list")
    out = buffer.getvalue()
    assert "openai:" in out and "1. work" in out and "2. personal" in out

    # Tab completions.
    assert set(_complete(app, "/accounts ")) >= {"list", "order", "rename", "remove"}
    assert "openai" in _complete(app, "/accounts order ")
    assert set(_complete(app, "/accounts order openai ")) == {"work", "personal"}
    assert "openai@work" in _complete(app, "/accounts remove ")
    assert "openai@" in _complete(app, "/login ope")

    # Reorder.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/accounts order openai personal work")
    assert "personal -> work" in buffer.getvalue()
    assert configured_profiles("openai") == ["personal", "work"]

    # Rename.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/accounts rename openai work backup")
    assert "Renamed account profile openai@work to openai@backup" in buffer.getvalue()
    assert configured_profiles("openai") == ["personal", "backup"]

    # Remove.
    buffer.truncate(0)
    buffer.seek(0)
    app.handle("/accounts remove openai@backup")
    assert "Removed account profile openai@backup" in buffer.getvalue()
    assert configured_profiles("openai") == ["personal"]


def test_accounts_dir_and_provider_dir_enforced_0700(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    acc_dir = tmp_path / "accounts"
    prov_dir = acc_dir / "anthropic"
    prov_dir.mkdir(parents=True)
    os.chmod(acc_dir, 0o755)
    os.chmod(prov_dir, 0o755)

    path = save_api_key_profile("anthropic", "work", "sk-ant-work-123456")
    assert stat.S_IMODE(acc_dir.stat().st_mode) == 0o700
    assert stat.S_IMODE(path.parent.stat().st_mode) == 0o700
    assert stat.S_IMODE(path.stat().st_mode) == 0o600


@pytest.mark.parametrize("bad_provider", ["..", "../escape", "../../etc", "/tmp/evil", "claude"])
def test_provider_path_traversal_rejected(tmp_path, monkeypatch, bad_provider):
    from pcode.accounts import stored_profiles

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    with pytest.raises(ValueError, match="does not support named account profiles"):
        profile_credentials_path(bad_provider, "work")
    with pytest.raises(ValueError, match="does not support named account profiles"):
        stored_profiles(bad_provider)
    with pytest.raises(ValueError, match="does not support named account profiles"):
        remove_profile(bad_provider, "work")
    with pytest.raises(ValueError, match="does not support named account profiles"):
        rename_profile(bad_provider, "work", "new")
    with pytest.raises(ValueError, match="does not support named account profiles"):
        reorder_profiles(bad_provider, ["work"])


def test_swift_login_profile_providers_match_python():
    import re
    from pathlib import Path

    from pcode.accounts import API_KEY_PROVIDERS

    swift = (
        Path(__file__).resolve().parents[1] / "app" / "macos" / "Sources" / "CommandCatalog.swift"
    ).read_text(encoding="utf-8")
    match = re.search(r"static let loginProfileProviders = \[(.*?)\]", swift, re.DOTALL)
    assert match is not None
    swift_providers = re.findall(r'"([^"]+)"', match.group(1))
    assert swift_providers == sorted({"openai-codex", *API_KEY_PROVIDERS})
