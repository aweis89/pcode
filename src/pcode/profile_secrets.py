"""Per-profile environment variables and secrets, so a profile needs no direnv.

Each profile keeps `<config_dir>/profiles/<id>/env.json` (owner-only, inside
the directory the sandbox already denies). At startup `apply()` copies its
values into the process environment, where provider API keys, the model
picker and `${VAR}` in `mcp.json` find them like any other variable.

What the agent's commands see is separate. A variable is hidden from them
unless it is marked `shell`: its name goes on the shell's denied list, and
`agy` and `run_unsandboxed` drop it too. Stdio MCP servers already start from
a short whitelist, so they get a value only when `mcp.json` names it. This
covers commands the model starts; user-owned scripts pcode runs itself (the
worktree setup script, git hooks) inherit the whole environment. With the
sandbox off, a command can read `env.json` directly.

The environment wins over a profile: a variable already set (by the shell,
or a directory's `.envrc` through `direnv exec`) is left alone, because it is
the more specific choice. Two markers record what this process added, so a
child that resolves to another profile removes the first one's values
instead of inheriting them.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import tempfile
from collections.abc import Iterable, Mapping, MutableMapping
from dataclasses import dataclass
from pathlib import Path

NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,127}\Z")
# Names this process set from a profile, each with a fingerprint of its value.
APPLIED_ENV = "PCODE_PROFILE_ENV_APPLIED"
# The applied names that commands the agent runs must not see.
HIDDEN_ENV = "PCODE_PROFILE_ENV_HIDDEN"
# Browser Fill is user-initiated. Do not hand an already unlocked vault or
# unattended login to commands started by the model. This is not a sandbox.
VAULT_ENV_PATTERNS = (
    "BW_SESSION",
    "BW_PASSWORD",
    "BW_CLIENTSECRET",
    "OP_SESSION",
    "OP_SESSION_*",
    "OP_SERVICE_ACCOUNT_TOKEN",
    "OP_CONNECT_TOKEN",
)
# Variables the OS, the shell or pcode itself own; a profile must not replace them.
RESERVED = frozenset(
    {"PATH", "HOME", "USER", "LOGNAME", "SHELL", "PWD", "OLDPWD", "TMPDIR", "TERM", "LANG"}
)
RESERVED_PREFIXES = ("PCODE_", "DYLD_", "LD_", "DIRENV_", "XDG_")


@dataclass(frozen=True)
class Variable:
    value: str
    # Whether commands the agent runs (its shell, `agy`) may see it.
    shell: bool = False


def check_name(name: str) -> str:
    if not NAME.fullmatch(name):
        raise ValueError(
            "Variable names start with a letter or underscore and contain only letters, "
            "digits and underscores."
        )
    if name in RESERVED or name.startswith(RESERVED_PREFIXES):
        raise ValueError(f"{name} is managed by the system or pcode and cannot be set here.")
    from pcode.profiles import CREDENTIAL_ENV_VARS

    if name in CREDENTIAL_ENV_VARS:
        raise ValueError(f"{name} is set by the profile itself and cannot be set here.")
    return name


def path(profile_id: str) -> Path:
    from pcode.profiles import profile_dir

    return profile_dir(profile_id) / "env.json"


def load(profile_id: str, *, strict: bool = False) -> dict[str, Variable]:
    """The profile's variables; a missing or (unless `strict`) unreadable file holds none.

    Writers load strictly: saving over a file that couldn't be read would
    silently drop every variable in it.
    """
    file = path(profile_id)
    try:
        data = json.loads(file.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except OSError, ValueError:
        if strict:
            raise ValueError(f"Cannot read {file}; fix or remove it first.") from None
        return {}
    raw = data.get("vars") if isinstance(data, dict) else None
    if not isinstance(raw, dict):
        if strict:
            raise ValueError(f"Unexpected contents in {file}; fix or remove it first.")
        return {}
    result = {}
    for name, entry in raw.items():
        if not isinstance(name, str) or not NAME.fullmatch(name) or not isinstance(entry, dict):
            continue
        value = entry.get("value")
        if isinstance(value, str):
            result[name] = Variable(value, shell=entry.get("shell") is True)
    return result


def _save(profile_id: str, variables: Mapping[str, Variable]) -> None:
    from pcode.profiles import ensure_private_dir

    target = path(profile_id)
    ensure_private_dir(target.parent)
    data = {
        "version": 1,
        "vars": {
            name: {"value": var.value, "shell": var.shell}
            for name, var in sorted(variables.items())
        },
    }
    name = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", dir=target.parent, delete=False, encoding="utf-8"
        ) as file:
            name = file.name
            # Restrict before any secret reaches the filesystem.
            os.chmod(file.fileno(), 0o600)
            json.dump(data, file, indent=2)
            file.write("\n")
        os.replace(name, target)
        name = None
    finally:
        if name is not None:
            os.unlink(name)


def _locked(profile_id: str):
    from filelock import FileLock

    from pcode.profiles import ensure_private_dir

    ensure_private_dir(path(profile_id).parent)
    return FileLock(f"{path(profile_id)}.lock", mode=0o600, timeout=5)


def set_variable(profile_id: str, name: str, value: str, *, shell: bool | None = None) -> None:
    """Add or replace a variable; `shell=None` keeps an existing one's visibility."""
    check_name(name)
    if "\0" in value:
        raise ValueError("Values cannot contain NUL characters.")
    with _locked(profile_id):
        variables = load(profile_id, strict=True)
        previous = variables.get(name)
        keep = previous.shell if previous is not None else False
        variables[name] = Variable(value, shell=keep if shell is None else shell)
        _save(profile_id, variables)


