"""`ssh`: a Linux machine you can already reach with OpenSSH.

pcode does not create, start or stop it; it only runs commands there. Every
command shares one multiplexed connection (`ControlMaster`), so after the
first, a command costs a round trip rather than a handshake. Host keys are
checked as `ssh` normally checks them.

The `gce` kind is this transport with a Compute Engine lifecycle around it
(`pcode.envs.gce`): subclasses supply `ssh_target` and `ssh_options`.
"""

from __future__ import annotations

import asyncio
import hashlib
import shlex
from collections.abc import Sequence
from pathlib import Path

from pcode.envs.base import (
    Capabilities,
    EnvError,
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
        host = str(self.config["host"])
        if host.startswith("-"):
            raise EnvError(f"{host!r} is not an ssh destination.")
        return host

    def ssh_options(self) -> list[str]:
        options: list[str] = []
        if port := self.config.get("port"):
            options += ["-p", str(port)]
        if identity := self.config.get("identity_file"):
            options += ["-i", str(Path(identity).expanduser())]
        for option in self.setting("ssh_options") or ():
            options += ["-o", str(option)]
        return options

    def _control_options(self, master: bool = False) -> list[str]:
        # One master per environment name and target, named by hash to stay short.
        key = hashlib.sha256(f"{self.kind}:{self.name}:{self.ssh_target()}".encode()).hexdigest()
        return [
            "-o",
            # Commands use the master when it is up and connect on their own
            # when not; only `connect` starts one, with nothing attached to its
            # output. A master started by a command (`auto`) would keep that
            # command's stderr pipe open, and its caller would wait 10 minutes.
            f"ControlMaster={'yes' if master else 'no'}",
            "-o",
            f"ControlPath={control_dir() / key[:16]}",
            "-o",
            "ControlPersist=600",
            "-o",
            # Half a minute to notice a dead link, after the laptop wakes say; the
            # terminal reconnects then.
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=3",
        ]

    def check_command(self) -> list[str]:
        """Whether the shared connection is up, by exit status."""
        # Not `ControlMaster=yes`: ssh then skips `-O` and logs in instead, which succeeds
        # without a shared connection and leaves a session open there.
        options = [*self._control_options(), *self.ssh_options()]
        return ["ssh", *options, "-O", "check", self.ssh_target()]

    async def connect(self) -> None:
        """Start the shared connection if it is not up; commands work without it."""
        check = await asyncio.create_subprocess_exec(
            *self.check_command(),
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
        )
        if await check.wait() == 0:
            return
        from pcode.envs.bootstrap import log_path

        with open(log_path(self), "ab") as log:
            master = await asyncio.create_subprocess_exec(
                "ssh",
                *self._control_options(master=True),
                *self.ssh_options(),
                "-f",
                "-N",
                "-o",
                "BatchMode=yes",
                self.ssh_target(),
                stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.DEVNULL,
                stderr=log,
                start_new_session=True,
            )
        try:
            # `-f` returns once authenticated; the master stays in the background.
            await asyncio.wait_for(master.wait(), 120)
        except TimeoutError:
            master.kill()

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
