"""Multi-account profiles (`PROVIDER@PROFILE` and `PROVIDER@*`) and credential storage.

Named API keys live in `accounts/<provider>/<profile>.json`. ChatGPT logins
use `chatgpt-credentials.json` in the config directory (default) or a dedicated
`accounts/openai-codex/<profile>/` directory and never participate in wildcard
rotation. `accounts.json` holds ordering only, not secrets.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import tempfile
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

from filelock import FileLock

from pcode.auth import LoginError
from pcode.diagnostics import error_details, quota_exhausted
from pcode.preferences import config_dir

DEFAULT_PROFILE = "default"
WILDCARD_PROFILE = "*"
_MAX_FILE_BYTES = 1024 * 1024
_PROFILE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")

# OpenAI wire-protocol aliases share one OpenAI API key account pool.
PROVIDER_ACCOUNT_GROUP: dict[str, str] = {
    "openai-chat": "openai",
    "openai-responses": "openai",
}

# Providers that accept a single API key and can store named API-key profiles.
API_KEY_PROVIDERS: frozenset[str] = frozenset(
    {
        "alibaba",
        "anthropic",
        "cerebras",
        "crusoe",
        "deepseek",
        "fireworks",
        "google",
        "groq",
        "heroku",
        "moonshotai",
        "nebius",
        "openai",
        "openai-chat",
        "openai-responses",
        "openrouter",
        "ovhcloud",
        "sambanova",
        "together",
        "vercel",
        "xai",
        "zai",
    }
)


def account_provider(provider: str) -> str:
    """Canonical provider bucket for storing and looking up named profiles."""
    return PROVIDER_ACCOUNT_GROUP.get(provider, provider)


def is_api_key_provider(provider: str) -> bool:
    """Whether `provider` supports saved API-key profiles."""
    return provider in API_KEY_PROVIDERS


def supports_named_profiles(provider: str) -> bool:
    """Whether `provider` supports `/login PROVIDER@PROFILE`."""
    return provider == "openai-codex" or is_api_key_provider(provider)


def validate_profile_name(name: str, *, allow_default: bool = False) -> str:
    """Validate and return a profile name; raises ValueError if invalid."""
    cleaned = name.strip()
    if not cleaned:
        raise ValueError("Profile name cannot be empty.")
    if cleaned == WILDCARD_PROFILE:
        raise ValueError("'*' is reserved for wildcard rotation, not a profile name.")
    if not allow_default and cleaned == DEFAULT_PROFILE:
        raise ValueError("'default' is reserved for the default provider login.")
    if not _PROFILE_NAME_RE.fullmatch(cleaned):
        raise ValueError(
            f"Invalid profile name {name!r}. Use letters, digits, hyphens, or underscores "
            "(starting with a letter or digit, up to 64 characters)."
        )
    return cleaned


@dataclass(frozen=True)
class ParsedModelSpec:
    """Decomposed `PROVIDER[@PROFILE|*]:MODEL` specification."""

    provider: str
    profile: str | None
    model_id: str

    @property
    def is_wildcard(self) -> bool:
        return self.profile == WILDCARD_PROFILE

    @property
    def canonical(self) -> str:
        """Underlying `provider:model_id` without any `@profile` qualifier."""
        return f"{self.provider}:{self.model_id}" if self.provider else self.model_id


def parse_provider_profile(head: str) -> tuple[str, str | None]:
    """Parse `PROVIDER`, `PROVIDER@PROFILE`, or `PROVIDER@*`.

    Only splits on `@` when the prefix before `@` is a known provider in
    `pcode.models.PROVIDERS` and the suffix is `*` or a valid profile name.
    """
    from pcode.models import PROVIDERS

    if "@" not in head:
        return head, None
    provider, _, profile = head.partition("@")
    if provider not in PROVIDERS:
        return head, None
    if profile == WILDCARD_PROFILE:
        return provider, WILDCARD_PROFILE
    if _PROFILE_NAME_RE.fullmatch(profile):
        return provider, profile
    return head, None


def parse_model_spec(spec: str) -> ParsedModelSpec:
    """Parse `PROVIDER[@PROFILE|*]:MODEL` into `(provider, profile, model_id)`."""
    head, sep, model_id = spec.partition(":")
    if not sep:
        return ParsedModelSpec("", None, spec)
    provider, profile = parse_provider_profile(head)
    return ParsedModelSpec(provider, profile, model_id)


def base_provider(spec: str) -> str:
    """The provider prefix of `spec` with any `@profile` or `@*` stripped."""
    head, sep, _ = spec.partition(":")
    if not sep:
        return ""
    provider, _ = parse_provider_profile(head)
    return provider


def strip_profile(spec: str) -> str:
    """`PROVIDER@PROFILE:MODEL` or `PROVIDER@*:MODEL` -> `PROVIDER:MODEL`."""
    parsed = parse_model_spec(spec)
    return parsed.canonical if parsed.profile is not None else spec


def format_model_spec(provider: str, profile: str | None, model_id: str) -> str:
    """Format `(provider, profile, model_id)` back into a model string."""
    if profile is None:
        return f"{provider}:{model_id}"
    return f"{provider}@{profile}:{model_id}"


def accounts_index_path() -> Path:
    """Non-secret profile priority index under pcode's config directory."""
    return config_dir() / "accounts.json"


