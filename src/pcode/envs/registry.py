"""Kinds of environment, and the named environments the user configured.

Kinds come from pcode (`BUILTIN`) and from installed packages that declare an
entry point in the `pcode.env_providers` group naming an
`EnvironmentProvider` subclass:

    [project.entry-points."pcode.env_providers"]
    fly = "pcode_fly:FlyProvider"

Configured environments live in `envs.json` in pcode's config directory,
readable by this user alone: each has its kind, the settings it was given, and
the state its provider keeps (an instance id, a login user). No credentials are
stored there.
"""

from __future__ import annotations

import json
import os
import re
from importlib import import_module
from importlib.metadata import entry_points
from pathlib import Path

from pcode.envs.base import COMMON_SETTINGS, EnvError, EnvironmentProvider, Setting

ENTRY_POINT_GROUP = "pcode.env_providers"
BUILTIN = {
    "ssh": "pcode.envs.ssh:SshProvider",
    "gce": "pcode.envs.gce:GceProvider",
    "local": "pcode.envs.local:LocalProvider",
}
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,39}")


def _load(target: str) -> type[EnvironmentProvider]:
    module, _, attribute = target.partition(":")
    provider = getattr(import_module(module), attribute)
    if not (isinstance(provider, type) and issubclass(provider, EnvironmentProvider)):
        raise EnvError(f"{target} is not an EnvironmentProvider.")
    return provider


def kinds() -> dict[str, str]:
    """Every kind that can be configured, to where its class is (`module:Class`)."""
    found = dict(BUILTIN)
    for point in entry_points(group=ENTRY_POINT_GROUP):
        found.setdefault(point.name, point.value)
    return found


def provider_class(kind: str) -> type[EnvironmentProvider]:
    target = kinds().get(kind)
    if target is None:
        raise EnvError(f"Unknown environment kind {kind!r}; known: {', '.join(sorted(kinds()))}.")
    return _load(target)


def config_path() -> Path:
    from pcode.preferences import config_dir

    return config_dir() / "envs.json"


def _read() -> dict:
    try:
        data = json.loads(config_path().read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as error:
        raise EnvError(f"Cannot read {config_path()}: {error}") from error
    envs = data.get("envs") if isinstance(data, dict) else None
    return envs if isinstance(envs, dict) else {}


def _write(envs: dict) -> None:
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_name(f".{path.name}.part")
    fd = os.open(partial, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as file:
        json.dump({"envs": envs}, file, indent=2, sort_keys=True)
        file.write("\n")
    os.replace(partial, path)


def names() -> list[str]:
    return sorted(_read())


def load(name: str) -> EnvironmentProvider:
    record = _read().get(name)
    if not isinstance(record, dict):
        known = ", ".join(names()) or "none yet"
        raise EnvError(f"No environment named {name!r} (configured: {known}).")
    cls = provider_class(str(record.get("kind")))
    return cls(name, dict(record.get("config") or {}), dict(record.get("state") or {}))


def save(env: EnvironmentProvider, *, config: bool = False) -> None:
    """Write what the provider learned (`state`), and its settings when `config`.

    Long commands (an attach) save state when they end; settings changed
    meanwhile (`pcode env set`) are re-read, not overwritten.
    """
    import fcntl

    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path.with_name(".envs.lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        envs = _read()
        record = envs.get(env.name)
        if not isinstance(record, dict) or config:
            if not config and record is None:
                return  # Removed meanwhile.
            record = {"kind": env.kind, "config": env.config}
        record["state"] = env.state
        envs[env.name] = record
        _write(envs)


def add(name: str, kind: str, config: dict) -> EnvironmentProvider:
    if not NAME.fullmatch(name):
        raise EnvError("An environment name is lowercase letters, digits and dashes.")
    if name in _read():
        raise EnvError(f"Environment {name!r} already exists; remove it first.")
    cls = provider_class(kind)
    missing = [s.name for s in cls.settings if s.required and s.name not in config]
    if missing:
        raise EnvError(f"A {kind} environment needs: {', '.join(missing)}.")
    env = cls(name, config)
    save(env, config=True)
    return env


def remove(name: str) -> None:
    envs = _read()
    if envs.pop(name, None) is None:
        raise EnvError(f"No environment named {name!r}.")
    _write(envs)


def all_settings(cls: type[EnvironmentProvider]) -> tuple[Setting, ...]:
    return (*cls.settings, *COMMON_SETTINGS)


def parse_setting(cls: type[EnvironmentProvider], key: str, text: str):
    """`key=text` from the command line, typed by the kind's declared setting."""
    setting = next((s for s in all_settings(cls) if s.name == key), None)
    if setting is None:
        known = ", ".join(s.name for s in all_settings(cls))
        raise EnvError(f"A {cls.kind} environment has no setting {key!r}; known: {known}.")
    if setting.type is bool:
        lowered = text.strip().lower()
        if lowered not in ("true", "false", "yes", "no", "on", "off", "1", "0"):
            raise EnvError(f"{key} takes true or false.")
        return lowered in ("true", "yes", "on", "1")
    if setting.type is int:
        try:
            return int(text)
        except ValueError:
            raise EnvError(f"{key} takes a whole number.") from None
    if setting.type is list:
        return [part.strip() for part in text.split(",") if part.strip()]
    return text
