"""Google Cloud ADC reload, `/login google-cloud`, error messaging, and auto-continue."""

from __future__ import annotations

import asyncio
import os
import stat
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import FunctionModel

from pcode import controller as ctrl_mod
from pcode import google_cloud_login as gcl
from pcode.accounts import should_rotate_account
from pcode.auth import LoginError
from pcode.controller import SessionController, reauth_provider_for_error
from pcode.fallback_chains import should_failover_chain
from pcode.live import AgentRuntime, TextDelta, error_message
from pcode.models import login_sources
from pcode.ui import Activity


class RefreshError(Exception):
    """Stand-in for `google.auth.exceptions.RefreshError`."""


class FakeApiClient:
    def __init__(self, credentials: object | None = None) -> None:
        self._credentials = credentials


class FakeGoogleCloudProvider:
    name = "google-cloud"
    base_url = "https://us-central1-aiplatform.googleapis.com"

    def __init__(self, api_client: FakeApiClient) -> None:
        self.client = SimpleNamespace(_api_client=api_client, base_url=self.base_url)

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        return False

    def _refresh_http_client(self) -> None:
        pass

    def _configured_model_profile(self, model_name: str):
        return None


class FakeGoogleCloudModel:
    def __init__(self, credentials: object | None = None) -> None:
        self._api_client = FakeApiClient(credentials=credentials)
        self.provider = FakeGoogleCloudProvider(self._api_client)


@pytest.fixture(autouse=True)
def clean_env(monkeypatch, tmp_path):
    for name in gcl.REMOTE_VARIABLES:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.delenv("GOOGLE_APPLICATION_CREDENTIALS", raising=False)
    monkeypatch.setenv("CLOUDSDK_CONFIG", str(tmp_path / "gcloud"))


def _script(path: Path, body: str) -> Path:
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return path


