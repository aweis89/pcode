"""Unified named profiles: folders, provider logins, and browser identity.

Profiles live in `<config_dir>/profiles.json` so both Pcode.app and the CLI
share the exact same profile definitions, directory rules, and per-project
overrides.

Resolution order for a workspace:
1. Explicit per-project override (`project_overrides`) — may point at Default
   to opt a repo out of a parent folder rule.
2. Deepest matching directory across all profiles' `directories` lists
   (component-boundary safe, symlinks resolved).
3. `Default` profile (no credential env overrides; preserves standard global
   logins and `.envrc`).
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import MutableMapping
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

from pcode.preferences import config_dir

DEFAULT_PROFILE_ID = "00000000-0000-0000-0000-00000000D3FA"
DEFAULT_PROFILE_NAME = "Default"

PROFILE_ID_ENV = "PCODE_PROFILE_ID"
PROFILE_NAME_ENV = "PCODE_PROFILE_NAME"
ANTIGRAVITY_APP_DATA_DIR_ENV = "PCODE_ANTIGRAVITY_APP_DATA_DIR"

MCP_CREDENTIALS_ENV = "PCODE_MCP_CREDENTIALS_FILE"

CREDENTIAL_ENV_VARS = (
    "CLAUDE_CONFIG_DIR",
    "PCODE_CODEX_CREDENTIALS_FILE",
    "CODEX_HOME",
    ANTIGRAVITY_APP_DATA_DIR_ENV,
    MCP_CREDENTIALS_ENV,
)

# When agents may save a memory without asking (`pcode.memory`). The first is the default.
MEMORY_SAVING = ("always_ask", "ask_global", "auto")

AUTH_PROVIDERS = ("claude", "openai-codex", "antigravity")
# Logins kept by a CLI for the whole machine: a profile can start one, not remove it.
SHARED_LOGIN_PROVIDERS = ("grok", "google-cloud")
PROFILE_AUTH_COMMAND = "--profile-auth"


@dataclass
class Profile:
    """One named identity (folder rules and AI logins)."""

    id: str
    name: str
    directories: list[str] = field(default_factory=list)
    fallback_models: list[str] = field(default_factory=list)
    # Off: this profile's global memory is the one all profiles share. Default always shares.
    own_memory: bool = False
    memory_saving: str = MEMORY_SAVING[0]

    @property
    def is_default(self) -> bool:
        return self.id.upper() == DEFAULT_PROFILE_ID

    def to_dict(self) -> dict:
        data = {
            "id": self.id.upper(),
            "name": self.name,
            "directories": list(self.directories),
        }
        if self.fallback_models:
            data["fallback_models"] = list(self.fallback_models)
        if self.own_memory:
            data["own_memory"] = True
        if self.memory_saving != MEMORY_SAVING[0]:
            data["memory_saving"] = self.memory_saving
        return data

    @classmethod
    def from_dict(cls, data: object) -> Profile | None:
        if not isinstance(data, dict):
            return None
        raw_id = data.get("id")
        if not isinstance(raw_id, str) or not raw_id.strip():
            return None
        profile_id = raw_id.strip().upper()
        raw_name = data.get("name")
        name = raw_name.strip() if isinstance(raw_name, str) and raw_name.strip() else "Profile"
        raw_dirs = data.get("directories")
        directories: list[str] = []
        if isinstance(raw_dirs, list):
            for entry in raw_dirs:
                if isinstance(entry, str) and entry.strip():
                    directories.append(entry.strip())
        raw_fallbacks = data.get("fallback_models")
        fallback_models: list[str] = []
        if isinstance(raw_fallbacks, list):
            for entry in raw_fallbacks:
                if isinstance(entry, str) and entry.strip():
                    fallback_models.append(entry.strip())
        saving = data.get("memory_saving")
        if saving is not None and saving not in MEMORY_SAVING:
            saving = "always_ask"  # Written by a newer version: never save more freely than asked.
        return cls(
            id=profile_id,
            name=name,
            directories=directories,
            fallback_models=fallback_models,
            own_memory=data.get("own_memory") is True and profile_id != DEFAULT_PROFILE_ID,
            memory_saving=saving or MEMORY_SAVING[0],
        )


def default_profile() -> Profile:
    return Profile(
        id=DEFAULT_PROFILE_ID,
        name=DEFAULT_PROFILE_NAME,
        directories=[],
    )


@dataclass
class ProfilesConfig:
    """All configured profiles plus explicit per-project overrides."""

    profiles: list[Profile] = field(default_factory=lambda: [default_profile()])
    project_overrides: dict[str, str] = field(default_factory=dict)

    def __post_init__(self) -> None:
        self.normalize()

    def normalize(self) -> None:
        seen: set[str] = set()
        cleaned: list[Profile] = []
        for profile in self.profiles:
            pid = profile.id.upper()
            if pid in seen:
                continue
            seen.add(pid)
            profile.id = pid
            deduped_dirs: list[str] = []
            seen_dirs: set[Path] = set()
            for raw_dir in profile.directories:
                norm = _norm_path(raw_dir)
                if norm not in seen_dirs:
                    seen_dirs.add(norm)
                    deduped_dirs.append(raw_dir)
            profile.directories = deduped_dirs
            deduped_fallbacks: list[str] = []
            seen_fallbacks: set[str] = set()
            for raw_model in profile.fallback_models:
                cleaned_model = raw_model.strip()
                if cleaned_model and cleaned_model not in seen_fallbacks:
                    seen_fallbacks.add(cleaned_model)
                    deduped_fallbacks.append(cleaned_model)
            profile.fallback_models = deduped_fallbacks
            cleaned.append(profile)
        default_idx = next((i for i, p in enumerate(cleaned) if p.is_default), None)
        if default_idx is not None:
            existing = cleaned.pop(default_idx)
            cleaned.insert(0, existing)
        else:
            cleaned.insert(0, default_profile())
        self.profiles = cleaned
        valid_ids = {p.id for p in cleaned}
        self.project_overrides = {
            path: pid.upper()
            for path, pid in self.project_overrides.items()
            if isinstance(path, str)
            and path.strip()
            and isinstance(pid, str)
            and pid.upper() in valid_ids
        }

    def profile(self, profile_id: str | None) -> Profile | None:
        if not profile_id:
            return None
        target = profile_id.strip().upper()
        return next((p for p in self.profiles if p.id == target), None)

    @property
    def default(self) -> Profile:
        return self.profiles[0]

    def to_dict(self) -> dict:
        return {
            "profiles": [p.to_dict() for p in self.profiles],
            "project_overrides": dict(self.project_overrides),
        }

    @classmethod
    def from_dict(cls, data: object) -> ProfilesConfig:
        if not isinstance(data, dict):
            return cls()
        raw_profiles = data.get("profiles")
        profiles: list[Profile] = []
        if isinstance(raw_profiles, list):
            for entry in raw_profiles:
                parsed = Profile.from_dict(entry)
                if parsed is not None:
                    profiles.append(parsed)
        raw_overrides = data.get("project_overrides")
        overrides: dict[str, str] = {}
        if isinstance(raw_overrides, dict):
            for key, value in raw_overrides.items():
                if isinstance(key, str) and isinstance(value, str):
                    overrides[key] = value
        return cls(profiles=profiles, project_overrides=overrides)


@dataclass(frozen=True)
class ResolvedProfile:
    """The profile selected for a workspace and why it was selected."""

    profile: Profile
    source: Literal["override", "directory", "explicit", "default"]
    matched_directory: str | None = None


def profiles_path() -> Path:
    return config_dir() / "profiles.json"


def load_profiles(path: Path | None = None) -> ProfilesConfig:
    target = path if path is not None else profiles_path()
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return ProfilesConfig()
    return ProfilesConfig.from_dict(data)


def save_profiles(config: ProfilesConfig, path: Path | None = None) -> None:
    target = path if path is not None else profiles_path()
    config.normalize()
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp_name: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=target.parent, delete=False
        ) as file:
            tmp_name = file.name
            os.chmod(file.fileno(), 0o600)
            json.dump(config.to_dict(), file, indent=2)
            file.write("\n")
        os.replace(tmp_name, target)
        tmp_name = None
    finally:
        if tmp_name is not None:
            Path(tmp_name).unlink(missing_ok=True)


def _norm_path(raw: str | Path) -> Path:
    expanded = os.path.expanduser(str(raw))
    try:
        return Path(os.path.realpath(expanded))
    except OSError:
        return Path(expanded)


def _is_within(child: Path, parent: Path) -> bool:
    return child == parent or parent in child.parents


def _candidate_paths(workspace: Path) -> list[Path]:
    norm = _norm_path(workspace)
    candidates = [norm]
    try:
        from pcode.worktree import repo_scope

        scope = _norm_path(repo_scope(norm))
        if scope != norm:
            candidates.append(scope)
    except Exception:
        pass
    return candidates


def resolve_profile(
    workspace: Path | str | None = None,
    *,
    config: ProfilesConfig | None = None,
) -> ResolvedProfile:
    """Resolve the active profile for `workspace` (defaults to cwd)."""
    cfg = load_profiles() if config is None else config
    if not cfg.project_overrides and not any(p.directories for p in cfg.profiles):
        return ResolvedProfile(profile=cfg.default, source="default")
    target = Path(workspace) if workspace is not None else Path.cwd()
    candidates = _candidate_paths(target)

    # 1. Explicit per-project override (exact normalized path match).
    normalized_overrides = {_norm_path(k): v for k, v in cfg.project_overrides.items()}
    for candidate in candidates:
        override_id = normalized_overrides.get(candidate)
        if override_id is not None:
            matched = cfg.profile(override_id)
            if matched is not None:
                return ResolvedProfile(profile=matched, source="override")

    # 2. Deepest matching folder across all profiles' `directories`.
    best_depth = -1
    best_profile: Profile | None = None
    best_dir: str | None = None
    for profile in cfg.profiles:
        for raw_dir in profile.directories:
            norm_dir = _norm_path(raw_dir)
            depth = len(norm_dir.parts)
            if depth <= best_depth:
                continue
            if any(_is_within(candidate, norm_dir) for candidate in candidates):
                best_depth = depth
                best_profile = profile
                best_dir = raw_dir
    if best_profile is not None:
        return ResolvedProfile(profile=best_profile, source="directory", matched_directory=best_dir)

    return ResolvedProfile(profile=cfg.default, source="default")


_SAFE_PROFILE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}\Z")


def is_valid_profile_id(profile_id: str) -> bool:
    """Whether `profile_id` is a single safe directory name under `profiles/`."""
    return bool(_SAFE_PROFILE_ID.fullmatch(profile_id.strip()))


def profile_dir(profile_id: str) -> Path:
    """Per-profile credential directory under `<config_dir>/profiles/<id>/`."""
    cleaned = profile_id.strip()
    if not is_valid_profile_id(cleaned):
        raise ValueError(f"Invalid profile id: {profile_id!r}")
    return config_dir() / "profiles" / cleaned.lower()


def ensure_private_dir(path: Path) -> None:
    """Create `path` and any missing parents under `<config_dir>/profiles` with 0o700."""
    profiles_root = config_dir() / "profiles"
    if _is_within(path, profiles_root):
        profiles_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(profiles_root, 0o700)
        rel_parts = path.relative_to(profiles_root).parts
        cursor = profiles_root
        for part in rel_parts:
            cursor = cursor / part
            cursor.mkdir(exist_ok=True, mode=0o700)
            os.chmod(cursor, 0o700)
    else:
        path.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(path, 0o700)


def _points_into_profiles_dir(raw_value: str) -> bool:
    if not raw_value.strip():
        return False
    profiles_root = _norm_path(config_dir() / "profiles")
    return _is_within(_norm_path(raw_value), profiles_root)


class ProfileNotFoundError(ValueError):
    """Raised when an explicitly requested profile ID does not exist."""


def profile_env(profile: Profile) -> dict[str, str]:
    """Environment variables that scope provider logins to `profile`."""
    env = {
        PROFILE_ID_ENV: profile.id,
        PROFILE_NAME_ENV: profile.name,
    }
    if not profile.is_default:
        base = profile_dir(profile.id)
        env["CLAUDE_CONFIG_DIR"] = str(base / "claude")
        env["PCODE_CODEX_CREDENTIALS_FILE"] = str(base / "codex-credentials.json")
        env["CODEX_HOME"] = str(base / "codex")
        env[ANTIGRAVITY_APP_DATA_DIR_ENV] = str(base / "antigravity")
        env[MCP_CREDENTIALS_ENV] = str(base / "mcp-credentials.json")
    return env


def apply_profile_env(
    workspace: Path | str | None = None,
    *,
    profile_id: str | None = None,
    strict: bool = False,
    config: ProfilesConfig | None = None,
    env: MutableMapping[str, str] | None = None,
) -> ResolvedProfile:
    """Resolve and apply profile environment variables to `env` (default `os.environ`).

    Scrubs inherited credential env vars when switching from a non-default
    parent profile back to Default, or whenever a credential env var still
    points into `<config_dir>/profiles/`, so a child session never leaks
    another profile's login.
    """
    target_env = os.environ if env is None else env
    cfg = load_profiles() if config is None else config

    if profile_id is not None:
        found = cfg.profile(profile_id)
        if found is None:
            if strict:
                raise ProfileNotFoundError(f"Unknown profile: {profile_id}")
            resolved = ResolvedProfile(profile=cfg.default, source="default")
        else:
            resolved = ResolvedProfile(profile=found, source="explicit")
    else:
        resolved = resolve_profile(workspace, config=cfg)

    previous_id = target_env.get(PROFILE_ID_ENV, "").strip().upper()
    if resolved.profile.is_default:
        from_non_default = bool(previous_id and previous_id != DEFAULT_PROFILE_ID)
        for key in CREDENTIAL_ENV_VARS:
            if from_non_default or _points_into_profiles_dir(target_env.get(key, "")):
                target_env.pop(key, None)
        target_env[PROFILE_ID_ENV] = resolved.profile.id
        target_env[PROFILE_NAME_ENV] = resolved.profile.name
    else:
        for key, value in profile_env(resolved.profile).items():
            target_env[key] = value
    from pcode import profile_secrets

    # After the credential paths, and replacing any parent profile's variables.
    profile_secrets.apply(resolved.profile.id, target_env)
    return resolved


def active_profile_id(env: MutableMapping[str, str] | None = None) -> str:
    """The profile this process runs as (Default when none was applied)."""
    source = os.environ if env is None else env
    return source.get(PROFILE_ID_ENV, "").strip().upper() or DEFAULT_PROFILE_ID


def active_profile_name(env: MutableMapping[str, str] | None = None) -> str | None:
    """Name of the active non-default profile, or None when using Default."""
    source = os.environ if env is None else env
    pid = source.get(PROFILE_ID_ENV, "").strip().upper()
    if not pid or pid == DEFAULT_PROFILE_ID:
        return None
    name = source.get(PROFILE_NAME_ENV, "").strip()
    return name or None


def active_profile_fallback_models(
    env: MutableMapping[str, str] | None = None,
    *,
    config: ProfilesConfig | None = None,
) -> list[str]:
    """Ordered rate-limit backup models/chains configured for the active profile."""
    cfg = load_profiles() if config is None else config
    profile = cfg.profile(active_profile_id(env))
    if profile is None:
        return []
    return list(profile.fallback_models)


def set_profile_fallback_models(
    profile_id: str,
    models: list[str] | tuple[str, ...],
    *,
    path: Path | None = None,
) -> list[str]:
    """Validate and save rate-limit backup models/chains for `profile_id`."""
    from filelock import FileLock

    from pcode.fallback_chains import validate_model_member

    cleaned: list[str] = []
    seen: set[str] = set()
    for raw in models:
        member = validate_model_member(raw)
        if member not in seen:
            seen.add(member)
            cleaned.append(member)

    target = path if path is not None else profiles_path()
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with FileLock(str(target) + ".lock", timeout=5):
        cfg = load_profiles(target)
        profile = cfg.profile(profile_id)
        if profile is None:
            raise ProfileNotFoundError(f"Unknown profile: {profile_id}")
        profile.fallback_models = cleaned
        save_profiles(cfg, target)
    return cleaned


def delete_profile_data(profile_id: str) -> None:
    """Remove a non-default profile's credential directory from disk."""
    pid = profile_id.strip().upper()
    if not pid or pid == DEFAULT_PROFILE_ID:
        return
    shutil.rmtree(profile_dir(pid), ignore_errors=True)


