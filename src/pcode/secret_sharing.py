"""Asking the user to share a secret, for `request_secret` and `/secret`.

The prompt is a view call (`share_secret`) that takes and returns plain dicts, so
it crosses the host's socket to Pcode.app or an attached terminal unchanged.

Request: `name`, `reason`, `uses` (what it may be used for, in words), `can_save`,
`has_saved` (the profile already holds this name) and `token`, which
`dismiss_secret` takes to close a prompt nobody waits for any more.
Reply: `status` is `shared` (with `value` and `save`), `saved` (use the profile's),
`declined` or `unavailable`.
"""

from __future__ import annotations

import asyncio
import contextlib
import re
import secrets
from collections.abc import Awaitable, Callable, Iterable
from dataclasses import replace

from pcode import profile_secrets, remote_profile
from pcode.session_secrets import STORE, Secret, clean_value

Ask = Callable[[dict], Awaitable[dict | None]]
Confirm = Callable[..., Awaitable[bool]]

UNAVAILABLE = (
    "Nobody can be asked for a secret: no Pcode.app window or terminal is attached to this "
    "session, or it is controlled remotely."
)
# Strict enough that a token typed by mistake (a JWT has dots too) isn't taken for a host.
_HOST = re.compile(
    r"(?:localhost|(?:[a-z0-9-]{1,63}\.)+[a-z][a-z0-9-]{1,23}|\d+(?:\.\d+){3})(?::\d{1,5})?"
)
# Two prompts at once would leave the second unanswered (a pane shows one at a time).
_locks: dict[int, asyncio.Lock] = {}
# The task whose prompt is in front of the user now.
_showing: asyncio.Task | None = None


class SecretUnavailable(Exception):
    """The user wasn't asked, or said no. The message says which, for whoever asked."""


def _lock() -> asyncio.Lock:
    loop = id(asyncio.get_running_loop())
    return _locks.setdefault(loop, asyncio.Lock())


async def share(
    ask: Ask | None,
    confirm: Confirm | None,
    name: str,
    *,
    reason: str = "",
    commands: bool = False,
    hosts: Iterable[str] = (),
    replace_value: bool = False,
) -> tuple[Secret, str]:
    """Get `name` for these uses. Returns it with a note on saving, if there is one.

    Raises `ValueError` for a bad name or value and `SecretUnavailable` otherwise.
    """
    profile_secrets.check_name(name)
    hosts = frozenset(hosts)
    if remote_profile.active() is not None:
        raise SecretUnavailable(UNAVAILABLE)
    global _showing
    async with _lock():
        held = STORE.get(name)
        if held is not None and not replace_value and held.allows(commands=commands, hosts=hosts):
            return held, ""
        _showing = asyncio.current_task()
        try:
            if held is not None and not replace_value:
                return await _widen(confirm, held, reason, commands, hosts), ""
            return await _ask_value(ask, name, reason, commands, hosts)
        finally:
            _showing = None


def is_showing(task: asyncio.Task) -> bool:
    """Whether `task`'s prompt is the one on screen, not queued behind another."""
    return task is _showing


async def _widen(confirm, held: Secret, reason: str, commands: bool, hosts) -> Secret:
    wider = replace(held, commands=held.commands or commands, hosts=held.hosts | hosts)
    extra = replace(
        held, commands=commands and not held.commands, hosts=frozenset(hosts) - held.hosts
    )
    allowed = confirm is not None and await confirm(
        f"Use {held.name} for more?",
        reason or f"The agent wants to use {held.name} for something new.",
        f"Now: {held.uses()}. Adds: {extra.uses()}.",
        "Allow",
        "Deny",
    )
    if not allowed:
        raise SecretUnavailable(
            f"The user didn't allow {held.name} for {extra.uses()}. It still works for "
            f"{held.uses()}."
        )
    if STORE.get(held.name) is not held:
        raise SecretUnavailable(f"{held.name} was changed or forgotten meanwhile.")
    STORE.put(wider)
    return wider