def accounts_dir() -> Path:
    """Directory holding owner-only per-profile credential files."""
    return config_dir() / "accounts"


def profile_credentials_path(provider: str, profile: str) -> Path:
    """Credential file path for `(provider, profile)`."""
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    if bucket == "openai-codex":
        if profile == DEFAULT_PROFILE:
            from pcode.codex_login import credentials_path

            return credentials_path()
        validate_profile_name(profile)
        return accounts_dir() / bucket / profile / "chatgpt-credentials.json"
    validate_profile_name(profile, allow_default=False)
    return accounts_dir() / bucket / f"{profile}.json"


def _write_owner_json(path: Path, payload: dict) -> None:
    """Atomically write JSON with owner-only (`0600`) permissions."""
    root = accounts_dir()
    if root in path.parents:
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(root, 0o700)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path.parent, 0o700)
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
            name = file.name
            os.chmod(file.fileno(), 0o600)
            json.dump(payload, file, indent=2, ensure_ascii=False)
            file.write("\n")
        os.replace(name, path)
        name = None
    finally:
        if name is not None:
            Path(name).unlink(missing_ok=True)


def _read_index(path: Path | None = None) -> dict[str, list[str]]:
    """Read `{provider: [profile, ...]}` priority lists from `accounts.json`."""
    index_path = path if path is not None else accounts_index_path()
    try:
        data = json.loads(index_path.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    if not isinstance(data, dict):
        return {}
    raw_order = data.get("order", {})
    if not isinstance(raw_order, dict):
        return {}
    result: dict[str, list[str]] = {}
    for provider, names in raw_order.items():
        if isinstance(provider, str) and isinstance(names, list):
            cleaned = [n for n in names if isinstance(n, str) and n]
            result[provider] = list(dict.fromkeys(cleaned))
    return result


def _write_index(order: dict[str, list[str]], path: Path | None = None) -> None:
    index_path = path if path is not None else accounts_index_path()
    payload = {
        "version": 1,
        "order": {k: list(dict.fromkeys(v)) for k, v in order.items() if v},
    }
    _write_owner_json(index_path, payload)


def has_default_credential(provider: str) -> bool:
    """Whether the default (non-profile) credential exists for `provider`.

    Checks file existence or environment variable names only; never exposes values.
    """
    from pcode.models import ENV_PROVIDERS, claude_code_configured, claude_sdk_installed

    bucket = account_provider(provider)
    if bucket == "openai-codex":
        from pcode.codex_login import have_credentials

        return have_credentials()
    if bucket == "anthropic":
        return bool(os.environ.get("ANTHROPIC_API_KEY", "").strip())
    if bucket == "claude":
        return claude_sdk_installed() and claude_code_configured()
    if bucket == "antigravity":
        return bool(shutil.which("agy"))
    if bucket == "grok":
        return bool(shutil.which("grok"))
    needs = ENV_PROVIDERS.get(bucket)
    if needs is None:
        return False
    return all(any(os.environ.get(var, "").strip() for var in group) for group in needs)


def stored_profiles(provider: str) -> list[str]:
    """Sorted named profiles stored on disk for `provider`."""
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    directory = accounts_dir() / bucket
    try:
        if not directory.is_dir():
            return []
        if bucket == "openai-codex":
            return sorted(
                entry.name
                for entry in directory.iterdir()
                if entry.is_dir()
                and _PROFILE_NAME_RE.fullmatch(entry.name)
                and entry.name != DEFAULT_PROFILE
                and profile_credentials_path(bucket, entry.name).is_file()
            )
        names = [
            entry.stem
            for entry in directory.iterdir()
            if entry.is_file()
            and entry.suffix == ".json"
            and _PROFILE_NAME_RE.fullmatch(entry.stem)
            and entry.stem != DEFAULT_PROFILE
        ]
    except OSError:
        return []
    return sorted(names)


def configured_profiles(provider: str) -> list[str]:
    """Profiles available for `provider` in priority order (default + stored named)."""
    bucket = account_provider(provider)
    stored = stored_profiles(bucket) if supports_named_profiles(bucket) else []
    has_default = has_default_credential(bucket)
    available = set(stored)
    if has_default:
        available.add(DEFAULT_PROFILE)
    if not available:
        return []
    saved = _read_index().get(bucket, [])
    ordered: list[str] = []
    for name in saved:
        if name in available and name not in ordered:
            ordered.append(name)
    if has_default and DEFAULT_PROFILE not in ordered:
        ordered.append(DEFAULT_PROFILE)
    for name in stored:
        if name not in ordered:
            ordered.append(name)
    return ordered


def all_configured_accounts() -> dict[str, list[str]]:
    """Every provider with at least one stored named profile (or indexed order)."""
    providers: set[str] = {
        name for name in _read_index() if supports_named_profiles(account_provider(name))
    }
    root = accounts_dir()
    try:
        if root.is_dir():
            for entry in root.iterdir():
                if entry.is_dir() and supports_named_profiles(account_provider(entry.name)):
                    providers.add(entry.name)
    except OSError:
        pass
    # Also include openai-codex if a default login exists.
    if has_default_credential("openai-codex"):
        providers.add("openai-codex")
    result: dict[str, list[str]] = {}
    for provider in sorted(providers):
        profiles = configured_profiles(provider)
        if profiles:
            result[provider] = profiles
    return result


def register_profile(provider: str, profile: str) -> None:
    """Record `profile` in `accounts.json` priority order for `provider`."""
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    validate_profile_name(profile, allow_default=True)
    index_path = accounts_index_path()
    index_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with FileLock(str(index_path) + ".lock", timeout=5):
        order = _read_index(index_path)
        current = list(order.get(bucket, []))
        # Preserve the existing default login at front when adding the first named profile.
        if not current and profile != DEFAULT_PROFILE and has_default_credential(bucket):
            current.append(DEFAULT_PROFILE)
        if profile not in current:
            current.append(profile)
        order[bucket] = current
        _write_index(order, index_path)


def save_api_key_profile(provider: str, profile: str, api_key: str) -> Path:
    """Store an API key for `provider@profile` with `0600` permissions."""
    bucket = account_provider(provider)
    if not is_api_key_provider(bucket):
        raise ValueError(f"Provider '{provider}' does not support saved API-key profiles.")
    validate_profile_name(profile)
    cleaned_key = api_key.strip()
    if not cleaned_key or any(ch.isspace() for ch in cleaned_key):
        raise ValueError("API key must be a non-empty string without whitespace.")
    path = profile_credentials_path(bucket, profile)
    _write_owner_json(path, {"type": "api_key", "provider": bucket, "api_key": cleaned_key})
    register_profile(bucket, profile)
    return path


def read_api_key_profile(provider: str, profile: str) -> str:
    """Load the API key stored for `provider@profile`; never echoes credential bytes."""
    bucket = account_provider(provider)
    if not is_api_key_provider(bucket):
        raise LoginError(f"Provider '{provider}' does not support saved API-key profiles.")
    try:
        path = profile_credentials_path(bucket, profile)
    except ValueError as error:
        raise LoginError(str(error)) from None
    try:
        with path.open("r", encoding="utf-8-sig") as source:
            contents = source.read(_MAX_FILE_BYTES + 1)
        if len(contents) > _MAX_FILE_BYTES:
            raise ValueError
        data = json.loads(contents)
        if not isinstance(data, dict) or data.get("type") != "api_key":
            raise ValueError
        key = data.get("api_key")
        if not isinstance(key, str) or not key or any(ch.isspace() for ch in key):
            raise ValueError
        return key
    except Exception:
        raise LoginError(
            f"No usable stored API key for {bucket}@{profile}. "
            f"Run /login {bucket}@{profile} to configure it."
        ) from None


def remove_profile(provider: str, profile: str) -> bool:
    """Remove a stored profile and drop it from `accounts.json`."""
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    validate_profile_name(profile, allow_default=True)
    if profile == DEFAULT_PROFILE:
        if bucket == "openai-codex":
            from pcode.codex_login import credentials_path, delete_credentials

            removed = delete_credentials(credentials_path())
        else:
            raise ValueError(
                f"Cannot remove '{bucket}@default': it comes from your environment, not pcode."
            )
    else:
        path = profile_credentials_path(bucket, profile)
        try:
            path.unlink()
            removed = True
        except FileNotFoundError:
            removed = False
        except OSError:
            raise LoginError(f"Could not remove stored profile {bucket}@{profile}.") from None
    index_path = accounts_index_path()
    if index_path.exists():
        with FileLock(str(index_path) + ".lock", timeout=5):
            order = _read_index(index_path)
            if bucket in order and profile in order[bucket]:
                order[bucket] = [name for name in order[bucket] if name != profile]
                if not order[bucket]:
                    order.pop(bucket, None)
                _write_index(order, index_path)
    return removed


def rename_profile(provider: str, old_name: str, new_name: str) -> None:
    """Rename a stored named profile while preserving its priority position."""
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    validate_profile_name(old_name)
    validate_profile_name(new_name)
    if old_name == new_name:
        raise ValueError(f"Profile is already named '{new_name}'.")
    old_path = profile_credentials_path(bucket, old_name)
    new_path = profile_credentials_path(bucket, new_name)
    if not old_path.is_file():
        raise ValueError(f"Profile '{bucket}@{old_name}' does not exist.")
    if bucket == "openai-codex":
        # Move the client registration with its tokens, never over another registration.
        old_path, new_path = old_path.parent, new_path.parent
    if new_path.exists():
        raise ValueError(f"Profile '{bucket}@{new_name}' already exists.")
    index_path = accounts_index_path()
    index_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with FileLock(str(index_path) + ".lock", timeout=5):
        os.replace(old_path, new_path)
        order = _read_index(index_path)
        current = order.get(bucket, [])
        if old_name in current:
            order[bucket] = [new_name if n == old_name else n for n in current]
        else:
            order[bucket] = [*current, new_name]
        _write_index(order, index_path)


def reorder_profiles(provider: str, requested: Sequence[str]) -> list[str]:
    """Set the priority order for `provider`'s configured profiles.

    Every name in `requested` must be a currently configured profile for
    `provider`. Any other configured profiles not listed are kept afterward in
    their previous order.
    """
    bucket = account_provider(provider)
    if not supports_named_profiles(bucket):
        raise ValueError(f"Provider '{provider}' does not support named account profiles.")
    available = configured_profiles(bucket)
    if not available:
        raise ValueError(f"No configured accounts for '{bucket}'.")
    deduped = list(dict.fromkeys(name.strip() for name in requested if name.strip()))
    if not deduped:
        raise ValueError("Specify one or more profile names to set priority order.")
    unknown = [name for name in deduped if name not in available]
    if unknown:
        raise ValueError(
            f"Unknown profile(s) for {bucket}: {', '.join(unknown)}. "
            f"Configured: {', '.join(available)}."
        )
    new_order = [*deduped, *(name for name in available if name not in deduped)]
    index_path = accounts_index_path()
    index_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with FileLock(str(index_path) + ".lock", timeout=5):
        order = _read_index(index_path)
        order[bucket] = new_order
        _write_index(order, index_path)
    return new_order


def expand_wildcard_profiles(spec: str) -> list[str]:
    """Expand `PROVIDER@*:MODEL` into concrete `PROVIDER@PROFILE:MODEL` specs in priority order."""
    parsed = parse_model_spec(spec)
    if not parsed.is_wildcard:
        return [spec]
    if parsed.provider == "openai-codex":
        raise ValueError("Choose a ChatGPT account explicitly with openai-codex@PROFILE:MODEL.")
    profiles = configured_profiles(parsed.provider)
    if not profiles:
        raise ValueError(
            f"No configured accounts for {parsed.provider}. "
            f"Add one with /login {parsed.provider}@PROFILE."
        )
    return [format_model_spec(parsed.provider, profile, parsed.model_id) for profile in profiles]


_ACCOUNT_ROTATION_MARKERS = (
    "rate_limit_error",
    "rate_limit_exceeded",
    "rate limit",
    "too many requests",
    "invalid_api_key",
    "authentication_error",
    "permission_error",
    "account_deactivated",
    "refresh_token_invalidated",
    "refresh_token_reused",
    "refresh_token_expired",
    "invalid_grant",
)


def _is_mcp_error(error: BaseException) -> bool:
    """Whether `error` or its cause came from an MCP server/client, not the model provider."""
    from pcode.mcp_errors import OAUTH_PACKAGES

    mcp_pkgs = ("mcp", "fastmcp", "pydantic_ai.mcp", "pcode.mcp", *OAUTH_PACKAGES)
    cur: BaseException | None = error
    for _ in range(8):
        if cur is None:
            break
        module = type(cur).__module__
        if any(module == pkg or module.startswith(f"{pkg}.") for pkg in mcp_pkgs):
            return True
        cur = cur.__cause__
    return False


def should_rotate_account(error: BaseException) -> bool:
    """Whether `error` warrants rotating to the next account profile for the same provider.

    Rotates on rate-limit (429), usage/quota exhaustion, and auth/credential
    failures (401/403, refresh failure, LoginError). Never rotates on local
    budget limits, MCP errors, cancellations, or malformed 400 requests.
    """
    import asyncio

    from pydantic_ai.exceptions import UsageLimitExceeded

    from pcode.sessions import SessionError

    if isinstance(
        error,
        (asyncio.CancelledError, KeyboardInterrupt, SystemExit, UsageLimitExceeded, SessionError),
    ):
        return False
    if _is_mcp_error(error):
        return False
    if isinstance(error, LoginError):
        return True
    if quota_exhausted(error):
        return True
    detail = error_details(error)
    while detail:
        status = detail.get("status")
        if status in (401, 403, 429):
            return True
        name = detail.get("type", "")
        if name in {
            "CredentialsRefreshError",
            "RefreshError",
            "AuthenticationError",
            "PermissionDeniedError",
            "RateLimitError",
            "ModelRateLimitError",
            "LoginError",
        }:
            return True
        text = " ".join(
            str(detail.get(key, ""))
            for key in ("provider_code", "provider_type", "provider_message", "message")
        ).lower()
        if any(marker in text for marker in _ACCOUNT_ROTATION_MARKERS):
            return True
        detail = detail.get("cause", detail.get("context", {}))
    return False