# -- CLI fast-path for Pcode.app Settings (`pcode --profile-auth ...`) -------


def _claude_status() -> dict:
    from pcode.claude_sdk import LOGIN_ENV, cli_path
    from pcode.claude_sdk.login import auth_status
    from pcode.models import claude_sdk_installed

    if not claude_sdk_installed():
        return {"signed_in": False, "detail": "Claude CLI not installed", "can_sign_out": False}
    executable = cli_path()
    if executable is None:
        return {"signed_in": False, "detail": "Claude CLI not found", "can_sign_out": False}
    env = {**os.environ, **LOGIN_ENV}
    status = auth_status(executable, env)
    if status.get("loggedIn") is True:
        plan = status.get("subscriptionType")
        detail = f"{plan} plan" if plan else "Signed in"
        return {"signed_in": True, "detail": detail, "can_sign_out": True}
    return {"signed_in": False, "detail": "Not signed in", "can_sign_out": False}


def _codex_status(is_default: bool) -> dict:
    from pcode.codex_login import credentials_path, have_credentials

    if have_credentials(credentials_path()):
        return {"signed_in": True, "detail": "Signed in", "can_sign_out": True}
    if is_default:
        codex_home = Path(os.environ.get("CODEX_HOME") or (Path.home() / ".codex")).expanduser()
        if (codex_home / "auth.json").is_file():
            return {"signed_in": True, "detail": "Signed in (CLI)", "can_sign_out": False}
    return {"signed_in": False, "detail": "Not signed in", "can_sign_out": False}


