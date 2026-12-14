"""Redact secrets from page URLs and text before an agent sees them.

Both side-pane browser backends (`pcode.browser_pane`) run every URL, title,
error and console line they hand the model through these.
"""

from __future__ import annotations

import re
from urllib.parse import parse_qsl, unquote, urlencode, urlsplit, urlunsplit

_SENSITIVE_QUERY_NAMES = frozenset(
    {
        "code",
        "token",
        "access_token",
        "id_token",
        "refresh_token",
        "auth",
        "key",
        "sig",
        "signature",
        "password",
        "passwd",
        "pwd",
        "pass",
        "passcode",
        "secret",
        "reset",
        "reset_token",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "pin",
        "jwt",
        "session",
        "sessionid",
        "sid",
        "jsessionid",
        "phpsessid",
        "code_verifier",
        "magic",
        "magic_link",
        "credential",
        "credentials",
        "apikey",
        "bearer",
        "cookie",
        "nonce",
        "assertion",
        "saml",
        "ticket",
        "grant",
        "cvv",
        "cvc",
    }
)
_SENSITIVE_QUERY_WORDS = frozenset(
    {
        "token",
        "secret",
        "password",
        "passwd",
        "pwd",
        "passcode",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "apikey",
        "jwt",
        "bearer",
        "credential",
        "credentials",
        "signature",
        "cookie",
        "magic",
        "reset",
        "saml",
        "jsessionid",
        "phpsessid",
        "verifier",
    }
)
_SENSITIVE_CODE_PREFIXES = frozenset(
    {
        "auth",
        "authorization",
        "verify",
        "verification",
        "security",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "pass",
        "login",
        "confirm",
        "confirmation",
        "reset",
        "access",
        "secret",
        "recovery",
        "backup",
        "challenge",
        "invite",
        "device",
        "user",
        "one",
        "time",
        "pin",
        "email",
        "sms",
    }
)
_SENSITIVE_KEY_PREFIXES = frozenset(
    {
        "api",
        "access",
        "auth",
        "secret",
        "private",
        "session",
        "client",
        "signing",
        "master",
        "encryption",
    }
)
_ACRONYM_BOUNDARY_RE = re.compile(r"([A-Z]+)([A-Z][a-z])")
_CAMEL_BOUNDARY_RE = re.compile(r"([a-z0-9])([A-Z])")
_EMBEDDED_URL_RE = re.compile(r"https?://[^\s\"'<>)\]]+", re.IGNORECASE)
_SECRET_TOKEN_RE = re.compile(
    r"\b(?:Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*"
    r"|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"
    r"|AIza[0-9A-Za-z_-]{30,}|xox[baprs]-[A-Za-z0-9-]+)",
    re.IGNORECASE,
)
_QUERY_PAIR_RE = re.compile(r"([?&])([A-Za-z0-9_.\-%]+)=([^&#\s\"'<>)\]]*)")
_SENSITIVE_JSON_RE = re.compile(
    r'("(?:password|passwd|pwd|passcode|token|access_token|id_token|refresh_token|reset_token'
    r"|auth_token|api_token|api_key|apikey|secret|client_secret|session_id|totp|otp|auth_code"
    r'|verification_code|security_code)"\s*:\s*)(?:"([^"]*)"|(-?\d+(?:\.\d+)?))',
    re.IGNORECASE,
)
_SENSITIVE_PAIR_RE = re.compile(
    r"(\b(?:password|passwd|pwd|passcode|access_token|id_token|refresh_token|reset_token"
    r"|auth_token|api_token|api_key|apikey|client_secret|session_id|totp|otp|auth_code"
    r'|verification_code|security_code)\b)(\s*[=:]\s*)(?:"([^"]*)"|\'([^\']*)\'|([^\s,;\'"&)}\]]+))',
    re.IGNORECASE,
)


