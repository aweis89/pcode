"""pcode's shell for Antigravity and Grok Build, only for commands that need a shared secret.

They run ordinary commands with their own terminal tool, which pcode can't give a
secret to or clean the output of. So `pcode.antigravity_tools` also offers pcode's
`shell` and the job tools that go with it, narrowed here: a call must name a secret,
and no wait outlasts the CLI's own limit on an MCP call.
"""

from __future__ import annotations

import json
import math
from contextvars import ContextVar

# `agy` gives up on an MCP call after three minutes.
MAX_WAIT_SECONDS = 150.0
# How much of that a call that waits first keeps for its action, so it isn't cut short.
ACT_SECONDS = 20.0
# When the bridged call running here arrived, by the event loop's clock: time it spent
# queued behind another call counts against the CLI's limit too.
CALL_ARRIVED: ContextVar[float | None] = ContextVar("bridged_call_arrived", default=None)
TOOLS = ("shell", "wait_for_job", "job_output", "stop_job")
# Offered with this one, so `/extensions off share_secret` removes them all, and a
# worker, which can't ask for a secret, can still use one.
OFFERED_WITH = "secret_request"
NARROWED = frozenset({*TOOLS, OFFERED_WITH})
# Those that wait, with how long when the call doesn't say.
WAITS = {"shell": MAX_WAIT_SECONDS, "wait_for_job": MAX_WAIT_SECONDS, OFFERED_WITH: 30.0}

SHELL_DESCRIPTION = """\
Run a shell command that needs a secret the user shared (`request_secret`).

Each name in `secrets` is an environment variable for this one command, e.g. \
`curl -H "Authorization: Bearer $API_KEY" ...`. Its value shows as `[secret:NAME]` in \
the output. Use your own terminal tool for every command that needs no secret; it can't \
see these values. Don't write a value to a file: your own tools would read it unhidden.

A command that outlasts `timeout` keeps running and returns a job id for `wait_for_job`.
"""
PROMPT_NOTE = (
    "When a task needs a password, token or key, never ask for it in chat or look for it in "
    "files: call `mcp_pcode_request_secret`, which asks the user with a masked prompt and "
    "gives you only its name. Then run the command that needs it with `mcp_pcode_shell` "
    "(`secrets=[NAME]`), or for a secret limited to hosts call `mcp_pcode_secret_request`. "
    "Your own terminal tool never has shared secrets."
)
WORKER_PROMPT_NOTE = (
    "If your task names a shared secret, run the command that needs it with "
    "`mcp_pcode_shell` (`secrets=[NAME]`), or `mcp_pcode_secret_request` when it is limited "
    "to hosts. Your own terminal tool never has shared secrets."
)


def narrow_schema(name: str, schema: dict) -> dict:
    """`schema` with `secrets` required for `shell`, and the shorter wait spelled out."""
    properties = schema.get("properties", {})
    if name == "shell" and "secrets" in properties:
        properties["secrets"] = {
            "type": "array",
            "items": {"type": "string"},
            "minItems": 1,
            "description": "Names from `request_secret` to set as environment variables.",
        }
        schema["required"] = [*schema.get("required", []), "secrets"]
    if "timeout" in properties:
        what = "Seconds" if name == OFFERED_WITH else "Seconds to wait before handing back a job"
        properties["timeout"]["description"] = f"{what} (max {MAX_WAIT_SECONDS:.0f})."
    return schema


def narrow_arguments(name: str, arguments: dict) -> dict:
    """The call as pcode's tool should get it. `RuntimeError` when it needs no secret."""
    if name == "shell" and not _names(arguments.get("secrets")):
        raise RuntimeError(
            "This shell is only for commands that use a shared secret (`secrets`). "
            "Run this one with your own terminal tool."
        )
    if name in WAITS:
        arguments["timeout"] = _seconds(arguments.get("timeout"), WAITS[name])
    return arguments


def _names(value: object) -> object:
    """`secrets` as pcode's tool reads it: models send a list as JSON text too."""
    if isinstance(value, str):
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def _seconds(value: object, default: float) -> float:
    if value is None:
        return default
    try:
        seconds = float(value)  # type: ignore[arg-type]
    except TypeError, ValueError:
        raise RuntimeError("`timeout` must be a number of seconds.") from None
    return min(seconds, MAX_WAIT_SECONDS) if math.isfinite(seconds) else default