def _antigravity_status(is_default: bool) -> dict:
    from pcode.antigravity import COMMAND

    if shutil.which(COMMAND) is None:
        return {
            "signed_in": False,
            "detail": "Antigravity CLI not installed",
            "can_sign_out": False,
        }
    if not is_default:
        app_dir = os.environ.get(ANTIGRAVITY_APP_DATA_DIR_ENV, "").strip()
        if not app_dir:
            return {"signed_in": False, "detail": "Not signed in", "can_sign_out": False}
        path = Path(app_dir)
        has_files = path.is_dir() and any(path.iterdir())
        return {
            "signed_in": has_files,
            "detail": "Signed in" if has_files else "Not signed in",
            "can_sign_out": has_files,
        }
    default_dir = Path.home() / ".gemini" / "antigravity-cli"
    has_files = default_dir.is_dir() and any(default_dir.iterdir())
    return {
        "signed_in": has_files,
        "detail": "Signed in" if has_files else "Not signed in",
        "can_sign_out": False,
    }


def provider_auth_statuses(is_default: bool) -> dict[str, dict]:
    return {
        "claude": _claude_status(),
        "openai-codex": _codex_status(is_default),
        "antigravity": _antigravity_status(is_default),
    }


def _parse_profile_flag(argv: list[str]) -> tuple[str | None, list[str]]:
    profile_id: str | None = None
    rest: list[str] = []
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--profile" and index + 1 < len(argv):
            profile_id = argv[index + 1]
            index += 2
            continue
        if arg.startswith("--profile="):
            profile_id = arg.partition("=")[2]
            index += 1
            continue
        rest.append(arg)
        index += 1
    return profile_id, rest