async def _ask_value(ask, name: str, reason: str, commands: bool, hosts) -> tuple[Secret, str]:
    from pcode.profiles import active_profile_id

    if ask is None:
        raise SecretUnavailable(UNAVAILABLE)
    profile = active_profile_id()
    stored = profile_secrets.load(profile).get(name)
    if stored is not None and stored.shell and not commands:
        stored = None  # Every command can read that one, so it can't be kept to some hosts.
    draft = Secret(name, "", commands=commands, hosts=frozenset(hosts))
    answer = await ask(
        {
            "name": name,
            "reason": " ".join(reason.split()),
            "uses": draft.uses(),
            "can_save": True,
            "has_saved": stored is not None,
        }
    )
    status = (answer or {}).get("status")
    if status == "unavailable" or answer is None:
        raise SecretUnavailable(UNAVAILABLE)
    note = ""
    if status == "saved" and stored is not None:
        value = clean_value(stored.value)
    elif status == "shared" and isinstance(answer.get("value"), str):
        value = clean_value(answer["value"])
        if answer.get("save") is True:
            try:
                # One kept from commands must not take over an entry they can all read.
                shell = None if commands else False
                profile_secrets.set_variable(profile, name, value, shell=shell)
                note = "Saved to this profile."
            except (OSError, ValueError) as error:
                note = f"It could not be saved to the profile: {error}"
    else:
        raise SecretUnavailable(f"The user declined to share {name}.")
    secret = replace(draft, value=value)
    STORE.put(secret)
    return secret, note


async def ask_client(peer, request: dict) -> dict:
    """Put the request to one attached client (a `pcode.rpc.Peer`) and return its reply."""
    from pcode.rpc import RemoteError

    token = secrets.token_hex(16)
    try:
        return await peer.request("share_secret", {**request, "token": token})
    except asyncio.CancelledError:
        # Dropping an RPC future doesn't close the prompt on the other side.
        with contextlib.suppress(ConnectionError, RemoteError, TimeoutError):
            async with asyncio.timeout(1):
                await peer.request("dismiss_secret", token)
        raise
    except ConnectionError:
        return {"status": "unavailable"}
    except RemoteError:
        pass  # A client from before `share_secret`: its plain masked prompt still works.
    try:
        value = await peer.request(
            "read_secret",
            f"Share {request['name']} with the agent",
            "Value: ",
            f"{request['reason']}\nFor {request['uses']}. The model never sees the value.",
        )
    except ConnectionError, RemoteError:
        return {"status": "unavailable"}
    return {"status": "shared", "value": value} if value else {"status": "declined"}


def command_arguments() -> tuple[str, ...]:
    return tuple(f"forget {secret.name}" for secret in STORE.all())


async def run_command(view, argument: str) -> None:
    """`/secret`: share a value with the agent by name, list the names, or forget one."""
    from pcode.secret_http import host_key

    match argument.split():
        case []:
            for shared in STORE.all():
                view.note(f"{shared.name}: for {shared.uses()}")
            if not STORE.all():
                view.note("No shared secrets. Add one with /secret NAME.")
            return
        case ["forget", name]:
            if not STORE.forget(name):
                raise ValueError(f"No shared secret named {name}.")
            view.note(f"{name} forgotten. Commands already running keep their copy.")
            return
        case [name, *hosts]:
            # A value typed here would be in the prompt history: never echo it back.
            if not all(_HOST.fullmatch(host) for host in hosts):
                raise ValueError(
                    "Usage: /secret NAME [HOST ...]. The value is asked for next; "
                    "don't type it here."
                )
            keys = [host_key(host) for host in hosts]
            try:
                shared, note = await share(
                    view.share_secret,
                    view.confirm,
                    name,
                    commands=not keys,
                    hosts=keys,
                    replace_value=True,
                )
            except SecretUnavailable as error:
                view.note(str(error))
                return
            view.note(f"{name} shared for {shared.uses()}. {note}".rstrip())