def unset_variable(profile_id: str, name: str) -> bool:
    with _locked(profile_id):
        variables = load(profile_id, strict=True)
        if variables.pop(name, None) is None:
            return False
        _save(profile_id, variables)
    return True


def set_shell(profile_id: str, name: str, shell: bool) -> None:
    with _locked(profile_id):
        variables = load(profile_id, strict=True)
        if name not in variables:
            raise ValueError(f"No variable named {name} in this profile.")
        variables[name] = Variable(variables[name].value, shell=shell)
        _save(profile_id, variables)


def _fingerprint(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()[:16]


def _names(raw: str) -> list[str]:
    return [name for name in raw.split(",") if name]


def _applied(env: Mapping[str, str]) -> dict[str, str]:
    applied = {}
    for item in _names(env.get(APPLIED_ENV, "")):
        name, _, fingerprint = item.partition(":")
        if name and fingerprint:
            applied[name] = fingerprint
    return applied


def withdraw(env: MutableMapping[str, str]) -> None:
    """Remove the variables an earlier `apply` added and that still hold its values."""
    for name, fingerprint in _applied(env).items():
        value = env.get(name)
        if value is not None and _fingerprint(value) == fingerprint:
            del env[name]
    env.pop(APPLIED_ENV, None)
    env.pop(HIDDEN_ENV, None)


def apply(profile_id: str, env: MutableMapping[str, str] | None = None) -> list[str]:
    """Replace any earlier profile's variables with `profile_id`'s. Returns names set."""
    target = os.environ if env is None else env
    withdraw(target)
    applied: list[str] = []
    hidden: list[str] = []
    for name, variable in load(profile_id).items():
        try:
            check_name(name)
        except ValueError:
            continue
        if name in target:
            continue  # The environment is more specific; see the module docstring.
        target[name] = variable.value
        applied.append(f"{name}:{_fingerprint(variable.value)}")
        if not variable.shell:
            hidden.append(name)
    if applied:
        target[APPLIED_ENV] = ",".join(applied)
    if hidden:
        target[HIDDEN_ENV] = ",".join(hidden)
    return [item.partition(":")[0] for item in applied]


def hidden_names(env: Mapping[str, str] | None = None) -> list[str]:
    """Profile variables in this environment that the agent's commands must not see."""
    return _names((os.environ if env is None else env).get(HIDDEN_ENV, ""))


def denied_names(env: Mapping[str, str] | None = None) -> list[str]:
    """Everything commands the agent runs must not see: hidden variables, the
    markers, whose value fingerprints would let a command test guesses offline, and
    direnv's own variables, which hold every value it loaded. With direnv support
    off those stay, because a command's own `direnv exec` needs them to switch."""
    from pcode import direnv_env

    source = os.environ if env is None else env
    names = [*hidden_names(source), APPLIED_ENV, HIDDEN_ENV]
    if direnv_env.enabled():
        names += [name for name in source if name.startswith("DIRENV_")]
    return names


def withheld_names(env: Mapping[str, str] | None = None) -> list[str]:
    """What a command must ask for by name (`inherited_secrets`), for agents that run
    their own shell and so can't ask."""
    from pcode import inherited_secrets

    return list(inherited_secrets.withheld(os.environ if env is None else env))


# Set for every command an agent runs, for the few pcode commands that are the user's to give.
AGENT_SHELL_ENV = "PCODE_AGENT_SHELL"


def command_env(
    env: Mapping[str, str] | None = None, *, extra_denied: Iterable[str] = ()
) -> dict[str, str]:
    """`env` (default: this process's) without hidden profile variables, vault secrets or LLM keys.

    For commands the agent starts outside its shell tool (`run_unsandboxed`,
    `agy`); the shell tool applies the same names through its denied list.
    """
    import fnmatch

    from pydantic_ai_harness.shell import LLM_API_KEY_ENV_PATTERNS

    source = os.environ if env is None else env
    hidden = set(denied_names(source))
    patterns = [*LLM_API_KEY_ENV_PATTERNS, *VAULT_ENV_PATTERNS, *extra_denied]
    allowed = {
        name: value
        for name, value in source.items()
        if name not in hidden
        and not any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns)
    }
    return {**allowed, AGENT_SHELL_ENV: "1"}


def describe(profile_id: str, env: Mapping[str, str] | None = None) -> list[dict]:
    """Names and visibility only, never values, for `/env list` and Settings."""
    source = os.environ if env is None else env
    applied = _applied(source)
    rows = []
    for name, variable in sorted(load(profile_id).items()):
        if name in applied:
            state = "active"
        elif name in source:
            state = "overridden"  # The environment (e.g. `.envrc`) set it first.
        else:
            state = "inactive"  # Added after this process started.
        rows.append({"name": name, "shell": variable.shell, "state": state})
    return rows