async def _run_profile_login(provider: str, is_default: bool) -> int:
    from pcode.auth import LoginError

    def notify(text: str) -> None:
        print(text, flush=True)

    try:
        if provider == "claude":
            from pcode.claude_sdk import LOGIN_ENV, MISSING_SDK, cli_path
            from pcode.claude_sdk.login import claude_login
            from pcode.models import claude_sdk_installed

            if not claude_sdk_installed():
                print(MISSING_SDK, file=sys.stderr, flush=True)
                return 1
            if not is_default:
                cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
                if cfg_dir:
                    ensure_private_dir(Path(cfg_dir))
            status = await claude_login(notify, cli_path(), extra_env=LOGIN_ENV)
            plan = status.get("subscriptionType")
            message = (
                f"Signed in to Claude Code ({plan} plan)." if plan else "Signed in to Claude Code."
            )
            notify(message)
            return 0
        if provider == "openai-codex":
            from pcode.codex_login import login as codex_login

            if not is_default:
                ensure_private_dir(profile_dir(os.environ.get(PROFILE_ID_ENV, "")))
            await codex_login(notify=notify)
            notify("Signed in to OpenAI Codex.")
            return 0
        if provider == "antigravity":
            from pcode.antigravity_login import antigravity_login

            if not is_default:
                app_dir = os.environ.get(ANTIGRAVITY_APP_DATA_DIR_ENV, "").strip()
                if app_dir:
                    ensure_private_dir(Path(app_dir))

            async def read_code() -> str | None:
                notify("PCODE_NEEDS_CODE")
                line = await asyncio.to_thread(sys.stdin.readline)
                code = line.strip()
                return code or None

            await antigravity_login(notify, read_code)
            notify("Signed in to Antigravity.")
            return 0
        if provider == "grok":
            from pcode.grok_login import grok_login

            await grok_login(notify)
            notify("Signed in to Grok Build.")
            return 0
        if provider == "google-cloud":
            from pcode.google_cloud_login import google_cloud_login

            await google_cloud_login(notify)
            notify("Signed in to Google Cloud.")
            return 0
    except LoginError as error:
        print(str(error), file=sys.stderr, flush=True)
        return 1
    except Exception:
        print(f"{provider} sign-in failed.", file=sys.stderr, flush=True)
        return 1
    print(f"Unknown provider: {provider}", file=sys.stderr, flush=True)
    return 2


