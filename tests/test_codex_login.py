import asyncio
from io import StringIO
from types import SimpleNamespace

import pytest
from rich.console import Console
from turns import begin_turn

from pcode import codex_login
from pcode.auth import LoginError
from pcode.queue_holds import HoldKind


def make_app(model: str):
    from pcode.app import PreviewApp

    runtime = SimpleNamespace(agent=SimpleNamespace(model="original"), history=["existing"])
    buffer = StringIO()
    app = PreviewApp(model=model, runtime=runtime, console=Console(file=buffer))
    return app, runtime, buffer


def test_login_command_rebuilds_a_codex_conversation_model(monkeypatch):
    app, runtime, buffer = make_app("openai-codex:test-model")
    calls = []

    async def fake_login(**kwargs):
        kwargs["notify"]("https://auth.openai.com/oauth/authorize?state=synthetic")
        calls.append("login")

    monkeypatch.setattr(codex_login, "login", fake_login)
    monkeypatch.setattr("pcode.agent.codex_model", lambda model: f"rebuilt {model}")
    app.handle("/login openai-codex")
    assert app.controller.logins.requested == "openai-codex"
    asyncio.run(app.controller.logins.perform_login())

    assert app.controller.logins.requested is None
    assert calls == ["login"]
    assert runtime.agent.model == "rebuilt openai-codex:test-model"
    assert runtime.history == ["existing"]
    output = buffer.getvalue()
    assert "auth.openai.com" in output and "Signed in with ChatGPT" in output


def test_login_keeps_a_non_codex_conversation_model(monkeypatch):
    app, runtime, _ = make_app("anthropic:test-model")

    async def fake_login(**kwargs):
        pass

    monkeypatch.setattr(codex_login, "login", fake_login)
    app.handle("/login openai-codex")
    asyncio.run(app.controller.logins.perform_login())
    assert runtime.agent.model == "original"


def test_failed_login_reports_without_touching_the_model(monkeypatch):
    app, runtime, buffer = make_app("openai-codex:test-model")

    async def fail(**kwargs):
        raise LoginError("The `codex` command was not found.")

    monkeypatch.setattr(codex_login, "login", fail)
    app.handle("/login openai-codex")
    asyncio.run(app.controller.logins.perform_login())
    assert runtime.agent.model == "original"
    assert "`codex` command was not found" in buffer.getvalue()


def test_ctrl_c_cancels_a_waiting_login_and_frees_the_session(monkeypatch):
    app, runtime, buffer = make_app("openai-codex:test-model")
    started = asyncio.Event()

    async def wait_for_browser(**kwargs):
        started.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(codex_login, "login", wait_for_browser)
    app.handle("/login openai-codex")
    controller = app.controller

    async def scenario():
        login = asyncio.create_task(controller.logins.perform_login())
        await started.wait()
        # Busy is what sends Ctrl+C to cancel rather than to the draft.
        assert controller.activity.busy
        controller.cancel()
        await login  # The cancelled sign-in must not take the command loop with it.

    asyncio.run(scenario())
    assert controller.logins.task is None
    assert not controller.activity.busy
    assert runtime.agent.model == "original"
    assert "ChatGPT sign-in cancelled." in buffer.getvalue()


def test_ctrl_c_before_the_login_starts_does_not_rerun_it_later(monkeypatch):
    app, _, _ = make_app("openai-codex:test-model")
    calls = []

    async def fake_login(**kwargs):
        calls.append("login")

    monkeypatch.setattr(codex_login, "login", fake_login)
    app.handle("/login openai-codex")
    controller = app.controller

    async def scenario():
        asyncio.get_running_loop().call_soon(controller.cancel)
        await controller.logins.perform_login()

    asyncio.run(scenario())
    assert calls == []
    assert controller.logins.requested is None


def browser_wait(monkeypatch):
    """A Codex sign-in that waits on the browser until `finish` is set."""
    started, finish = asyncio.Event(), asyncio.Event()

    async def wait_for_browser(**kwargs):
        started.set()
        await finish.wait()

    monkeypatch.setattr(codex_login, "login", wait_for_browser)
    monkeypatch.setattr("pcode.agent.codex_model", lambda model: f"rebuilt {model}")
    return started, finish


