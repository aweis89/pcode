"""What an MCP failure was, and how to say so without repeating what a server sent."""

import re
import sys

# Packages whose exceptions mean the OAuth flow itself failed.
OAUTH_PACKAGES = ("mcp.client.auth", "fastmcp.client.auth", "pcode.mcp_oauth")


def _from_packages(packages: tuple[str, ...]):
    def raised_there(error: BaseException) -> bool:
        module = type(error).__module__
        return any(module == pkg or module.startswith(f"{pkg}.") for pkg in packages)

    return raised_there


def find_cause(error: BaseException, kind) -> BaseException | None:
    """The first error in the chain that is a `kind`, or that `kind(error)` accepts."""
    matches = kind if not isinstance(kind, type) else lambda current: isinstance(current, kind)
    seen: set[int] = set()
    pending = [error]
    while pending:
        current = pending.pop()
        if current is None or id(current) in seen:
            continue
        seen.add(id(current))
        if matches(current):
            return current
        pending.extend([current.__cause__, current.__context__])
        pending.extend(getattr(current, "exceptions", ()))
    return None


def auth_failure(error: BaseException) -> BaseException | None:
    """The OAuth failure behind `error`, if that is what it was."""
    return find_cause(error, _from_packages(OAUTH_PACKAGES))


def registration_message(error: BaseException) -> str | None:
    """Only expose a status code, never the SDK's response text or wrapper."""
    if "mcp.client.auth.exceptions" not in sys.modules:
        return None  # Keep non-MCP errors from importing the SDK.
    from mcp.client.auth.exceptions import OAuthRegistrationError

    from pcode.mcp import config_path

    failure = find_cause(error, OAuthRegistrationError)
    if failure is None:
        return None
    match = re.match(r"Registration failed: ([45][0-9]{2})\b", str(failure))
    status = match[1] if match else None
    if status == "403":
        if getattr(failure, "is_figma", False):
            return (
                "Figma refused OAuth client registration (HTTP 403). Ask your Figma account "
                "team to approve Pcode for remote MCP access or use the desktop server "
                "(see docs: MCP > Figma)."
            )
        return (
            "OAuth client registration forbidden (HTTP 403). Check whether the service "
            "must approve Pcode or issue a pre-registered `client_id` before sign-in."
        )
    code = f" (HTTP {status})" if status else ""
    return (
        f"MCP OAuth client registration failed{code}. Check whether the service requires "
        "client approval or a pre-registered client. If issued, add `client_id` and "
        f"`client_secret` to its entry in {config_path()} (docs: MCP > Pre-registered clients), "
        "then `/mcp disable NAME` and `/mcp enable NAME`."
    )


def error_message(error: BaseException) -> str:
    """Show redacted MCP causes, not model/provider troubleshooting advice."""
    from pcode.diagnostics import error_details

    if message := registration_message(error):
        return message
    detail = error_details(error)
    messages = []
    while detail:
        message = " ".join(str(detail.get("message", "")).split())
        summary = detail["type"] + (f": {message}" if message else "")
        if summary not in messages:
            messages.append(summary)
        detail = detail.get("cause", detail.get("context", {}))
    return (
        "MCP connection or sign-in failed. "
        + " Caused by: ".join(messages)[:2000]
        + " Check the MCP server configuration, authentication, and connectivity."
    )
