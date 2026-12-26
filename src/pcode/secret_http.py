"""HTTP requests pcode makes itself, so a secret never enters a command.

The model writes `{{NAME}}` where the value goes. pcode fills it in only when the
user shared that secret for the request's host. Redirects are returned, not
followed: the next host was never approved.
"""

from __future__ import annotations

import base64
import json
import re
from collections.abc import Callable
from urllib.parse import quote_plus

from pcode.session_secrets import STORE, Redactor, SecretStore, StreamRedactor

METHODS = ("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE")
MAX_BODY_BYTES = 1_000_000
MAX_TIMEOUT = 270.0
_PLACEHOLDER = re.compile(r"\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}")
_LOCAL = frozenset({"localhost", "127.0.0.1", "::1"})
# `Host` and friends decide who answers behind a shared address, so they stay pcode's.
_REFUSED_HEADERS = frozenset(
    {"host", "connection", "transfer-encoding", "content-length", "x-forwarded-host", "forwarded"}
)
_SHOWN_HEADERS = ("content-type", "location", "retry-after", "link", "www-authenticate")


def _parse(url: str):
    import httpx2

    try:
        parsed = httpx2.URL(url)
    except (httpx2.InvalidURL, ValueError, TypeError) as error:
        raise ValueError(f"Not a valid URL: {error}") from None
    if not parsed.host or parsed.scheme not in ("http", "https"):
        raise ValueError("Give a full https:// URL.")
    if parsed.scheme == "http" and parsed.host not in _LOCAL:
        raise ValueError("Secrets are only sent over https (or to localhost).")
    if parsed.userinfo:
        raise ValueError("Put credentials in `basic_auth` or `headers`, not the URL.")
    return parsed


def _key(parsed) -> str:
    # As sent (punycode), so a look-alike letter shows for what it is in the prompt.
    host = parsed.raw_host.decode("ascii").lower()
    host = f"[{host}]" if ":" in host else host
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    return host if port == 443 else f"{host}:{port}"


def host_key(host: str) -> str:
    """One spelling per approved host: lowercase, with the port only when it isn't 443."""
    host = host.strip()
    if "://" not in host:
        host = f"https://{host}"
    parsed = _parse(host)
    if parsed.path not in ("", "/") or parsed.query or "*" in parsed.host:
        raise ValueError(f"Give a plain host such as api.example.com, not {host!r}.")
    return _key(parsed)


def _fill(text: str, values: dict[str, str], escape: Callable[[str], str] = str) -> str:
    # One pass, so a value that looks like a placeholder is not expanded again.
    return _PLACEHOLDER.sub(lambda match: escape(values[match[1]].strip()), text)


def _body_escape(body: str, headers: dict[str, str]) -> Callable[[str], str]:
    kind = next((v for k, v in headers.items() if k.lower() == "content-type"), "").lower()
    if "x-www-form-urlencoded" in kind:
        return quote_plus
    if "json" in kind or (not kind and body.lstrip().startswith(("{", "["))):
        return lambda value: json.dumps(value)[1:-1]
    return str


async def send(
    method: str,
    url: str,
    *,
    headers: dict[str, str] | None = None,
    body: str = "",
    basic_auth: str = "",
    timeout: float = 30,
    store: SecretStore = STORE,
    transport=None,
) -> str:
    """Make the request; the response as text, redacted. `ValueError` when it isn't allowed."""
    import httpx2

    method, headers = method.upper(), dict(headers or {})
    if method not in METHODS:
        raise ValueError(f"method must be one of {', '.join(METHODS)}.")
    if _PLACEHOLDER.search(url):
        raise ValueError("URLs end up in logs: put the secret in headers, basic_auth or body.")
    parsed = _parse(url)
    if refused := [name for name in headers if name.strip().lower() in _REFUSED_HEADERS]:
        raise ValueError(f"These headers can't be set: {', '.join(refused)}.")
    names = {
        name
        for text in (*headers.values(), body, basic_auth)
        for name in _PLACEHOLDER.findall(text)
    }
    if not names:
        raise ValueError(
            "No {{NAME}} placeholder in headers, basic_auth or body. Use shell for "
            "requests that need no secret."
        )
    host, values = _key(parsed), {}
    for name in names:
        secret = store.get(name)
        if secret is None or host not in secret.hosts:
            raise ValueError(
                f"{name} isn't shared for {host}. Call "
                f"request_secret(name={name!r}, hosts=[{host!r}]) first."
            )
        values[name] = secret.value
    filled = {key: _fill(value, values) for key, value in headers.items()}
    if any("\n" in value or "\r" in value for value in filled.values()):
        raise ValueError("A header can't hold a multi-line value.")
    if basic_auth:
        pair = base64.b64encode(_fill(basic_auth, values).encode()).decode()
        filled["Authorization"] = f"Basic {pair}"
    content = _fill(body, values, _body_escape(body, headers)).encode() if body else None
    if content and _body_escape(body, headers) is not str:
        if not any(key.lower() == "content-type" for key in filled):
            filled["Content-Type"] = "application/json"
    try:
        async with httpx2.AsyncClient(
            follow_redirects=False,
            timeout=max(1.0, min(float(timeout), MAX_TIMEOUT)),
            # Never hand a plain-http localhost request to a proxy.
            trust_env=parsed.host not in _LOCAL,
            transport=transport,
        ) as client:
            async with client.stream(method, parsed, headers=filled, content=content) as reply:
                return await _render(reply, store.redactor)
    except (httpx2.HTTPError, UnicodeError) as error:
        detail = store.redact(str(error)) or type(error).__name__
        raise ValueError(f"The request to {host} failed: {detail}") from None


async def _render(reply, redactor: Redactor) -> str:
    data = bytearray()
    async for chunk in reply.aiter_bytes():
        data += chunk
        if len(data) > MAX_BODY_BYTES:
            break
    try:
        text = data[:MAX_BODY_BYTES].decode(reply.encoding or "utf-8", errors="replace")
    except LookupError:  # The server named an encoding there isn't one for.
        text = data[:MAX_BODY_BYTES].decode("utf-8", errors="replace")
    # As a stream, so a value split by the cut doesn't show its first half.
    stream = StreamRedactor(redactor)
    text = stream.feed(text) + stream.finish()
    lines = [f"HTTP {reply.status_code} {reply.reason_phrase}".rstrip()]
    lines += [f"{name}: {reply.headers[name]}" for name in _SHOWN_HEADERS if name in reply.headers]
    if len(data) > MAX_BODY_BYTES:
        lines.append(f"(body cut at {MAX_BODY_BYTES:,} bytes)")
    return "\n".join([redactor.redact("\n".join(lines)), "", text])