def test_login_during_a_turn_waits_beside_it_and_switches_the_model(monkeypatch):
    app, runtime, buffer = make_app("openai-codex:test-model")
    started, finish = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        controller.activity.busy = True
        # Through dispatch, as typed: no longer refused while working, and
        # back to the command loop while the browser still waits.
        await asyncio.wait_for(controller.dispatch("/login openai-codex", idle=False), 1)
        await started.wait()
        assert controller.logins.task is not None and not turn.done()
        assert "unavailable while working" not in buffer.getvalue()
        login = controller.logins.task
        finish.set()
        await asyncio.wait_for(login, 1)
        await asyncio.sleep(0)  # Its done callback settles it.
        assert controller.logins.task is None and not turn.done()
        turn.cancel()
        await asyncio.gather(turn, return_exceptions=True)

    asyncio.run(scenario())
    assert runtime.agent.model == "rebuilt openai-codex:test-model"
    assert "Ctrl+C cancels once nothing else runs" in buffer.getvalue()
    assert "Signed in with ChatGPT" in buffer.getvalue()


def test_ctrl_c_stops_the_turn_before_a_login_waiting_beside_it(monkeypatch):
    app, runtime, buffer = make_app("openai-codex:test-model")
    started, _ = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await started.wait()
        login = controller.logins.task
        controller.cancel()
        await asyncio.gather(turn, return_exceptions=True)
        assert turn.cancelled() and not login.done()
        controller.turns.settle()
        controller.refresh_busy()
        # The sign-in still holds the session busy, so the next Ctrl+C reaches it.
        assert controller.activity.busy
        controller.cancel()
        await asyncio.gather(login, return_exceptions=True)
        await asyncio.sleep(0)

    asyncio.run(scenario())
    assert controller.logins.task is None
    assert not controller.activity.busy
    assert runtime.agent.model == "original"
    assert "ChatGPT sign-in cancelled." in buffer.getvalue()


def test_queued_prompts_do_not_wait_on_the_browser(monkeypatch):
    app, _, _ = make_app("openai-codex:test-model")
    started, finish = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        controller.queue.put("next", "queue")
        assert controller.activity.queued_prompts and not controller.working()
        app.handle("/login openai-codex")
        await asyncio.wait_for(controller.logins.perform_login(), 1)
        await started.wait()
        login = controller.logins.task
        finish.set()
        await asyncio.wait_for(login, 1)

    asyncio.run(scenario())


def test_ending_the_session_stops_a_login_waiting_beside_a_turn(monkeypatch):
    app, _, _ = make_app("openai-codex:test-model")
    started, _ = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await started.wait()
        login = controller.logins.task
        controller.cancel_all()
        await asyncio.wait_for(asyncio.gather(turn, login, return_exceptions=True), 1)
        assert turn.cancelled() and login.done()

    asyncio.run(scenario())


def test_a_login_left_waiting_after_its_turn_names_itself_in_refusals(monkeypatch):
    app, _, buffer = make_app("openai-codex:test-model")
    started, finish = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await started.wait()
        turn.cancel()
        await asyncio.gather(turn, return_exceptions=True)
        controller.turns.settle()
        controller.turn_ended(False)
        assert controller.activity.busy
        await controller.dispatch("/logout", idle=False)
        login = controller.logins.task
        finish.set()
        await asyncio.wait_for(login, 1)

    asyncio.run(scenario())
    assert "/logout is unavailable while a sign-in waits in the browser" in buffer.getvalue()


def test_a_second_login_is_refused_while_one_waits(monkeypatch):
    app, _, buffer = make_app("openai-codex:test-model")
    started, finish = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await started.wait()
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        assert controller.logins.requested is None
        login = controller.logins.task
        finish.set()
        turn.cancel()
        await asyncio.wait_for(asyncio.gather(turn, login, return_exceptions=True), 1)

    asyncio.run(scenario())
    assert "A sign-in is already waiting in the browser" in buffer.getvalue()


