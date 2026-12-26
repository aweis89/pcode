"""`pcode --profile-auth` actions for a profile's providers, MCP servers and environment.

Pcode.app's Settings pane drives these the way it drives provider sign-in:
one JSON line on stdout, errors on stderr with a nonzero exit. Secret values
arrive on stdin only and are never printed.
"""

from __future__ import annotations

import asyncio
import json
import sys
from typing import Any

from pcode.profiles import ResolvedProfile


def _print(payload: dict) -> int:
    print(json.dumps(payload, separators=(",", ":")))
    return 0


def _fail(message: str, code: int = 1) -> int:
    print(message, file=sys.stderr, flush=True)
    return code


def _flag(args: list[str], name: str) -> tuple[str | None, list[str]]:
    """Take `--name VALUE` (or `--name=VALUE`) out of `args`."""
    rest: list[str] = []
    value: str | None = None
    index = 0
    while index < len(args):
        arg = args[index]
        if arg == name and index + 1 < len(args):
            value = args[index + 1]
            index += 2
            continue
        if arg.startswith(f"{name}="):
            value = arg.partition("=")[2]
        else:
            rest.append(arg)
        index += 1
    return value, rest


async def _signed_in(url: str) -> bool:
    from fastmcp.client.auth.oauth import TokenStorageAdapter

    from pcode.mcp_oauth import CredentialStore

    tokens = await TokenStorageAdapter(CredentialStore(), url.rstrip("/")).get_tokens()
    return tokens is not None


def _server_row(name: str, raw: Any, overrides: dict[str, bool]) -> dict:
    from pcode.mcp import _config, default_state

    on, source = default_state(raw, name, overrides)
    raw = raw if isinstance(raw, dict) else {}
    url = raw.get("url") if isinstance(raw.get("url"), str) else None
    oauth = raw.get("auth") == "oauth"
    signed_in: bool | None = None
    if oauth and url:
        # Sign-ins are keyed by the expanded URL, but only the URL as written is
        # printed: a `${VAR}` in it may be a secret.
        lookup = url
        try:
            lookup = _config(name, raw).url or url
        except ValueError:
            pass  # A `${VAR}` this profile doesn't set: check the URL as written.
        try:
            signed_in = asyncio.run(_signed_in(lookup))
        except Exception:
            signed_in = None
    description = raw.get("description")
    return {
        "name": name,
        "transport": "stdio" if raw.get("command") else "http",
        "url": url,
        "oauth": oauth,
        "signed_in": signed_in,
        "default_on": on,
        "default_source": source,
        "description": description if isinstance(description, str) else None,
    }


def mcp_status(resolved: ResolvedProfile) -> int:
    from pcode.mcp import config_path, configured_servers, profile_defaults

    profile = resolved.profile
    error = None
    try:
        servers = configured_servers()
    except ValueError as exc:
        servers, error = {}, str(exc)
    overrides = profile_defaults(profile.id)
    return _print(
        {
            "profile_id": profile.id,
            "profile_name": profile.name,
            "is_default": profile.is_default,
            "config_path": str(config_path()),
            "error": error,
            "servers": [_server_row(name, raw, overrides) for name, raw in sorted(servers.items())],
        }
    )


def mcp_login(name: str) -> int:
    from pcode.mcp import MCPState, _config, configured_servers

    servers = configured_servers()
    if name not in servers:
        return _fail(f"Unknown MCP server '{name}'.", 2)
    if _config(name, servers[name]).auth != "oauth":
        return _fail(f"MCP server '{name}' does not use OAuth sign-in.", 2)

    async def sign_in():
        state = MCPState()
        try:
            await state.enable(name, interactive=True)
        finally:
            await state.aclose()

    print(f"Opening your browser to sign in to {name}…", flush=True)
    try:
        asyncio.run(sign_in())
    except Exception as error:
        from pcode.mcp_errors import error_message

        return _fail(error_message(error))
    print(f"Signed in to {name}.", flush=True)
    return 0


def mcp_logout(name: str) -> int:
    from pcode.mcp import MCPState

    asyncio.run(MCPState().forget(name))
    return 0


def mcp_default(resolved: ResolvedProfile, name: str, value: str) -> int:
    from pcode.mcp import save_default, save_profile_default

    if value not in ("on", "off", "inherit"):
        return _fail("Expected on, off or inherit.", 2)
    if resolved.profile.is_default:
        # Default's choice is mcp.json itself, so inheriting means "not on".
        save_default(name, value == "on", resolved.profile.id)
    else:
        save_profile_default(
            resolved.profile.id, name, None if value == "inherit" else value == "on"
        )
    return 0


