"""OpenAI's public-client Sign in with ChatGPT flow for open-source apps.

https://developers.openai.com/siwc/token-sharing-open-source/sign-in
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import html
import os
import secrets
import time
import webbrowser
from urllib.parse import urlencode

import httpx2
import jwt
from aiohttp import web

from pcode.auth import LoginError

ISSUER = "https://auth.openai.com"
RESOURCE = "https://api.openai.com/v1"
DYNAMIC = "dynamic_agent_client"
PLAN = "chatgpt.tokens.use.direct"
# Tried first, so a tunnel to a remote machine can be set up before signing in there.
PORT = 1455
SCOPES = f"openid profile email offline_access resource.invoke {PLAN}"

# Serve the disclosure locally. Only this short-lived loopback URL is shown in
# transcripts, never the OpenAI URL containing a returning user's ID token.
_NOTICE = """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Sign in to Pcode</title>
<style>body{font:16px/1.5 system-ui;max-width:32rem;margin:10vh auto;padding:0 1.5rem;
color:#202123}h1{font-size:1.5rem}button{font:inherit;background:#171717;color:white;
border:0;padding:.65rem 1.2rem;border-radius:2rem;cursor:pointer}
button.other{background:none;color:inherit;text-decoration:underline}</style>
<h1>Use your ChatGPT plan in Pcode</h1>
<p>Pcode sends your prompts, conversation history, files and tool results needed for
requests to OpenAI. These requests count toward your ChatGPT plan and may use credits.
Pcode cannot read your existing ChatGPT conversations.</p>
<p>Pcode stores your account identity and renewable tokens on this machine. By continuing,
you authorize Pcode to use your plan for your requests, including background or scheduled
work only when you explicitly request it.</p>
<p>Use <code>/logout openai-codex</code> to sign out, or disconnect Pcode in ChatGPT Settings.
See <a href="https://openai.com/policies/privacy-policy/">OpenAI’s privacy policy</a>.</p>
<form method="post"><!--account--><button>Continue with ChatGPT</button></form></html>"""
# A registration belongs to one account and workspace, so another needs a new one.
_KNOWN_ACCOUNT = """<p>Last used here{email}.</p>"""
_OTHER_ACCOUNT = (
    '<button class="other" name="account" value="other">Use a different account</button>'
)

_HEADERS = {
    "Cache-Control": "no-store",
    "Referrer-Policy": "same-origin",
    "Content-Security-Policy": (
        "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'"
    ),
}


def _notice(client_id: str, email: str) -> str:
    if client_id == DYNAMIC:
        return _NOTICE
    known = _KNOWN_ACCOUNT.format(email=f" with {html.escape(email)}" if email else "")
    page = _NOTICE.replace("<!--account-->", known)
    return page.replace("</button></form>", f"</button> {_OTHER_ACCOUNT}</form>")


async def _listen(runner: web.AppRunner) -> int:
    try:
        await web.TCPSite(runner, "127.0.0.1", PORT).start()
    except OSError:  # Another sign-in has it. Only the port of the callback may vary.
        await web.TCPSite(runner, "127.0.0.1", 0).start()
    return runner.addresses[0][1]


async def authorize(
    *,
    host_id: str,
    client_id: str,
    hint: str,
    reconsent: bool,
    notify,
    open_browser: bool,
    email: str = "",
) -> tuple[dict[str, str], str]:
    """Collect a single state-bound code. Return its exchange form and OIDC nonce.

    The form's client ID differs from `client_id` after a first registration, and
    when the person chose to use another account than the registered one.
    """
    from pcode.claude_sdk.login import remote_session

    state = secrets.token_urlsafe(32)
    nonce = secrets.token_urlsafe(32)
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode()
    start = "/continue/" + secrets.token_urlsafe(24)
    result = asyncio.get_running_loop().create_future()
    started = False

    def authorize_url() -> str:
        params = dict(
            client_id=client_id,
            ext_agent_host_id=host_id,
            response_type="code",
            redirect_uri=redirect,
            scope=SCOPES,
            resource=RESOURCE,
            state=state,
            nonce=nonce,
            code_challenge_method="S256",
            code_challenge=challenge.rstrip("="),
        )
        if client_id == DYNAMIC:
            params["agent_name_hint"] = "Pcode"
        else:
            if hint:
                params["id_token_hint"] = hint
            if reconsent:
                params["prompt"] = "consent"
        return f"{ISSUER}/api/accounts/authorize?{urlencode(params)}"

    async def consent(request: web.Request) -> web.Response:
        nonlocal started, client_id
        if request.host != host or started:
            raise web.HTTPForbidden()
        if request.method == "GET":
            return web.Response(
                text=_notice(client_id, email), content_type="text/html", headers=_HEADERS
            )
        if request.headers.get("Origin", origin) != origin:
            raise web.HTTPForbidden()
        started = True
        if (await request.post()).get("account") == "other":
            client_id = DYNAMIC
        return web.Response(status=303, headers={**_HEADERS, "Location": authorize_url()})

    async def callback(request: web.Request) -> web.Response:
        query = request.query
        if (
            request.host != host
            or not started
            or result.done()
            or query.getall("state", []) != [state]
        ):
            raise web.HTTPBadRequest(text="Invalid or expired sign-in attempt.")
        issued = query.get("client_id", client_id)
        if "error" in query:
            result.set_exception(LoginError("ChatGPT authorization declined or cancelled."))
        elif (
            not issued
            or issued == DYNAMIC
            or not query.get("code")
            or (client_id != DYNAMIC and issued != client_id)
            or query.get("iss", ISSUER) != ISSUER
            or any(len(query.getall(key, [])) > 1 for key in ("code", "client_id", "iss"))
        ):
            result.set_exception(LoginError("Invalid ChatGPT authorization callback."))
        else:
            result.set_result((issued, query["code"]))
        return web.Response(text="Return to Pcode to check your sign-in.", headers=_HEADERS)

    app = web.Application()
    app.router.add_get(start, consent, allow_head=False)
    app.router.add_post(start, consent)
    app.router.add_get("/auth/callback", callback, allow_head=False)
    runner = web.AppRunner(app, access_log=None, shutdown_timeout=0.5)
    await runner.setup()
    try:
        port = await _listen(runner)
        host = f"127.0.0.1:{port}"
        origin = "http://" + host
        redirect = origin + "/auth/callback"
        if remote_session():
            open_browser = False
            if notify:
                notify(
                    "This looks like a remote machine. Forward the port from the one with "
                    f"your browser first: ssh -L {port}:127.0.0.1:{port} HOST"
                )
        if notify:
            notify(origin + start)
        if open_browser:
            try:
                await asyncio.to_thread(webbrowser.open, origin + start)
            except Exception:
                pass  # Headless; the local URL is also available in the terminal.
        issued, code = await result
        return dict(
            grant_type="authorization_code",
            client_id=issued,
            code=code,
            code_verifier=verifier,
            redirect_uri=redirect,
        ), nonce
    finally:
        await runner.cleanup()


def identity(token: str, client_id: str, nonce: str | None) -> dict:
    """Check OpenAI's signature and OIDC claims, never using token-supplied key URLs."""
    try:
        kid = jwt.get_unverified_header(token)["kid"]
        response = httpx2.get(f"{ISSUER}/.well-known/jwks.json", timeout=10, **_transport())
        keys = response.raise_for_status().json()
        key = jwt.PyJWKSet.from_dict(keys)[kid]
        claims = jwt.decode(
            token,
            key,
            algorithms=["RS256"],
            audience=client_id,
            issuer=ISSUER,
            options={"require": ["exp", "sub"]},
        )
        if not claims["sub"] or (nonce is not None and claims.get("nonce") != nonce):
            raise ValueError
        return claims
    except Exception:
        raise LoginError("Could not verify the ChatGPT ID token. Sign in again.") from None