def test_switching_login_provider_cancels_the_waiting_login_beside_a_turn(monkeypatch):
    from pcode.claude_sdk import login as claude_login_mod

    app, _, buffer = make_app("openai-codex:test-model")
    codex_started, _ = browser_wait(monkeypatch)
    claude_started, claude_finish = asyncio.Event(), asyncio.Event()

    async def fake_claude_login(notify, executable, **kwargs):
        claude_started.set()
        await claude_finish.wait()
        return {"loggedIn": True, "subscriptionType": "max"}

    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "/fake/claude")
    monkeypatch.setattr(claude_login_mod, "claude_login", fake_claude_login)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await codex_started.wait()
        first = controller.logins.task
        assert first is not None

        # Switching to another provider cancels the waiting Codex login and starts Claude.
        app.handle("/login claude")
        await controller.logins.perform_login()
        await claude_started.wait()
        assert first.cancelled()
        second = controller.logins.task
        assert second is not None and second is not first
        claude_finish.set()
        await asyncio.wait_for(second, 1)
        await asyncio.sleep(0)
        assert controller.logins.task is None
        turn.cancel()
        await asyncio.gather(turn, return_exceptions=True)

    asyncio.run(scenario())
    output = buffer.getvalue()
    assert "A sign-in is already waiting in the browser" not in output
    assert "ChatGPT sign-in cancelled." in output
    assert "Signed in to Claude Code" in output


def test_switching_login_provider_unblocks_foreground_login_via_command_queue(monkeypatch):
    from pcode.claude_sdk import login as claude_login_mod

    app, _, buffer = make_app("openai-codex:test-model")
    codex_started, _ = browser_wait(monkeypatch)
    claude_calls = []

    async def fake_claude_login(notify, executable, **kwargs):
        claude_calls.append("claude")
        return {"loggedIn": True, "subscriptionType": "pro"}

    async def noop_after_command(tag=None):
        pass

    monkeypatch.setattr(app, "after_command", noop_after_command)
    monkeypatch.setattr("pcode.models.claude_sdk_installed", lambda: True)
    monkeypatch.setattr("pcode.claude_sdk.cli_path", lambda: "/fake/claude")
    monkeypatch.setattr(claude_login_mod, "claude_login", fake_claude_login)
    controller = app.controller
    controller.open_queue()

    async def scenario():
        loop = asyncio.create_task(controller.consume_commands())
        try:
            controller.command("/login openai-codex")
            await asyncio.wait_for(codex_started.wait(), 1)
            first = controller.logins.task
            assert first is not None and not first.done()

            # A typo does not cancel the waiting sign-in.
            assert not controller.logins._replaced_by("/login bogus")

            # Switching to another provider cancels the blocking Codex sign-in and runs Claude.
            controller.command("/login claude")
            await asyncio.wait_for(controller.holds.until_free(HoldKind.COMMAND), 1)
            assert first.cancelled()
            assert controller.logins.task is None
        finally:
            controller.running = False
            loop.cancel()
            await asyncio.gather(loop, return_exceptions=True)

    asyncio.run(scenario())
    assert claude_calls == ["claude"]
    output = buffer.getvalue()
    assert "A sign-in is already waiting in the browser" not in output
    assert "ChatGPT sign-in cancelled." in output
    assert "Signed in to Claude Code" in output


def test_switching_model_provider_unblocks_foreground_login(monkeypatch):
    app, _, _ = make_app("openai-codex:test-model")
    codex_started, _ = browser_wait(monkeypatch)
    switched_to = []

    async def noop_after_command(tag=None):
        pass

    async def fake_switch_model(target: str, *, save: bool) -> None:
        switched_to.append(target)

    monkeypatch.setattr(app, "after_command", noop_after_command)
    monkeypatch.setattr(app.controller.session_model, "switch", fake_switch_model)
    controller = app.controller
    controller.open_queue()

    async def scenario():
        loop = asyncio.create_task(controller.consume_commands())
        try:
            controller.command("/login openai-codex")
            await asyncio.wait_for(codex_started.wait(), 1)
            first = controller.logins.task
            assert first is not None and not first.done()
            # Same-provider model switch does not cancel the waiting Codex sign-in.
            assert not controller.logins._replaced_by("/model openai-codex:other-model")
            assert not controller.logins._replaced_by("/model --save")
            assert controller.logins._replaced_by("/model claude:claude-opus-5-5 --save")
            # Switching to a named profile on the same provider unblocks a default login.
            assert controller.logins._replaced_by("/model openai-codex@work:gpt-5")
            # Different-provider model switch cancels the blocking sign-in and runs `/model`.
            controller.command("/model claude:claude-opus-5-5")
            await asyncio.wait_for(controller.holds.until_free(HoldKind.COMMAND), 1)
            assert first.cancelled()
            assert controller.logins.task is None
        finally:
            controller.running = False
            loop.cancel()
            await asyncio.gather(loop, return_exceptions=True)

    asyncio.run(scenario())
    assert switched_to == ["claude:claude-opus-5-5"]


