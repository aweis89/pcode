"""The provider catalogue and key saving behind Pcode.app's Providers page."""

from __future__ import annotations

import io
import json

import httpx2
import pytest

from pcode import profile_secrets, profiles, provider_setup
from pcode.models import ENV_PROVIDERS
from pcode.preferences import load_preferences, save_preferences
from pcode.profiles import DEFAULT_PROFILE_ID, ResolvedProfile, run_profile_auth_cli

DEFAULT = ResolvedProfile(profile=profiles.default_profile(), source="default")


@pytest.fixture(autouse=True)
def isolated(monkeypatch):
    """No subscription CLIs, no network, and no provider variables from the real shell."""
    for groups in ENV_PROVIDERS.values():
        for name in (name for group in groups for name in group):
            monkeypatch.delenv(name, raising=False)
    for name in ("ANTHROPIC_API_KEY", "OPENAI_BASE_URL"):
        monkeypatch.delenv(name, raising=False)
    # `run_profile_auth_cli` writes to os.environ; this copy is dropped with the test.
    monkeypatch.setattr("os.environ", profiles.os.environ.copy())
    signed_out = {"signed_in": False, "detail": "Not signed in", "can_sign_out": False}
    monkeypatch.setattr(profiles, "_claude_status", lambda: dict(signed_out))
    monkeypatch.setattr(profiles, "_codex_status", lambda _default: dict(signed_out))
    monkeypatch.setattr(profiles, "_antigravity_status", lambda _default: dict(signed_out))
    monkeypatch.setattr(provider_setup, "_grok_status", lambda: dict(signed_out))


@pytest.fixture
def reply(monkeypatch):
    """Answer key checks with a canned response, recording each request."""
    calls = []

    def answer(status: int, text: str = "{}"):
        def get(url, *, headers, timeout):
            calls.append((url, headers))
            return httpx2.Response(status, text=text)

        monkeypatch.setattr(httpx2, "get", get)
        return calls

    return answer


def cli(monkeypatch, *args: str, values: object = None) -> int:
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(values)))
    return run_profile_auth_cli([*args])


def listed(monkeypatch, capsys) -> dict:
    capsys.readouterr()
    assert cli(monkeypatch, "providers") == 0
    payload = json.loads(capsys.readouterr().out)
    payload["by_id"] = {row["id"]: row for row in payload["providers"]}
    return payload


def test_catalogue_covers_every_provider_once_with_subscriptions_first():
    names = provider_setup.ordered_providers()
    assert len(names) == len(set(names))
    assert set(names) == {*provider_setup.SUBSCRIPTIONS, "anthropic", *ENV_PROVIDERS}
    assert tuple(names[:4]) == provider_setup.SUBSCRIPTIONS
    for name in names:
        assert provider_setup.kind(name) == "subscription" or provider_setup.fields(name)


def test_connecting_checks_saves_and_picks_a_first_model(monkeypatch, capsys, reply):
    calls = reply(200)
    assert listed(monkeypatch, capsys)["default_model"] is None
    code = cli(monkeypatch, "provider-connect", "openai", values={"OPENAI_API_KEY": " sk-1\n"})
    out = capsys.readouterr().out
    assert code == 0
    assert json.loads(out)["verified"] is True
    assert "sk-1" not in out
    assert calls == [("https://api.openai.com/v1/models", {"Authorization": "Bearer sk-1"})]
    saved = profile_secrets.load(DEFAULT_PROFILE_ID)["OPENAI_API_KEY"]
    assert saved == profile_secrets.Variable("sk-1", shell=False)

    payload = listed(monkeypatch, capsys)
    assert payload["default_model"].startswith("openai:gpt-")
    assert payload["by_id"]["openai"]["connected"]
    assert payload["by_id"]["openai"]["can_disconnect"]
    assert payload["by_id"]["openai"]["fields"][0]["source"] == "profile"
    assert "sk-1" not in json.dumps(payload)

    assert cli(monkeypatch, "provider-disconnect", "openai") == 0
    assert not listed(monkeypatch, capsys)["by_id"]["openai"]["connected"]


@pytest.mark.parametrize(
    ("provider", "name", "status", "text"),
    [
        ("anthropic", "ANTHROPIC_API_KEY", 401, "{}"),
        ("google", "GOOGLE_API_KEY", 400, "API key not valid. Please pass a valid API key."),
    ],
)
def test_a_rejected_key_is_not_saved(monkeypatch, capsys, reply, provider, name, status, text):
    reply(status, text)
    assert cli(monkeypatch, "provider-connect", provider, values={name: "bad"}) == 1
    assert "rejected this key" in capsys.readouterr().err
    assert profile_secrets.load(DEFAULT_PROFILE_ID) == {}
    assert load_preferences().get("model") is None


@pytest.mark.parametrize("status", [403, 500])
def test_an_unclear_answer_saves_the_key_as_unverified(monkeypatch, capsys, reply, status):
    reply(status)
    assert cli(monkeypatch, "provider-connect", "openai", values={"OPENAI_API_KEY": "sk"}) == 0
    assert json.loads(capsys.readouterr().out)["verified"] is None


def test_offline_and_custom_base_url_skip_the_check(monkeypatch):
    def offline(*_args, **_kwargs):
        raise httpx2.ConnectError("offline")

    monkeypatch.setattr(httpx2, "get", offline)
    assert provider_setup.check_key("openai", "sk") is None
    monkeypatch.setattr(httpx2, "get", lambda *a, **k: pytest.fail("sent the key elsewhere"))
    monkeypatch.setenv("OPENAI_BASE_URL", "https://proxy.example")
    assert provider_setup.check_key("openai", "sk") is None
    monkeypatch.setenv("GOOGLE_GEMINI_BASE_URL", "https://proxy.example")
    assert provider_setup.check_key("google", "sk") is None


