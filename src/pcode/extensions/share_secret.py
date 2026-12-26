"""Tools for using a secret the model never sees.

`request_secret` opens a masked prompt for the user and returns only that the name
is available. Commands get the value through `shell(secrets=[...])`; a secret shared
for named hosts goes only through `secret_request`, which sends it from pcode itself.
The user can start it too, with `/secret NAME`. See `pcode.session_secrets`.
"""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import remote_profile, secret_http
from pcode.bridged_shell import MAX_WAIT_SECONDS
from pcode.extensions.notify import _is_side
from pcode.secret_sharing import SecretUnavailable, share

HTTP_DESCRIPTION = (
    "Send an HTTP request with a user-shared secret filled in by pcode, for secrets shared "
    "with specific hosts (`request_secret` with `hosts`)."
)


async def secret_request(
    url: str,
    method: Literal["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"] = "GET",
    headers: dict[str, str] | None = None,
    body: str = "",
    basic_auth: str = "",
    timeout: float = 30,
) -> str:
    """Send an HTTP request, writing `{{NAME}}` where a shared secret goes.

    pcode fills in the value, only for hosts the user approved for it. Redirects are
    returned, not followed.

    Args:
        url: Full https URL, without secrets in it.
        method: HTTP method.
        headers: e.g. {"Authorization": "Bearer {{API_KEY}}"}.
        body: Request body; values are escaped for JSON and form bodies.
        basic_auth: `user:password`, e.g. "{{API_KEY}}:".
        timeout: Seconds (max 270).
    """
    try:
        return await secret_http.send(
            method, url, headers=headers, body=body, basic_auth=basic_auth, timeout=timeout
        )
    except ValueError as error:
        raise ModelRetry(str(error)) from None


def setup(pcode) -> None:
    if remote_profile.active() is not None:
        return
    # Antigravity and Grok Build get these too, with a shell for commands that need a
    # secret (`pcode.bridged_shell`).
    pcode.bridge_to_acp = True
    # Prompts still open after a call had to return: what was asked for, and the asking.
    waiting: dict[tuple, asyncio.Task] = {}

    async def request_secret(
        ctx: RunContext,
        name: str,
        reason: str,
        hosts: list[str] | None = None,
        replace: bool = False,
    ) -> str:
        """Ask the user for a credential by masked prompt, never in chat.

        You get its name, not its value, to pass in `shell`'s `secrets`. For HTTP APIs
        prefer `hosts`: only `secret_request` can send it, and only there.

        Args:
            name: Environment variable name.
            reason: One line for the user.
            hosts: e.g. ["api.stripe.com"].
            replace: The current value is wrong or expired.
        """
        if _is_side(ctx):
            raise ToolFailed("Only the main conversation can ask the user for a secret.")
        from pcode.antigravity import unwrap

        try:
            keys = [secret_http.host_key(host) for host in hosts or ()]
            asked = (name, tuple(sorted(keys)), replace)
            task = waiting.pop(asked, None) or asyncio.create_task(
                share(
                    pcode.ui.share_secret,
                    pcode.ui.confirm,
                    name,
                    reason=reason,
                    commands=not keys,
                    hosts=keys,
                    replace_value=replace,
                )
            )
            # Their CLIs drop a call that waits on the user for long.
            limited = unwrap(getattr(ctx, "model", None)) is not None
            try:
                await asyncio.wait({task}, timeout=MAX_WAIT_SECONDS if limited else None)
            except asyncio.CancelledError:
                task.cancel()
                raise
            if not task.done():
                waiting[asked] = task
                # Answered or not, nobody may come back for it.
                task.add_done_callback(lambda done: done.cancelled() or done.exception())
                return (
                    f"The user hasn't answered yet and the prompt for {name} is still open. "
                    "Call request_secret again with the same arguments to keep waiting."
                )
            secret, note = task.result()
        except SecretUnavailable as error:
            raise ToolFailed(str(error)) from None
        except ValueError as error:
            raise ModelRetry(str(error)) from None
        how = []
        if secret.commands:
            how.append(f'pass secrets=["{name}"] to shell and use "${name}" in the command')
        if secret.hosts:
            how.append(
                f"write {{{{{name}}}}} in a secret_request to {', '.join(sorted(secret.hosts))} "
                f'(load the "{pcode.id}.http" capability if you don\'t have that tool)'
            )
        return " ".join(filter(None, [f"{name} is available: {'; or '.join(how)}.", note]))

    if not pcode.is_worker:
        # Offered from the start: a model that has to look for it asks in chat instead.
        pcode.add_capability(Capability(id=pcode.id, tools=[Tool(request_secret, takes_ctx=True)]))
    pcode.add_capability(
        Capability(
            id=f"{pcode.id}.http",
            tools=[Tool(secret_request, takes_ctx=False)],
            description=HTTP_DESCRIPTION,
            defer_loading=True,
        )
    )