def test_blocking_browser_login_is_not_cancelled_when_queued_prompt_blocks_secret_login(
    monkeypatch,
):
    app, _, _ = make_app("openai-codex:test-model")
    codex_started, _ = browser_wait(monkeypatch)

    async def noop_after_command(tag=None):
        pass

    monkeypatch.setattr(app, "after_command", noop_after_command)
    controller = app.controller
    controller.open_queue()

    async def scenario():
        loop = asyncio.create_task(controller.consume_commands())
        try:
            controller.command("/login openai-codex")
            await asyncio.wait_for(codex_started.wait(), 1)
            first = controller.logins.task
            assert first is not None and not first.done()
            controller.queue.put("follow-up", "queue")
            assert not controller.logins._replaced_by("/login antigravity")
            assert not controller.logins._replaced_by("/login anthropic@work")
            # Browser-only provider switch still unblocks even with a queued prompt.
            assert controller.logins._replaced_by("/login claude")
            controller.cancel()
            await asyncio.wait_for(controller.holds.until_free(HoldKind.COMMAND), 1)
        finally:
            controller.running = False
            loop.cancel()
            await asyncio.gather(loop, return_exceptions=True)

    asyncio.run(scenario())


def test_switching_to_secret_prompt_beside_a_turn_preserves_waiting_browser_login(monkeypatch):
    app, _, buffer = make_app("openai-codex:test-model")
    codex_started, codex_finish = browser_wait(monkeypatch)
    controller = app.controller

    async def scenario():
        turn = begin_turn(controller)
        app.handle("/login openai-codex")
        await controller.logins.perform_login()
        await codex_started.wait()
        first = controller.logins.task

        app.handle("/login antigravity")
        await controller.logins.perform_login()
        assert controller.logins.task is first and not first.done()

        codex_finish.set()
        turn.cancel()
        await asyncio.wait_for(asyncio.gather(turn, first, return_exceptions=True), 1)

    asyncio.run(scenario())
    assert "it opens an interactive entry prompt" in buffer.getvalue()


def test_unknown_login_source_shows_usage():
    app, _, buffer = make_app("openai-codex:test-model")
    app.handle("/login gemini")
    assert app.controller.logins.requested is None
    assert "Usage: /login [claude|openai-codex|antigravity|grok|google-cloud]" in buffer.getvalue()


def test_logout_preserves_cli_store(tmp_path, monkeypatch):
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *_: True)
    cli = tmp_path / "cli" / "auth.json"
    cli.parent.mkdir()
    cli.write_text("synthetic-cli")
    monkeypatch.setenv("CODEX_HOME", str(cli.parent))
    codex_login.write_credentials(codex_login.credentials_path(), tokens())
    app, _, buffer = make_app("openai-codex:test-model")
    app.handle("/logout openai-codex")
    asyncio.run(app.controller.logins.perform_logout())
    assert not codex_login.have_credentials()
    assert cli.read_text() == "synthetic-cli"
    assert "Removed stored ChatGPT login" in buffer.getvalue()


def test_bare_logout_removes_the_codex_login(monkeypatch):
    codex_login.write_credentials(codex_login.credentials_path(), tokens())
    app, _, buffer = make_app("openai-codex:test-model")
    app.handle("/logout")
    assert app.controller.logins.logout_requested == "openai-codex"
    assert "anthropic" not in app.controller.registry.find("/logout").arguments
    app.controller.logins.logout_requested = None
    app.handle("/logout gemini")
    assert "Usage: /logout [openai-codex]" in buffer.getvalue()