def _run_profile_logout(provider: str, is_default: bool) -> int:
    if provider == "claude":
        from pcode.models import claude_sdk_installed

        if claude_sdk_installed():
            from pcode.claude_sdk import LOGIN_ENV, cli_path

            executable = cli_path()
            if executable is not None:
                subprocess.run(
                    [executable, "auth", "logout"],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    env={**os.environ, **LOGIN_ENV},
                )
        if not is_default:
            cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
            if cfg_dir:
                shutil.rmtree(cfg_dir, ignore_errors=True)
        return 0
    if provider == "openai-codex":
        from pcode.codex_login import credentials_path, delete_credentials

        delete_credentials(credentials_path())
        if not is_default:
            codex_home = os.environ.get("CODEX_HOME", "").strip()
            if codex_home:
                shutil.rmtree(codex_home, ignore_errors=True)
        return 0
    if provider == "antigravity":
        if not is_default:
            app_dir = os.environ.get(ANTIGRAVITY_APP_DATA_DIR_ENV, "").strip()
            if app_dir:
                shutil.rmtree(app_dir, ignore_errors=True)
        return 0
    print(f"Unknown provider: {provider}", file=sys.stderr, flush=True)
    return 2


def run_profile_auth_cli(argv: list[str]) -> int:
    """Fast-path CLI entry for `pcode --profile-auth <status|login|logout> ...`."""
    profile_id, args = _parse_profile_flag(argv)
    try:
        resolved = apply_profile_env(profile_id=profile_id, strict=profile_id is not None)
    except ProfileNotFoundError as error:
        print(str(error), file=sys.stderr)
        return 2
    action = args[0] if args else ""
    if action == "status":
        payload = {
            "profile_id": resolved.profile.id,
            "profile_name": resolved.profile.name,
            "providers": provider_auth_statuses(resolved.profile.is_default),
        }
        print(json.dumps(payload, separators=(",", ":")))
        return 0
    if (
        action == "login"
        and len(args) == 2
        and args[1] in (*AUTH_PROVIDERS, *SHARED_LOGIN_PROVIDERS)
    ):
        code = asyncio.run(_run_profile_login(args[1], resolved.profile.is_default))
        if code == 0:
            from pcode.provider_setup import ensure_default_model

            ensure_default_model(resolved, args[1])
        return code
    if action == "logout" and len(args) == 2 and args[1] in AUTH_PROVIDERS:
        return _run_profile_logout(args[1], resolved.profile.is_default)
    from pcode.profile_settings_cli import run

    if (code := run(resolved, action, args[1:])) is not None:
        return code
    print(
        f"Usage: pcode {PROFILE_AUTH_COMMAND} "
        "<status|login <provider>|logout <provider>|providers|provider-connect ID|"
        "provider-disconnect ID|provider-default MODEL|mcp-status|mcp-login NAME|"
        "mcp-logout NAME|mcp-default NAME on|off|inherit|mcp-add NAME URL [...]|"
        "mcp-remove NAME|env-list|env-set NAME [--shell]|env-unset NAME|"
        "env-shell NAME on|off|fallback-catalog|team-save NAME LEAD WORKER|"
        "team-remove NAME> [--profile <id>]",
        file=sys.stderr,
    )
    return 2