def test_a_data_residency_key_is_not_called_bad(reply):
    reply(401, '{"error": {"code": "incorrect_hostname"}}')
    assert provider_setup.check_key("openai", "sk") is None


def test_shared_aws_settings_are_left_alone(monkeypatch, capsys):
    for name in ("AWS_PROFILE", "AWS_REGION", "AWS_BEARER_TOKEN_BEDROCK"):
        profile_secrets.set_variable(DEFAULT_PROFILE_ID, name, "x")
    assert cli(monkeypatch, "provider-disconnect", "bedrock") == 0
    assert set(profile_secrets.load(DEFAULT_PROFILE_ID)) == {"AWS_PROFILE", "AWS_REGION"}
    row = listed(monkeypatch, capsys)["by_id"]["bedrock"]
    assert row["connected"] and not row["can_disconnect"]
    assert row["starter_model"] is None


@pytest.mark.parametrize("provider", ["anthropic", "openai-codex"])
def test_a_named_account_is_connected_and_named_by_its_first_model(monkeypatch, capsys, provider):
    named = {provider: ["work"]}
    monkeypatch.setattr(provider_setup, "_named_accounts", lambda name: named.get(name, []))
    row = listed(monkeypatch, capsys)["by_id"][provider]
    assert row["connected"]
    assert row["starter_model"].startswith(f"{provider}@work:")


def test_bad_input_is_refused(monkeypatch, capsys):
    cases = [
        ("azure", {"AZURE_OPENAI_API_KEY": "k"}, "Server URL is required"),
        ("ollama", {"OLLAMA_BASE_URL": "localhost"}, "must start with http"),
        ("openai", {"OPENAI_API_KEY": "a b"}, "can't contain spaces"),
        ("openai", {"PATH": "x"}, "does not use PATH"),
        ("openai", ["x"], "Expected a JSON object"),
    ]
    for provider, values, message in cases:
        assert cli(monkeypatch, "provider-connect", provider, values=values) == 1
        assert message in capsys.readouterr().err
    assert profile_secrets.load(DEFAULT_PROFILE_ID) == {}


def test_the_shell_environment_wins_and_is_not_ours_to_remove(monkeypatch, capsys):
    profiles.os.environ["GEMINI_API_KEY"] = "shell"
    row = listed(monkeypatch, capsys)["by_id"]["google"]
    assert row["connected"] and not row["can_disconnect"]
    assert row["fields"][0]["source"] == "environment"
    assert cli(monkeypatch, "provider-connect", "google", values={"GOOGLE_API_KEY": "k"}) == 1
    assert "GEMINI_API_KEY is already set" in capsys.readouterr().err


def test_first_model_never_replaces_a_saved_choice(monkeypatch):
    save_preferences(model="claude:claude-opus-5-5")
    assert provider_setup.ensure_default_model(DEFAULT, "openai") == "claude:claude-opus-5-5"
    assert load_preferences()["model"] == "claude:claude-opus-5-5"


def test_a_provider_without_a_catalogue_leaves_the_model_to_the_user(monkeypatch, capsys):
    assert provider_setup.ensure_default_model(DEFAULT, "openrouter") is None
    assert cli(monkeypatch, "provider-default", "openrouter") == 1
    assert "provider:model" in capsys.readouterr().err
    assert cli(monkeypatch, "provider-default", "team:duo") == 1
    save_preferences(auto_model="on")
    assert cli(monkeypatch, "provider-default", "openrouter:z-ai/glm-5.3") == 0
    assert load_preferences()["model"] == "openrouter:z-ai/glm-5.3"
    assert load_preferences()["auto_model"] == "off"


def test_google_cloud_needs_a_project_and_a_sign_in(monkeypatch, capsys):
    monkeypatch.setattr("pcode.google_cloud_login.adc_file_stamp", lambda: None)
    monkeypatch.setattr("shutil.which", lambda _name: "/usr/bin/gcloud")
    assert not listed(monkeypatch, capsys)["by_id"]["google-cloud"]["sign_in"]
    values = {"GOOGLE_CLOUD_PROJECT": "demo"}
    assert cli(monkeypatch, "provider-connect", "google-cloud", values=values) == 0
    assert load_preferences().get("model") is None, "not usable until the sign-in"
    row = listed(monkeypatch, capsys)["by_id"]["google-cloud"]
    assert row["sign_in"] and not row["connected"]
    monkeypatch.setattr("pcode.google_cloud_login.adc_file_stamp", lambda: (1, 1))
    assert listed(monkeypatch, capsys)["by_id"]["google-cloud"]["connected"]


def test_unknown_providers_and_usage(monkeypatch, capsys):
    assert cli(monkeypatch, "provider-connect", "claude", values={}) == 2
    assert cli(monkeypatch, "provider-connect", "nope", values={}) == 2


def test_signing_in_sets_the_first_model(monkeypatch):
    async def login(_provider, _is_default):
        return 0

    monkeypatch.setattr(profiles, "_run_profile_login", login)
    signed_in = {"signed_in": True, "detail": "Signed in", "can_sign_out": True}
    monkeypatch.setattr(profiles, "_codex_status", lambda _default: signed_in)
    assert run_profile_auth_cli(["login", "openai-codex"]) == 0
    assert load_preferences()["model"].startswith("openai-codex:")