def tokens(**changes):
    from dataclasses import replace

    return replace(
        codex_login.Credentials(
            client_id="issued",
            subject="subject",
            access_token="access",
            refresh_token="refresh",
            id_token="identity",
            scopes=["chatgpt.tokens.use.direct"],
            expires_at=9999999999,
        ),
        **changes,
    )


def test_store_roundtrip_and_permissions(tmp_path):
    path = tmp_path / "private" / "credentials.json"
    codex_login.write_credentials(path, tokens())
    assert codex_login.read_credentials(path) == tokens()
    assert path.stat().st_mode & 0o777 == 0o600
    assert "access" not in repr(tokens())


@pytest.mark.parametrize("contents", ["invalid", "{}", '{"openai-codex": {"type": "oauth"}}'])
def test_invalid_store_fails_closed(tmp_path, contents):
    path = tmp_path / "bad.json"
    path.write_text(contents)
    with pytest.raises(LoginError, match="/login"):
        asyncio.run(codex_login.access_token(path))


def test_config_directory_precedence(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "xdg"))
    assert codex_login.credentials_path() == tmp_path / "xdg/pcode/chatgpt-credentials.json"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "override"))
    assert codex_login.credentials_path().parent == tmp_path / "override"


def test_no_cli_or_legacy_fallback(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path))
    for name in ("auth.json", "codex-credentials.json"):
        codex_login.write_credentials(tmp_path / name, tokens())
    assert not codex_login.have_credentials()
    with pytest.raises(LoginError, match="/login"):
        asyncio.run(codex_login.access_token())


@pytest.fixture
def signing_key(monkeypatch):
    import jwt
    from cryptography.hazmat.primitives.asymmetric import rsa

    from pcode import chatgpt_oauth as oauth

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    jwk = jwt.algorithms.RSAAlgorithm.to_jwk(key.public_key(), as_dict=True)

    def get(url, **kwargs):
        assert url == "https://auth.openai.com/.well-known/jwks.json"
        return SimpleNamespace(
            raise_for_status=lambda: SimpleNamespace(json=lambda: {"keys": [dict(jwk, kid="key")]})
        )

    monkeypatch.setattr(oauth.httpx2, "get", get)

    def encode(**changes):
        claims = dict(iss=oauth.ISSUER, aud="issued", sub="subject", nonce="nonce", exp=9999999999)
        return jwt.encode(claims | changes, key, algorithm="RS256", headers={"kid": "key"})

    return encode


@pytest.mark.parametrize(
    "changes",
    [dict(iss="elsewhere"), dict(aud="other"), dict(sub=""), dict(exp=1), dict(nonce="wrong")],
)
def test_reject_invalid_identity(signing_key, changes):
    from pcode import chatgpt_oauth as oauth

    with pytest.raises(LoginError, match="verify"):
        oauth.identity(signing_key(**changes), "issued", "nonce")


def grant(**changes):
    from pcode import chatgpt_oauth as oauth

    return (
        dict(
            access_token="new-access",
            refresh_token="new-refresh",
            token_type="Bearer",
            expires_in=3600,
            scope=oauth.SCOPES,
        )
        | changes
    )