def mcp_add(args: list[str]) -> int:
    from pcode.mcp import add_server

    client_id, args = _flag(args, "--client-id")
    secret_var, args = _flag(args, "--client-secret-var")
    description, args = _flag(args, "--description")
    oauth = "--oauth" in args
    args = [arg for arg in args if arg != "--oauth"]
    if len(args) != 2:
        return _fail(
            "Usage: mcp-add NAME URL [--oauth] [--client-id ID] [--client-secret-var VAR] "
            "[--description TEXT]",
            2,
        )
    add_server(
        args[0],
        args[1],
        oauth=oauth or bool(client_id),
        client_id=client_id,
        client_secret_var=secret_var,
        description=description,
    )
    return 0


def _read_secret() -> str:
    value = sys.stdin.read()
    # One trailing newline is the writer's line ending, not the value.
    for ending in ("\r\n", "\n"):
        if value.endswith(ending):
            value = value[: -len(ending)]
            break
    if not value:
        raise ValueError("No value given on standard input.")
    return value


def env_list(resolved: ResolvedProfile) -> int:
    from pcode import profile_secrets

    rows = profile_secrets.describe(resolved.profile.id)
    return _print(
        {
            "profile_id": resolved.profile.id,
            "profile_name": resolved.profile.name,
            "vars": [{"name": row["name"], "shell": row["shell"]} for row in rows],
        }
    )


def fallback_catalog(resolved: ResolvedProfile) -> int:
    """Available models, `/chain`s, and `/team`s for `resolved`, for Pcode.app's Settings."""
    from pcode.fallback_chains import list_chains
    from pcode.models import PROVIDERS, active_providers, latest_models, model_catalog
    from pcode.teams import list_teams

    providers = active_providers(None)
    if "grok" in providers:
        from pcode import grok_models

        grok_models.refresh()
    catalog = model_catalog(providers, None)
    # Put the newest version of each family first while still letting search
    # match older snapshots or aliases.
    latest = latest_models(catalog)
    latest_set = set(latest)
    ordered = [*latest, *(m for m in catalog if m not in latest_set)]
    chains = [{"name": name, "members": members} for name, members in list_chains().items()]
    teams = [
        {"name": team.name, "lead": team.lead, "worker": team.worker}
        for team in list_teams().values()
    ]
    return _print(
        {
            "profile_id": resolved.profile.id,
            "profile_name": resolved.profile.name,
            "chains": chains,
            "teams": teams,
            "models": ordered,
            "providers": dict(PROVIDERS),
        }
    )


def run(resolved: ResolvedProfile, action: str, args: list[str]) -> int | None:
    """Handle `action`, or return None when it isn't one of these."""
    from pcode import profile_secrets, provider_setup

    profile_id = resolved.profile.id
    try:
        if (code := provider_setup.run(resolved, action, args)) is not None:
            return code
        match action, args:
            case "mcp-status", []:
                return mcp_status(resolved)
            case "mcp-login", [name]:
                return mcp_login(name)
            case "mcp-logout", [name]:
                return mcp_logout(name)
            case "mcp-default", [name, value]:
                return mcp_default(resolved, name, value)
            case "mcp-add", _:
                return mcp_add(args)
            case "mcp-remove", [name]:
                from pcode.mcp import remove_server

                remove_server(name)
                return 0
            case "env-list", []:
                return env_list(resolved)
            case "env-set", [name] | [name, "--shell" | "--no-shell"]:
                # No flag keeps an existing variable's visibility (hidden if new).
                shell = None if len(args) == 1 else args[1] == "--shell"
                profile_secrets.set_variable(profile_id, name, _read_secret(), shell=shell)
                return 0
            case "env-unset", [name]:
                if not profile_secrets.unset_variable(profile_id, name):
                    return _fail(f"No variable named {name} in this profile.")
                return 0
            case "env-shell", [name, ("on" | "off") as value]:
                profile_secrets.set_shell(profile_id, name, value == "on")
                return 0
            case "fallback-catalog", []:
                return fallback_catalog(resolved)
            case "team-save", [name, lead, worker]:
                from pcode.teams import save_team

                save_team(name, lead, worker)
                return 0
            case "team-remove", [name]:
                from pcode.teams import remove_team

                if not remove_team(name):
                    return _fail(f"No model team named {name}.")
                return 0
    except ValueError as error:
        return _fail(str(error))
    except KeyboardInterrupt:
        return _fail("Cancelled.", 130)
    if action.startswith(("mcp-", "env-", "fallback-", "team-", "provider")):
        return _fail(f"Invalid arguments for {action}.", 2)
    return None
