"""1Password references (`op://vault/item/field`) in an MCP server's `env` and `headers`.

`mcp.json` holds only the reference. The `op` CLI reads the value when the server
connects, so enabling one that is never used asks 1Password for nothing.
"""

from __future__ import annotations

import asyncio
import contextlib
import re
from collections.abc import Mapping

# `op` may be waiting for the user to unlock 1Password.
READ_TIMEOUT = 60.0
# A whole value, or `op inject`'s form inside a longer one: `Bearer {{ op://a/b/c }}`.
_WHOLE = re.compile(r"op://\S.*")
_EMBEDDED = re.compile(r"\{\{\s*(op://[^{}]*[^{}\s])\s*\}\}")

# Every value read by this process, for `diagnostics.redact`: a library's error may quote one.
VALUES: set[str] = set()


class SecretReferenceError(RuntimeError):
    """A reference that could not be read. The message never holds a value."""


def references(text: str) -> list[str]:
    """The references `text` holds, in order."""
    if _WHOLE.fullmatch(text):
        return [text]
    return _EMBEDDED.findall(text)


def fill(values: Mapping[str, str], secrets: Mapping[str, str]) -> dict[str, str]:
    """`values` with each reference replaced by its value in `secrets`."""
    return {
        key: secrets[text]
        if _WHOLE.fullmatch(text)
        else _EMBEDDED.sub(lambda match: secrets[match[1]], text)
        for key, text in values.items()
    }


async def read(reference: str) -> str:
    try:
        process = await asyncio.create_subprocess_exec(
            "op",
            "read",
            "--no-newline",
            reference,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError:
        raise SecretReferenceError(
            f"Cannot read {reference}: the 1Password CLI (`op`) is not installed or not on PATH."
        ) from None
    try:
        async with asyncio.timeout(READ_TIMEOUT):
            output, problem = await process.communicate()
    except TimeoutError:
        raise SecretReferenceError(
            f"Cannot read {reference}: 1Password did not answer in {READ_TIMEOUT:.0f} seconds. "
            "Unlock it and try again."
        ) from None
    finally:
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                process.kill()
            await process.wait()
    if process.returncode:
        reason = " ".join(problem.decode(errors="replace").split())[:300]
        raise SecretReferenceError(
            f"Cannot read {reference} from 1Password: {reason or 'op failed'}"
        )
    try:
        value = output.decode()
    except UnicodeDecodeError:
        value = ""
    if not value or "\0" in value:
        raise SecretReferenceError(f"Cannot use {reference}: its value is empty or not text.")
    VALUES.add(value.strip())
    return value