def test_browser_login_and_returning_account(tmp_path, monkeypatch, signing_key):
    import base64
    import hashlib
    import uuid
    from urllib.parse import parse_qsl, urlsplit

    from aiohttp import ClientSession

    from pcode import chatgpt_oauth as oauth

    path = tmp_path / "credentials.json"
    seen = []

    def post(url, data, **kwargs):
        assert url == oauth.ISSUER + "/api/accounts/oauth/token"
        params = seen[-1]
        verifier = data.pop("code_verifier")
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode()
        assert challenge.rstrip("=") == params["code_challenge"]
        assert data == dict(
            grant_type="authorization_code",
            client_id="issued",
            code="abc",
            resource=oauth.RESOURCE,
            redirect_uri=params["redirect_uri"],
        )
        return SimpleNamespace(
            status_code=200, json=lambda: grant(id_token=signing_key(nonce=params["nonce"]))
        )

    monkeypatch.setattr(oauth.httpx2, "post", post)

    async def scenario(**callback_params):
        urls = asyncio.Queue()
        login = asyncio.create_task(
            codex_login.login(path=path, notify=urls.put_nowait, open_browser=False, timeout=5)
        )
        url = await asyncio.wait_for(urls.get(), 3)
        assert url.startswith("http://127.0.0.1:") and "id_token_hint" not in url
        async with ClientSession() as browser:
            notice = await (await browser.get(url)).text()
            assert "Continue with ChatGPT" in notice and "scheduled" in notice
            response = await browser.post(url, allow_redirects=False)
            assert response.status == 303
            target = urlsplit(response.headers["Location"])
            assert target.scheme == "https" and target.netloc == "auth.openai.com"
            assert target.path == "/api/accounts/authorize"
            query = dict(parse_qsl(target.query))
            seen.append(query)
            redirect = query["redirect_uri"]
            assert redirect == "http://" + urlsplit(url).netloc + "/auth/callback"
            assert query["scope"] == oauth.SCOPES and query["resource"] == oauth.RESOURCE
            assert query["code_challenge_method"] == "S256"
            assert (await browser.get(redirect, params={"state": "wrong"})).status == 400
            params = dict(code="abc", state=query["state"])
            if query["client_id"] == oauth.DYNAMIC:
                params["client_id"] = "issued"
            params.update(callback_params)
            assert (await browser.get(redirect, params=params)).status == 200
        return await login

    first = asyncio.run(scenario())
    assert first == codex_login.read_credentials(path)
    assert uuid.UUID(first.ext_agent_host_id).version == 4
    assert seen[0]["client_id"] == oauth.DYNAMIC and seen[0]["agent_name_hint"] == "Pcode"
    second = asyncio.run(scenario())
    assert seen[1]["id_token_hint"] == first.id_token
    assert seen[1]["client_id"] == "issued" and "agent_name_hint" not in seen[1]
    assert first.ext_agent_host_id == second.ext_agent_host_id
    assert seen[0]["nonce"] != seen[1]["nonce"] and seen[0]["state"] != seen[1]["state"]
    monkeypatch.setattr(oauth, "revoke", lambda *_: True)
    assert codex_login.delete_credentials(path)
    assert not path.exists()
    third = asyncio.run(scenario())
    assert third.ext_agent_host_id == first.ext_agent_host_id
    assert seen[2]["client_id"] == "issued" and "id_token_hint" not in seen[2]
    with pytest.raises(LoginError, match="Invalid ChatGPT authorization callback"):
        asyncio.run(scenario(client_id="another"))
    with pytest.raises(LoginError, match="declined"):
        asyncio.run(scenario(error="access_denied"))
    assert codex_login.read_credentials(path) == third


def sign_in(
    monkeypatch, *, subject, other=False, sign_in=codex_login.login, granted=None, **options
):
    """Click through a sign-in as `subject`; the authorize query, the page and the result."""
    from urllib.parse import parse_qsl, urlsplit

    from aiohttp import ClientSession

    from pcode import chatgpt_oauth as oauth

    monkeypatch.setattr(
        oauth,
        "exchange",
        lambda form: grant(
            id_token="id", refresh_token=f"refresh-{subject}", scope=granted or oauth.SCOPES
        ),
    )
    monkeypatch.setattr(
        oauth, "identity", lambda *_: {"sub": subject, "email": f"{subject}@<example>"}
    )

    async def run():
        lines = asyncio.Queue()
        task = asyncio.create_task(
            sign_in(notify=lines.put_nowait, open_browser=False, timeout=5, **options)
        )
        while not (url := await asyncio.wait_for(lines.get(), 3)).startswith("http"):
            pass
        async with ClientSession() as browser:
            page = await (await browser.get(url)).text()
            data = {"account": "other"} if other else None
            response = await browser.post(url, data=data, allow_redirects=False)
            query = dict(parse_qsl(urlsplit(response.headers["Location"]).query))
            params = {"code": "abc", "state": query["state"]}
            if query["client_id"] == oauth.DYNAMIC:
                params["client_id"] = f"client-{subject}"
            await browser.get(query["redirect_uri"], params=params)
        return query, page, await task

    return asyncio.run(run())


