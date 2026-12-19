"""What an environment provider implements, and what every provider gets for free.

A provider subclass supplies:

- its lifecycle: `status`, and where the kind supports them `create`,
  `start`, `stop`, `destroy`, `snapshot` (declared in `capabilities`);
- `command(argv)`: the local argv that runs `argv` in the environment, with
  stdin and stdout connected. The command starts in the environment's home
  directory, which is where relative remote paths resolve.

From `command` alone the base class builds running a command (`run`), a
long-lived pipe to one (`open_pipe`), and `ensure_running`; bootstrapping and
attaching (`pcode.envs.bootstrap`) use nothing else, so a new transport (a
container, a Kubernetes pod, another cloud's VMs) is one small class.
"""

from __future__ import annotations

import asyncio
import enum
import os
import subprocess
import time
from abc import ABC, abstractmethod
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any, ClassVar


class EnvError(RuntimeError):
    """An environment could not do what was asked; the message says why."""

    # Fixed text and command output, shown as is.
    sanitized = True


class EnvStatus(enum.StrEnum):
    RUNNING = "running"
    STARTING = "starting"
    STOPPING = "stopping"
    STOPPED = "stopped"
    MISSING = "missing"
    UNREACHABLE = "unreachable"


@dataclass(frozen=True)
class Capabilities:
    """What a kind of environment can do besides running commands."""

    # `create` provisions the machine and `destroy` deletes it.
    provision: bool = False
    # `stop` ends the machine's compute and keeps its disk; `start` brings it back.
    suspend: bool = False
    # `snapshot` saves the disk, and `create` can start from one.
    snapshot: bool = False
    # The machine stops itself after idle minutes (`idle_stop_minutes`).
    idle_stop: bool = False


@dataclass(frozen=True)
class Setting:
    """One configuration key a kind accepts, for `pcode env add` and its help."""

    name: str
    help: str
    default: Any = None
    required: bool = False
    # How a command-line value is read: str, int, bool, or list (comma-separated).
    type: type = str


# Keys every kind accepts (see `pcode.envs.bootstrap`).
COMMON_SETTINGS = (
    Setting(
        "pcode_command",
        "Run this pcode in the environment instead of installing the local one "
        "(comma-separated argv)",
        type=list,
    ),
    Setting("extras", "pcode extras to install there", default=["claude"], type=list),
    Setting(
        "auth",
        "Model logins to copy there: provider names such as anthropic,openai,openai-codex "
        "(default: the session model's provider)",
        default=[],
        type=list,
    ),
)


@dataclass
class EnvironmentProvider(ABC):
    """One named environment of some kind, with its configuration.

    `state` is what the provider learned and wants kept between runs (an
    instance id, the login user); the registry saves it with the configuration.
    """

    kind: ClassVar[str]
    description: ClassVar[str] = ""
    capabilities: ClassVar[Capabilities] = Capabilities()
    settings: ClassVar[tuple[Setting, ...]] = ()

    name: str
    config: dict[str, Any] = field(default_factory=dict)
    state: dict[str, Any] = field(default_factory=dict)

    @classmethod
    async def complete_config(cls, config: dict[str, Any]) -> dict[str, Any]:
        """Fill in defaults found at `pcode env add` time (gcloud's project, say)."""
        return config

    def setting(self, key: str) -> Any:
        if key in self.config:
            return self.config[key]
        for setting in (*self.settings, *COMMON_SETTINGS):
            if setting.name == key:
                return setting.default
        raise KeyError(key)

    # Lifecycle. A kind without a capability keeps the refusing default.

    @abstractmethod
    async def status(self) -> EnvStatus: ...

    async def create(self) -> None:
        raise EnvError(f"A {self.kind} environment is not created by pcode; it already exists.")

    async def start(self) -> None:
        raise EnvError(f"A {self.kind} environment cannot be started by pcode.")

    async def stop(self) -> None:
        raise EnvError(f"A {self.kind} environment cannot be stopped by pcode.")

    async def destroy(self) -> None:
        raise EnvError(f"A {self.kind} environment is not deleted by pcode.")

    async def snapshot(self, label: str) -> str:
        raise EnvError(f"A {self.kind} environment has no snapshots.")

    def describe(self) -> list[str]:
        """Lines saying what the environment is, for `pcode env show`."""
        return [f"{key}: {value}" for key, value in sorted(self.config.items())]

    # Transport.

    @abstractmethod
    def command(self, argv: Sequence[str], *, tty: bool = False) -> list[str]:
        """The local argv that runs `argv` in the environment's home directory.

        `tty` asks for a terminal (an interactive login or shell); otherwise
        stdin and stdout carry bytes untouched.
        """

    # Built on the above.

    async def ensure_running(self, *, timeout: float = 300.0) -> None:
        """Start the environment if it is stopped, then wait until it runs commands."""
        status = await self.status()
        if status == EnvStatus.MISSING:
            raise EnvError(
                f"Environment {self.name} does not exist; run `pcode env create {self.name}`."
            )
        if status in (EnvStatus.STOPPED, EnvStatus.STOPPING):
            await self.start()
        deadline = time.monotonic() + timeout
        while True:
            result = await self.run(["true"], check=False, timeout=60)
            if result.returncode == 0:
                return
            if time.monotonic() > deadline:
                detail = result.stderr.decode(errors="replace").strip()
                raise EnvError(f"Environment {self.name} does not answer: {detail}")
            await asyncio.sleep(3)

    async def run(
        self,
        argv: Sequence[str],
        *,
        input: bytes | None = None,
        check: bool = True,
        timeout: float | None = None,
    ) -> subprocess.CompletedProcess:
        """Run `argv` in the environment and collect its output."""
        return await run_local(self.command(argv), input=input, check=check, timeout=timeout)

    async def open_pipe(self, argv: Sequence[str], *, limit: int) -> asyncio.subprocess.Process:
        """Start `argv` in the environment with its stdin and stdout as pipes (a channel)."""
        return await asyncio.create_subprocess_exec(
            *self.command(argv),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            limit=limit,
            # A Ctrl+C at the terminal is for the editor, not the transport.
            start_new_session=True,
        )


async def run_local(
    argv: Sequence[str],
    *,
    input: bytes | None = None,
    check: bool = True,
    timeout: float | None = None,
    env: Mapping[str, str] | None = None,
) -> subprocess.CompletedProcess:
    """Run a local command (a provider's CLI, or its transport) and collect its output."""
    try:
        process = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE if input is not None else asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env={**os.environ, **env} if env else None,
        )
    except FileNotFoundError as error:
        raise EnvError(f"{argv[0]} is not installed or not on PATH.") from error
    try:
        stdout, stderr = await asyncio.wait_for(process.communicate(input), timeout)
    except TimeoutError:
        process.kill()
        await process.wait()
        raise EnvError(f"`{_short(argv)}` took longer than {timeout:g}s.") from None
    result = subprocess.CompletedProcess(list(argv), process.returncode, stdout, stderr)
    if check and result.returncode != 0:
        detail = stderr.decode(errors="replace").strip() or stdout.decode(errors="replace").strip()
        raise EnvError(f"`{_short(argv)}` failed ({result.returncode}): {detail[-2000:]}")
    return result


def _short(argv: Sequence[str]) -> str:
    text = " ".join(argv)
    return text if len(text) <= 160 else text[:157] + "..."