def _transport() -> dict:
    """The same route as the model requests these tokens are for."""
    proxy = os.environ.get("PCODE_LLM_PROXY", "").strip()
    return {"proxy": proxy, "trust_env": False} if proxy else {}


class InvalidGrant(LoginError):
    """A spent code or permanently unusable refresh token, not an outage."""


def exchange(form: dict[str, str]) -> dict:
    response = httpx2.post(
        f"{ISSUER}/api/accounts/oauth/token",
        data={**form, "resource": RESOURCE},
        timeout=15,
        **_transport(),
    )
    if response.status_code == 200:
        return response.json()
    if response.status_code in (400, 401):
        error = response.json().get("error")
        if isinstance(error, dict):
            error = error.get("code")
        if error in {
            "invalid_grant",
            "invalid_refresh_token",
            "token_expired",
            "refresh_token_expired",
            "refresh_token_invalidated",
            "refresh_token_reused",
        }:
            raise InvalidGrant("ChatGPT authorization expired. Run /login openai-codex again.")
        if error == "invalid_client":
            raise LoginError("OpenAI rejected this ChatGPT client registration.")
    raise LoginError(
        f"ChatGPT token request failed (HTTP {response.status_code}). Try again later."
    )


def revoke(client_id: str, refresh_token: str) -> bool:
    for delay in (0, 0.5, 1):
        time.sleep(delay)
        try:
            response = httpx2.post(
                f"{ISSUER}/api/accounts/oauth/revoke",
                timeout=5,
                data=dict(
                    client_id=client_id, token=refresh_token, token_type_hint="refresh_token"
                ),
                **_transport(),
            )
        except httpx2.HTTPError:
            continue
        if response.status_code < 500:
            return response.status_code == 200
    return False