def test_another_account_can_take_the_slot(tmp_path, monkeypatch):
    from pcode import chatgpt_oauth as oauth

    path = tmp_path / "credentials.json"
    revoked = []
    monkeypatch.setattr(oauth, "revoke", lambda *args: revoked.append(args) or True)
    _, page, _ = sign_in(monkeypatch, subject="a", path=path)
    assert "Use a different account" not in page

    # Signed in as one, the other replaces it and its session ends.
    query, page, login = sign_in(monkeypatch, subject="b", other=True, path=path)
    assert "a@&lt;example&gt;" in page and "a@<example>" not in page
    assert query["client_id"] == oauth.DYNAMIC and "id_token_hint" not in query
    assert (login.subject, login.client_id) == ("b", "client-b")
    assert revoked == [("client-a", "refresh-a")]

    # Signed out, the slot offers the last account but isn't bound to it.
    assert codex_login.delete_credentials(path)
    with pytest.raises(LoginError, match="Use a different account"):
        sign_in(monkeypatch, subject="a", path=path)
    query, page, login = sign_in(monkeypatch, subject="a", other=True, path=path)
    assert "b@&lt;example&gt;" in page
    assert codex_login.read_credentials(path) == login and login.subject == "a"


@pytest.mark.parametrize("name", ["credentials.json", "credentials.registration.json"])
def test_an_unreadable_file_does_not_block_signing_in(tmp_path, monkeypatch, name):
    path = tmp_path / "credentials.json"
    (tmp_path / name).write_text('{"openai-codex": {"access": "old", "refresh": "format"}}')
    _, _, login = sign_in(monkeypatch, subject="a", path=path)
    assert codex_login.read_credentials(path) == login


def test_sign_in_uses_the_proxy_and_a_known_port(monkeypatch):
    import socket

    from pcode import chatgpt_oauth as oauth

    monkeypatch.setenv("PCODE_LLM_PROXY", "http://proxy.test:8080")
    sent = []

    def post(url, **options):
        sent.append(options)
        return SimpleNamespace(status_code=200, json=dict)

    monkeypatch.setattr(oauth.httpx2, "post", post)
    oauth.exchange({})
    oauth.revoke("client", "token")
    assert all(s["proxy"] == "http://proxy.test:8080" and not s["trust_env"] for s in sent)

    with socket.socket() as taken:
        taken.bind(("127.0.0.1", 0))
        taken.listen()
        port = taken.getsockname()[1]
        monkeypatch.setattr(oauth, "PORT", port)
        query, _, _ = sign_in(monkeypatch, subject="a")
        assert f":{port}/" not in query["redirect_uri"]
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    monkeypatch.setattr(oauth, "PORT", port)
    query, _, _ = sign_in(monkeypatch, subject="a")
    assert f":{port}/" in query["redirect_uri"]


def test_over_ssh_it_says_how_to_reach_the_page(monkeypatch):
    from pcode import chatgpt_oauth as oauth

    monkeypatch.setenv("SSH_CONNECTION", "somewhere")
    opened, said = [], []
    monkeypatch.setattr(oauth.webbrowser, "open", opened.append)
    with pytest.raises(LoginError, match="timed out"):
        asyncio.run(codex_login.login(notify=said.append, timeout=0.3))
    assert "ssh -L" in said[0] and said[1].startswith("http://127.0.0.1:")
    assert not opened


def test_a_login_for_another_machine_is_its_own_session(monkeypatch, tmp_path):
    mine = tokens(subject="a", client_id="client-a")
    path = codex_login.credentials_path()
    codex_login.write_credentials(path, mine)
    query, _, login = sign_in(monkeypatch, subject="a", sign_in=codex_login.login_for_transfer)
    assert query["client_id"] == "client-a"
    assert codex_login.read_credentials(path) == mine
    # There, it takes that machine's host ID, and another account's place.
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "there"))
    there = tokens(client_id="client-b", refresh_token="refresh-b")
    codex_login.write_credentials(codex_login.credentials_path(), there)
    revoked = []
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *args: revoked.append(args) or True)
    assert codex_login.receive_transfer(codex_login.transfer_payload(login))
    assert revoked == [("client-b", "refresh-b")]
    received = codex_login.read_credentials(codex_login.credentials_path())
    assert received.refresh_token == login.refresh_token
    assert received.ext_agent_host_id != login.ext_agent_host_id


