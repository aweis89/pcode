"""`local`: a directory on this machine standing in for a remote home.

Commands run here with `HOME` set to the directory and pcode's own location
variables cleared, so the host keeps its state, sessions and logins there as
it would on another machine, and the terminal reaches it only through the
bridge and the mirror. Useful for trying an environment setup, and for testing
the remote path end to end; it isolates nothing.
"""

from __future__ import annotations

import shutil
from collections.abc import Sequence
from pathlib import Path

from pcode.envs.base import Capabilities, EnvironmentProvider, EnvStatus, Setting

# Location variables a command must not inherit, or the "remote" pcode would
# share this machine's state directories with the terminal.
_CLEARED = (
    "XDG_CONFIG_HOME",
    "XDG_STATE_HOME",
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "PCODE_CONFIG_DIR",
    "PCODE_HOST_DIR",
    "PCODE_SESSION_DIR",
    "PCODE_HOST_LOG",
)


class LocalProvider(EnvironmentProvider):
    kind = "local"
    description = "A directory on this machine used as the environment's home (testing)"
    capabilities = Capabilities(provision=True)
    settings = (
        Setting("path", "The directory (keep it short: socket paths are capped)", required=True),
    )

    @property
    def home(self) -> Path:
        return Path(self.config["path"]).expanduser().absolute()

    def command(self, argv: Sequence[str], *, tty: bool = False) -> list[str]:
        cleared = [part for name in _CLEARED for part in ("-u", name)]
        return [
            "env",
            *cleared,
            f"HOME={self.home}",
            "sh",
            "-c",
            'cd "$HOME" && exec "$@"',
            "sh",
            *argv,
        ]

    async def status(self) -> EnvStatus:
        return EnvStatus.RUNNING if self.home.is_dir() else EnvStatus.MISSING

    async def create(self) -> None:
        self.home.mkdir(parents=True, exist_ok=True, mode=0o700)

    async def destroy(self) -> None:
        shutil.rmtree(self.home, ignore_errors=True)
