"""Tools for using a secret the model never sees.

`request_secret` opens a masked prompt for the user and returns only that the name
is available. Commands get the value through `shell(secrets=[...])`; a secret shared
for named hosts goes only through `secret_request`, which sends it from pcode itself.
The user can start it too, with `/secret NAME`. See `pcode.session_secrets`.
"""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import remote_profile, secret_http
from pcode.bridged_shell import MAX_WAIT_SECONDS
from pcode.extensions.notify import _is_side
from pcode.secret_sharing import SecretUnavailable, is_showing, share
from pcode.session_secrets import STORE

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


@dataclass
class _Asking:
    """One prompt, which outlives a call that had to return before it was answered."""

    task: asyncio.Task
    # The turn that opened it: a later one asks afresh rather than read an old answer.
    run: str | None
    waiters: int = 0

    def stale(self, run: str | None) -> bool:
        if not self.task.done():
            return False
        if self.run != run or self.task.cancelled():
            return True
        # Shared, but forgotten or replaced since.
        return self.task.exception() is None and (
            STORE.get(self.task.result()[0].name) is not self.task.result()[0]
        )

    async def wait(self, limit: float | None) -> bool:
        """Whether it was answered in time. Cancelling the last waiter closes the prompt."""
        self.waiters += 1
        try:
            done, _ = await asyncio.wait({self.task}, timeout=limit)
        except asyncio.CancelledError:
            if self.waiters == 1:
                self.task.cancel()
            raise
        finally:
            self.waiters -= 1
        return bool(done)


def _wait_limit(model) -> float | None:
    """Antigravity and Grok Build drop a call that waits on the user for long."""
    from pcode.antigravity import unwrap

    own_loop = any(unwrap(each) is not None for each in (model, *getattr(model, "models", ())))
    return MAX_WAIT_SECONDS if own_loop else None


def setup(pcode) -> None:
    if remote_profile.active() is not None:
        return
    # Antigravity and Grok Build get these too, with a shell for commands that need a
    # secret (`pcode.bridged_shell`).
    pcode.bridge_to_acp = True
    asking: dict[tuple, _Asking] = {}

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
        try:
            keys = [secret_http.host_key(host) for host in hosts or ()]
            key, run = (name, frozenset(keys), replace), getattr(ctx, "run_id", None)
            asked = asking.get(key)
            if asked is None or asked.stale(run):
                task = asyncio.create_task(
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
                # Answered or not, nobody may come back for it.
                task.add_done_callback(lambda done: done.cancelled() or done.exception())
                asked = asking[key] = _Asking(task, run)
            answered = await asked.wait(_wait_limit(getattr(ctx, "model", None)))
            if answered or asked.task.done():
                if asking.get(key) is asked and not asked.waiters:
                    del asking[key]
            elif is_showing(asked.task):
                return (
                    f"The user hasn't answered yet and the prompt for {name} is still open. "
                    "Call request_secret again with the same arguments to keep waiting."
                )
            else:
                if not asked.waiters:
                    asked.task.cancel()
                    asking.pop(key, None)
                return (
                    f"The user wasn't asked for {name} yet: another secret prompt is still open "
                    "in front of them. Call request_secret again to keep waiting."
                )
            secret, note = asked.task.result()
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