def _write_adc(path: Path, payload: str, *, mtime_ns: int | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(payload)
    if mtime_ns is not None:
        os.utime(path, ns=(mtime_ns, mtime_ns))


# --- ADC path, stamp, and in-place reset ---


def test_adc_credentials_path_and_stamp(monkeypatch, tmp_path):
    default_adc = tmp_path / "gcloud" / "application_default_credentials.json"
    assert gcl.adc_credentials_path() == default_adc
    assert gcl.adc_file_stamp() is None

    _write_adc(default_adc, '{"type": "authorized_user"}', mtime_ns=1_000_000_000)
    stamp1 = gcl.adc_file_stamp()
    assert stamp1 is not None

    _write_adc(default_adc, '{"type": "authorized_user", "v": 2}', mtime_ns=2_000_000_000)
    stamp2 = gcl.adc_file_stamp()
    assert stamp2 is not None and stamp2 != stamp1

    explicit = tmp_path / "custom-adc.json"
    monkeypatch.setenv("GOOGLE_APPLICATION_CREDENTIALS", str(explicit))
    assert gcl.adc_credentials_path() == explicit
    assert gcl.adc_file_stamp() is None


def test_is_google_refresh_error_walks_causes_and_groups():
    direct = RefreshError("Reauthentication is needed")
    assert gcl.is_google_refresh_error(direct)

    try:
        try:
            raise direct
        except RefreshError as cause:
            raise RuntimeError("wrapped") from cause
    except RuntimeError as wrapped:
        assert gcl.is_google_refresh_error(wrapped)

    group = ExceptionGroup("batch", [ValueError("other"), direct])
    assert gcl.is_google_refresh_error(group)
    assert not gcl.is_google_refresh_error(RuntimeError("unrelated"))


def test_reset_google_cloud_credentials_clears_cache_and_checks_stamp(tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    model = FakeGoogleCloudModel(credentials=object())
    gcl.mark_google_cloud_adc_stamp(model)

    # Unchanged ADC on disk: clears cached credentials for future turns, no immediate retry.
    found, should_retry = gcl.reset_google_cloud_credentials(model)
    assert found is True
    assert should_retry is False
    assert model._api_client._credentials is None

    # After user reauthenticates on disk, stamp changed -> should_retry is True.
    model._api_client._credentials = object()
    _write_adc(adc, '{"v": 2}', mtime_ns=2_000_000_000)
    found, should_retry = gcl.reset_google_cloud_credentials(model)
    assert found is True
    assert should_retry is True
    assert model._api_client._credentials is None

    # Unstamped client with cached credentials retries once.
    unstamped = FakeGoogleCloudModel(credentials=object())
    found, should_retry = gcl.reset_google_cloud_credentials(unstamped)
    assert found is True
    assert should_retry is True
    assert unstamped._api_client._credentials is None


# --- Error classification and failover ---


def test_refresh_error_message_and_failover():
    err = RefreshError(
        "Reauthentication is needed. Please run `gcloud auth application-default login`."
    )
    msg = error_message(err)
    assert "Google Cloud credentials expired" in msg
    assert "/login google-cloud" in msg
    assert "gcloud auth application-default login" in msg
    assert should_rotate_account(err) is True
    assert should_failover_chain(err) is True
    assert "google-cloud" in login_sources()
    assert reauth_provider_for_error(err, "google-cloud:gemini-4-neon") == "google-cloud"


# --- `google_cloud_login` subprocess flow ---


def test_google_cloud_login_runs_gcloud_and_filters_output(tmp_path):
    gcloud = _script(
        tmp_path / "gcloud",
        'echo "$*" > "$(dirname "$0")/args"\n'
        'echo "\x1b[32mYour browser has been opened to visit:\x1b[0m"\n'
        'echo "https://accounts.google.com/o/oauth2/auth?example=1"\n'
        'echo "internal debug noise"\n'
        'echo "WARNING: Cannot add the quota project."\n'
        'echo "Credentials saved to file: [/tmp/adc.json]"\n',
    )
    notes: list[str] = []
    asyncio.run(gcl.google_cloud_login(notes.append, str(gcloud)))
    assert (tmp_path / "args").read_text().strip() == "auth application-default login"
    # Only the link survives: the rest is noise once the sign-in works.
    assert notes == [
        "If the browser didn't open, sign in at https://accounts.google.com/o/oauth2/auth?example=1",
        "WARNING: Cannot add the quota project.",
    ]


def test_google_cloud_login_failures_and_remote(monkeypatch, tmp_path):
    failing = _script(tmp_path / "gcloud", "exit 2\n")
    with pytest.raises(LoginError, match="exit 2"):
        asyncio.run(gcl.google_cloud_login(lambda _: None, str(failing)))

    monkeypatch.setenv("SSH_CONNECTION", "1 2 3 4")
    with pytest.raises(LoginError, match="remote session"):
        asyncio.run(gcl.google_cloud_login(lambda _: None, str(failing)))


def test_google_cloud_login_timeout_stops_child(tmp_path):
    slow = _script(tmp_path / "gcloud", "exec sleep 30\n")
    with pytest.raises(LoginError, match="timed out"):
        asyncio.run(gcl.google_cloud_login(lambda _: None, str(slow), timeout=0.4))


# --- AgentRuntime in-place reload & retry on RefreshError ---


def test_runtime_reloads_and_retries_once_when_adc_updated(tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    api_client = FakeApiClient(credentials=object())
    calls = 0

    async def fake_stream(messages, info):
        nonlocal calls
        calls += 1
        if calls == 1:
            # Simulate ADC updated on disk while client still holds stale in-memory creds.
            _write_adc(adc, '{"v": 2}', mtime_ns=2_000_000_000)
            raise RefreshError("Reauthentication is needed")
        assert api_client._credentials is None
        yield "recovered"

    class GoogleCloudFunctionModel(FunctionModel):
        @property
        def provider(self):
            return FakeGoogleCloudProvider(api_client)

    model = GoogleCloudFunctionModel(stream_function=fake_stream)
    gcl.mark_google_cloud_adc_stamp(model)
    runtime = AgentRuntime(Agent(model))
    notices: list[str] = []
    runtime.retry_notice = notices.append

    async def run():
        text = ""
        async for event in runtime.stream("hello"):
            if isinstance(event, TextDelta):
                text += event.text
        return text

    assert asyncio.run(run()) == "recovered"
    assert calls == 2
    assert any("reloading and retrying" in n for n in notices)


def test_runtime_clears_credentials_without_retrying_when_adc_unchanged(tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    api_client = FakeApiClient(credentials=object())
    calls = 0

    async def fake_stream(messages, info):
        nonlocal calls
        calls += 1
        raise RefreshError("Reauthentication is needed")
        yield ""  # pragma: no cover

    class GoogleCloudFunctionModel(FunctionModel):
        @property
        def provider(self):
            return FakeGoogleCloudProvider(api_client)

    model = GoogleCloudFunctionModel(stream_function=fake_stream)
    gcl.mark_google_cloud_adc_stamp(model)
    runtime = AgentRuntime(Agent(model))

    async def run():
        async for _ in runtime.stream("hello"):
            pass

    with pytest.raises(RefreshError):
        asyncio.run(run())
    # No wasted retry when disk ADC hasn't changed, yet cached credentials were purged.
    assert calls == 1
    assert api_client._credentials is None


# --- Controller: `/login google-cloud` auto-continue + background ADC watch ---


class _StubView:
    def __init__(self) -> None:
        self.notes: list[str] = []
        self.warnings: list[str] = []
        self.errors: list[str] = []

    def note(self, text: str) -> None:
        self.notes.append(text)

    def warning(self, text: str) -> None:
        self.warnings.append(text)

    def error(self, text: str, *, title: str = "Error") -> None:
        self.errors.append(text)

    def command_started(self, tag=None) -> None:
        pass

    def command_finished(self) -> None:
        pass

    def redraw(self) -> None:
        pass

    def session_changed(self) -> None:
        pass


class _StubRuntime:
    def __init__(self) -> None:
        self.agent = SimpleNamespace(model=FakeGoogleCloudModel(credentials=object()))

    def resend_prompt(self) -> str:
        return "previous prompt"


def _make_controller(tmp_path) -> tuple[SessionController, _StubView]:
    view = _StubView()
    controller = SessionController(view, Activity(), _StubRuntime())
    controller.workspace = tmp_path
    controller.session_model.start_on("google-cloud:gemini-4-neon")
    return controller, view


def test_login_google_cloud_auto_continues_failed_auth_turn(monkeypatch, tmp_path):
    controller, view = _make_controller(tmp_path)
    controller.activity.turn_outcome = "failed"
    controller.activity.failed_auth_provider = "google-cloud"

    async def fake_login(notify, executable=None, *, timeout=300.0):
        notify("Credentials saved to file: [adc.json]")

    async def fake_refresh(**kwargs):
        pass

    monkeypatch.setattr(gcl, "google_cloud_login", fake_login)
    monkeypatch.setattr(controller.session_model, "refresh_async", fake_refresh)

    async def run():
        controller.login_requested = "google-cloud"
        await controller.perform_login()

    asyncio.run(run())
    assert controller.activity.failed_auth_provider == ""
    # One line says what happened; the retried turn marks itself.
    assert view.notes[-1] == "Signed in to Google Cloud (credentials stay with gcloud)."
    assert controller.activity.queued_modes == ["continue"]
    assert controller.activity.queued_prompts == ["previous prompt"]


def test_login_failure_does_not_auto_continue(monkeypatch, tmp_path):
    controller, view = _make_controller(tmp_path)
    controller.activity.turn_outcome = "failed"
    controller.activity.failed_auth_provider = "google-cloud"

    async def fake_login(notify, executable=None, *, timeout=300.0):
        raise LoginError("Google Cloud sign-in did not complete")

    monkeypatch.setattr(gcl, "google_cloud_login", fake_login)

    async def run():
        controller.login_requested = "google-cloud"
        await controller.perform_login()

    asyncio.run(run())
    assert controller.activity.failed_auth_provider == "google-cloud"
    assert controller.activity.queued_modes == []
    assert any("did not complete" in e for e in view.errors)


def test_auth_watcher_auto_continues_when_adc_file_updates(monkeypatch, tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_POLL_SECONDS", 0.02)
    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_SETTLE_SECONDS", 0.0)
    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_MAX_SECONDS", 5.0)

    controller, view = _make_controller(tmp_path)
    controller.activity.turn_outcome = "failed"
    controller.activity.failed_auth_provider = "google-cloud"

    async def fake_refresh(**kwargs):
        pass

    monkeypatch.setattr(controller.session_model, "refresh_async", fake_refresh)

    async def run():
        controller._start_auth_watch("google-cloud")
        assert controller._auth_watch_task is not None
        await asyncio.sleep(0.05)
        assert controller.activity.queued_modes == []
        _write_adc(adc, '{"v": 2}', mtime_ns=2_000_000_000)
        await asyncio.wait_for(controller._auth_watch_task, timeout=2.0)

    asyncio.run(run())
    assert controller.activity.failed_auth_provider == ""
    assert controller.activity.queued_modes == ["continue"]
    assert any("Google Cloud credentials refreshed" in n for n in view.notes)


def test_dismiss_auth_retry_cancels_watcher(monkeypatch, tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_POLL_SECONDS", 0.02)
    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_SETTLE_SECONDS", 0.0)

    controller, _ = _make_controller(tmp_path)
    controller.activity.turn_outcome = "failed"
    controller.activity.failed_auth_provider = "google-cloud"

    async def run():
        controller._start_auth_watch("google-cloud")
        task = controller._auth_watch_task
        assert task is not None
        controller.dismiss_auth_retry()
        _write_adc(adc, '{"v": 2}', mtime_ns=2_000_000_000)
        with pytest.raises(asyncio.CancelledError):
            await task

    asyncio.run(run())
    assert controller.activity.queued_modes == []


def test_auth_provider_matching_rejects_unrelated_providers():
    assert SessionController._auth_provider_matches("google-cloud", "google-cloud") is True
    assert SessionController._auth_provider_matches("google-cloud", "claude") is False
    assert SessionController._auth_provider_matches("google-cloud", "openai-codex") is False
    assert SessionController._auth_provider_matches("openai-codex@work", "openai-codex") is False
    assert (
        SessionController._auth_provider_matches("openai-codex@work", "openai-codex@work") is True
    )
    assert SessionController._auth_provider_matches("openai-codex", "openai-codex@work") is True


def test_reauth_provider_preserves_codex_profile_on_401():
    class AuthenticationError(Exception):
        status_code = 401

    assert (
        reauth_provider_for_error(AuthenticationError("bad token"), "openai-codex@work:gpt-5")
        == "openai-codex@work"
    )
    assert (
        reauth_provider_for_error(AuthenticationError("bad token"), "claude:claude-sonnet-4-6")
        == "claude"
    )


def test_google_cloud_login_rejects_explicit_adc_override(monkeypatch, tmp_path):
    other = tmp_path / "service-account.json"
    other.write_text('{"type": "service_account"}')
    monkeypatch.setenv("GOOGLE_APPLICATION_CREDENTIALS", str(other))
    with pytest.raises(LoginError, match="GOOGLE_APPLICATION_CREDENTIALS"):
        asyncio.run(gcl.google_cloud_login(lambda _: None, "/usr/bin/true"))


def test_manual_login_command_quotes_config_dir(monkeypatch, tmp_path):
    spaced = tmp_path / "my gcloud dir"
    monkeypatch.setenv("CLOUDSDK_CONFIG", str(spaced))
    cmd = gcl.manual_login_command()
    assert f"CLOUDSDK_CONFIG='{spaced}'" in cmd


def test_runtime_clears_credentials_even_after_emitted_output(tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)

    api_client = FakeApiClient(credentials=object())
    calls = 0

    async def fake_stream(messages, info):
        nonlocal calls
        calls += 1
        yield "partial output"
        _write_adc(adc, '{"v": 2}', mtime_ns=2_000_000_000)
        raise RefreshError("Reauthentication is needed")

    class GoogleCloudFunctionModel(FunctionModel):
        @property
        def provider(self):
            return FakeGoogleCloudProvider(api_client)

    model = GoogleCloudFunctionModel(stream_function=fake_stream)
    gcl.mark_google_cloud_adc_stamp(model)
    runtime = AgentRuntime(Agent(model))

    async def run():
        async for _ in runtime.stream("hello"):
            pass

    with pytest.raises(RefreshError):
        asyncio.run(run())
    # Never replays after emitting output, yet still purges cached credentials for `/continue`.
    assert calls == 1
    assert api_client._credentials is None


def test_failed_login_restarts_google_cloud_auth_watcher(monkeypatch, tmp_path):
    adc = gcl.adc_credentials_path()
    _write_adc(adc, '{"v": 1}', mtime_ns=1_000_000_000)
    monkeypatch.setattr(ctrl_mod, "AUTH_WATCH_POLL_SECONDS", 10.0)

    controller, _ = _make_controller(tmp_path)
    controller.activity.turn_outcome = "failed"
    controller.activity.failed_auth_provider = "google-cloud"

    async def failing_login(notify, executable=None, *, timeout=300.0):
        raise LoginError("failed")

    monkeypatch.setattr(gcl, "google_cloud_login", failing_login)

    async def run():
        controller._start_auth_watch("google-cloud")
        first_watcher = controller._auth_watch_task
        assert first_watcher is not None
        controller.login_requested = "google-cloud"
        await controller.perform_login()
        assert controller._auth_watch_task is not None
        assert controller._auth_watch_task is not first_watcher
        controller._cancel_auth_watch()

    asyncio.run(run())


def test_host_intent_dismiss_auth_retry_registered():
    assert "dismiss_auth_retry" in ctrl_mod.INTENTS
    assert "failed_auth_provider" in ctrl_mod.SESSION_FIELDS


def test_reset_and_mark_ignore_magic_mocks():
    from unittest.mock import MagicMock

    mock_agent = MagicMock()
    gcl.mark_google_cloud_adc_stamp(mock_agent.model)
    assert gcl.reset_google_cloud_credentials(mock_agent.model) == (False, False)
