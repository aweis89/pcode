"""What is wrong with an MCP server: the one record its popover row, `/mcp list`,
the model's server list and the next enable all read."""

from collections import defaultdict
from dataclasses import dataclass, field
from typing import Any


@dataclass
class ServerStatus:
    """Blank while nothing is known to be wrong, whether the server is on or off."""

    # Why enabling it, or its latest connection, failed. Safe to show: fixed text
    # and exception types, nothing the server sent.
    error: str = ""
    # Its sign-in is missing, expired or revoked, which only the user can fix.
    needs_sign_in: bool = False
    # How the server refused the last sign-in, for the next enable to answer. Outlives
    # `clear`, so turning a server off and on again still signs in.
    challenge: Any = field(default=None, repr=False)

    def clear(self) -> None:
        self.error = ""
        self.needs_sign_in = False

    def signed_in(self) -> None:
        self.needs_sign_in = False
        self.challenge = None

    def failed(self, error: str) -> None:
        self.error = error
        self.needs_sign_in = False


def server_statuses() -> defaultdict[str, ServerStatus]:
    return defaultdict(ServerStatus)
