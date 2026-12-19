"""`ssh`: a Linux machine you can already reach with OpenSSH.

pcode does not create, start or stop it; it only runs commands there. Every
command shares one multiplexed connection (`ControlMaster`), so after the
first, a command costs a round trip rather than a handshake. Host keys are
checked as `ssh` normally checks them.

The `gce` kind is this transport with a Compute Engine lifecycle around it
(`pcode.envs.gce`): subclasses supply `ssh_target` and `ssh_options`.
"""

from __future__ import annotations

import hashlib
import shlex
from collections.abc import Sequence
from pathlib import Path

from pcode.envs.base import (
    Capabilities,
    EnvironmentProvider,
    EnvStatus,
    Setting,
)


def control_dir() -> Path:
    """Where the shared connections' sockets live. Short: a socket path is capped at 104 bytes."""
    from pcode.jobs import _state_home

    directory = _state_home() / "pcode" / "ssh"
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    return directory


class SshProvider(EnvironmentProvider):
    kind = "ssh"
    description = "A Linux machine reachable with ssh"
    capabilities = Capabilities()
    settings = (
        Setting(
            "host",
            "ssh destination: [user@]host, or a Host alias from ~/.ssh/config",
            required=True,
        ),
        Setting("port", "ssh port", type=int),
        Setting("identity_file", "Private key to use"),
        Setting(
            "ssh_options", "Extra ssh -o options, e.g. ForwardAgent=yes", default=[], type=list
        ),
    )

    def ssh_target(self) -> str:
        return str(self.config["host"])

    def ssh_options(self) -> list[str]:
        options: list[str] = []
        if port := self.config.get("port"):
            options += ["-p", str(port)]
        if identity := self.config.get("identity_file"):
            options += ["-i", str(Path(identity).expanduser())]
        for option in self.setting("ssh_options") or ():
            options += ["-o", str(option)]
        return options

    def _control_options(self) -> list[str]:
        # One master per environment name and target, named by hash to stay short.
        key = hashlib.sha256(f"{self.kind}:{self.name}:{self.ssh_target()}".encode()).hexdigest()
        return [
            "-o",
            "ControlMaster=auto",
            "-o",
            f"ControlPath={control_dir() / key[:16]}",
            "-o",
            "ControlPersist=600",
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=4",
        ]

    def command(self, argv: Sequence[str], *, tty: bool = False) -> list[str]:
        mode = ["-t"] if tty else ["-T", "-o", "BatchMode=yes"]
        # ssh hands the remote side one string for its login shell to run.
        return [
            "ssh",
            *mode,
            *self._control_options(),
            *self.ssh_options(),
            self.ssh_target(),
            "--",
            shlex.join(argv),
        ]

    async def status(self) -> EnvStatus:
        result = await self.run(["true"], check=False, timeout=30)
        return EnvStatus.RUNNING if result.returncode == 0 else EnvStatus.UNREACHABLE

    def describe(self) -> list[str]:
        return [f"ssh {self.ssh_target()}", *super().describe()]