def _is_sensitive_query_name(name: str) -> bool:
    decoded = unquote(name)
    lower = decoded.lower()
    if lower in _SENSITIVE_QUERY_NAMES or lower.endswith("_token"):
        return True
    split = _CAMEL_BOUNDARY_RE.sub(r"\1_\2", _ACRONYM_BOUNDARY_RE.sub(r"\1_\2", decoded))
    words = [w for w in re.split(r"[_\-.\[\]]+", split.lower()) if w]
    if not words:
        return False
    if any(w in _SENSITIVE_QUERY_WORDS for w in words):
        return True
    if words[-1] == "code" and any(w in _SENSITIVE_CODE_PREFIXES for w in words[:-1]):
        return True
    if words[-1] == "key" and any(w in _SENSITIVE_KEY_PREFIXES for w in words[:-1]):
        return True
    return words[-1] == "id" and "session" in words[:-1]


def _strip_url_fallback(raw: str) -> str:
    base = raw.split("?", 1)[0].split("#", 1)[0]
    if "://" in base:
        scheme, rest = base.split("://", 1)
        head, sep, tail = rest.partition("/")
        if "@" in head:
            head = head.rsplit("@", 1)[1]
        return f"{scheme}://{head}{sep}{tail}"
    head, sep, tail = base.partition("/")
    if "@" in head:
        head = head.rsplit("@", 1)[1]
    return f"{head}{sep}{tail}"


def sanitize_agent_url(raw: str, _depth: int = 0) -> str:
    """Strip userinfo, fragments, and sensitive query params from a URL shown to an agent."""
    if not raw:
        return ""
    if _depth > 2:
        return _strip_url_fallback(raw)
    try:
        parts = urlsplit(raw)
    except ValueError:
        return _strip_url_fallback(raw)
    scheme = parts.scheme
    netloc = parts.netloc
    path = parts.path
    if "@" in netloc:
        netloc = netloc.rsplit("@", 1)[1]
    elif not netloc and "@" in path.split("/", 1)[0]:
        # Bare hostname with userinfo (e.g. `user:pw@example.com/cb` — urlsplit parses `user`
        # as `scheme` and `pw@example.com/cb` as `path`).
        head, sep, rest = path.partition("/")
        scheme = ""
        path = head.rsplit("@", 1)[1] + sep + rest
    query = ""
    if parts.query:
        kept: list[tuple[str, str]] = []
        for k, v in parse_qsl(parts.query, keep_blank_values=True):
            if _is_sensitive_query_name(k):
                continue
            if v.lower().startswith(("http://", "https://")):
                v = sanitize_agent_url(v, _depth + 1)
            kept.append((k, v))
        query = urlencode(kept, doseq=True)
    return urlunsplit((scheme, netloc, path, query, ""))


def sanitize_agent_text(raw: str) -> str:
    """Redact secret tokens and sensitive URL/query/credential values from agent-facing text."""
    if not raw:
        return ""

    def _replace_url(match: re.Match[str]) -> str:
        candidate = match.group(0)
        suffix = ""
        while candidate and candidate[-1] in ".,;:!?":
            suffix = candidate[-1] + suffix
            candidate = candidate[:-1]
        return sanitize_agent_url(candidate) + suffix

    def _replace_pair(match: re.Match[str]) -> str:
        key, sep = match.group(1), match.group(2)
        if match.group(3) is not None:
            return f'{key}{sep}"[REDACTED]"'
        if match.group(4) is not None:
            return f"{key}{sep}'[REDACTED]'"
        return f"{key}{sep}[REDACTED]"

    text = _EMBEDDED_URL_RE.sub(_replace_url, raw)
    text = _SECRET_TOKEN_RE.sub("[REDACTED_TOKEN]", text)
    text = _QUERY_PAIR_RE.sub(
        lambda m: (
            f"{m.group(1)}{m.group(2)}=[REDACTED]"
            if _is_sensitive_query_name(m.group(2))
            else m.group(0)
        ),
        text,
    )
    text = _SENSITIVE_JSON_RE.sub(r'\1"[REDACTED]"', text)
    text = _SENSITIVE_PAIR_RE.sub(_replace_pair, text)
    return text
