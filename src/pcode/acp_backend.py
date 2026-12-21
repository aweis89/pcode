"""What differs between the ACP agents pcode can front.

`pcode.antigravity` owns the parts every ACP agent shares: the turn, resume and
replay, steering, idle processes, bridged tools. It is handed one of these for
the rest: how the CLI starts and signs in, and where its dialect of ACP departs
from what that code reads. `AntigravityBackend` lives there; `GrokBackend` in
`pcode.grok`.
"""

from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.antigravity import Connection


class Translator:
    """One connection's incoming messages, rewritten to what `Connection` reads."""

    def incoming(self, message: dict) -> list[dict]:
        """The messages to handle in place of `message`, in order."""
        return [message]

    def busy(self) -> bool:
        """Whether the agent has work running that no open tool call shows."""
        return False


class AcpBackend:
    """One ACP agent CLI. Stateless: a connection's own state is its `Translator`'s."""

    # The provider prefix, also stamped on responses and naming the state files.
    system: str
    # What the user is told the agent is called.
    label: str
    # The executable, looked up on PATH.
    command: str
    # The process, as an error about it names it.
    process_name: str
    login_hint: str
    install_hint: str

    def argv(self) -> list[str]:
        """The command line that serves ACP on stdin and stdout."""
        raise NotImplementedError

    def env(self) -> dict[str, str]:
        raise NotImplementedError

    def translator(self) -> Translator:
        return Translator()

    def system_prompt_meta(self, initialized: dict, text: str) -> dict | None:
        """`session/new` `_meta` appending `text` to the system prompt, or None if it can't."""
        return None

    def phrase(self, text: str) -> str:
        """pcode's instructions, written for Antigravity, in this agent's terms."""
        return text

    def loads_repo_instructions(self) -> bool:
        """Whether the CLI reliably reads the repository's `AGENTS.md` itself."""
        return True

    async def steer(self, connection: Connection, session_id: str, blocks: list[dict]) -> bool:
        """Put `blocks` into the running turn; False to send them as a further prompt."""
        return False