def test_a_transfer_without_plan_use_ends_and_asks_for_it_next_time(monkeypatch):
    revoked = []
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *args: revoked.append(args) or True)
    transfer = dict(subject="a", sign_in=codex_login.login_for_transfer)
    with pytest.raises(LoginError, match="Run the command again"):
        sign_in(monkeypatch, granted="openid offline_access", **transfer)
    assert revoked == [("client-a", "refresh-a")]
    query, _, _ = sign_in(monkeypatch, **transfer)
    assert query["client_id"] == "client-a" and query["prompt"] == "consent"
    query, _, _ = sign_in(monkeypatch, **transfer)
    assert "prompt" not in query


def test_login_timeout_preserves_old_store(tmp_path):
    path = tmp_path / "credentials.json"
    codex_login.write_credentials(path, tokens())
    with pytest.raises(LoginError, match="timed out"):
        asyncio.run(codex_login.login(path=path, open_browser=False, timeout=0.02))
    assert codex_login.read_credentials(path) == tokens()


@pytest.mark.parametrize("rejected", [None, "access"])
def test_concurrent_refresh_serialized(tmp_path, monkeypatch, rejected):
    from pcode import chatgpt_oauth as oauth

    path = tmp_path / "credentials.json"
    codex_login.write_credentials(path, tokens(expires_at=9999999999 if rejected else 1))
    forms = []

    def post(url, data, **kwargs):
        forms.append(data)
        return SimpleNamespace(status_code=200, json=lambda: grant(id_token="unused"))

    monkeypatch.setattr(oauth.httpx2, "post", post)

    async def scenario():
        return await asyncio.gather(
            *(codex_login.access_token(path, rejected=rejected) for _ in range(4))
        )

    assert asyncio.run(scenario()) == ["new-access"] * 4
    assert forms == [
        dict(
            grant_type="refresh_token",
            refresh_token="refresh",
            client_id="issued",
            resource=oauth.RESOURCE,
        )
    ]
    assert codex_login.read_credentials(path).refresh_token == "new-refresh"
    assert codex_login.read_credentials(path).id_token == "identity"


@pytest.mark.parametrize("status", [200, 400, 503])
def test_refresh_errors_and_scope_loss(tmp_path, monkeypatch, status):
    from pcode import chatgpt_oauth as oauth

    path = tmp_path / "credentials.json"
    original = tokens(expires_at=1)
    codex_login.write_credentials(path, original)

    def post(*args, **kwargs):
        data = grant(scope="openid") if status == 200 else dict(error="invalid_grant")
        return SimpleNamespace(status_code=status, json=lambda: data)

    monkeypatch.setattr(oauth.httpx2, "post", post)
    with pytest.raises(LoginError):
        asyncio.run(codex_login.access_token(path))
    if status == 400:
        assert not path.exists() and path.with_suffix(".registration.json").is_file()
    elif status == 503:
        assert codex_login.read_credentials(path) == original
    else:
        assert codex_login.read_credentials(path).scopes == ["openid"]
        with pytest.raises(LoginError, match="disabled"):
            asyncio.run(codex_login.access_token(path))


def test_logout_retries_then_warns(tmp_path, monkeypatch):
    from pcode import chatgpt_oauth as oauth

    path = tmp_path / "credentials.json"
    codex_login.write_credentials(path, tokens())
    forms = []

    def post(url, data, **kwargs):
        assert url == oauth.ISSUER + "/api/accounts/oauth/revoke"
        forms.append(data)
        return SimpleNamespace(status_code=503)

    monkeypatch.setattr(oauth.httpx2, "post", post)
    monkeypatch.setattr(oauth.time, "sleep", lambda _: None)
    warnings = []
    assert codex_login.delete_credentials(path, warn=warnings.append)
    assert not path.exists() and "not confirmed" in warnings[0]
    assert forms == [dict(token="refresh", token_type_hint="refresh_token", client_id="issued")] * 3
