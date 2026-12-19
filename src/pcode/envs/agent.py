"""`pcode env-agent`: the small helpers pcode runs inside an environment.

- `bridge SOCKET|HOST_ID`: joins this process's stdin and stdout to a session
  host's Unix socket, waiting for the host to listen. Run over the provider's
  transport (ssh), it is the terminal's channel to the host: nothing listens
  on a network port, and the transport's own authentication guards it.
- `install-auth`: writes the model logins read from stdin (`pcode.envs.auth`)
  where pcode and the provider CLIs look for them, readable by this user alone.
- `spawn --spawn-only=MODE ARGS...`: starts a host as `pcode --host` with
  those arguments does, with the logins' variables in its environment, and
  prints where it is (`pcode.app_spawn`).
- `idle-watch MINUTES`: stays running, and powers the machine off once no
  session host has been working, waiting on its user, or attached, and nobody
  has had an interactive login, for MINUTES. Only for machines whose
  provider stops rather than deletes on power-off (`Capabilities.idle_stop`).

Imports stay light: a bridge starts on every attach.
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import subprocess
import sys
import time
from pathlib import Path

# Everything pcode keeps in an environment, under its home.
ROOT = ".pcode-env"
AUTH_FILE = "auth.json"
CHUNK = 1 << 16


def root() -> Path:
    path = Path.home() / ROOT
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    if command == "bridge" and len(args) == 1:
        return asyncio.run(bridge(_socket(args[0])))
    if command == "install-auth" and not args:
        return install_auth(json.loads(sys.stdin.buffer.read() or b"{}"))
    if command == "spawn":
        return spawn(args)
    if command == "idle-watch" and len(args) == 1:
        return idle_watch(float(args[0]))
    if command == "ensure-idle-watch" and len(args) == 1:
        return ensure_idle_watch(float(args[0]))
    print(
        "usage: pcode env-agent bridge SOCKET|HOST_ID | install-auth | spawn ARGS... | "
        "idle-watch MINUTES | ensure-idle-watch MINUTES",
        file=sys.stderr,
    )
    return 2


# The channel


def _socket(target: str) -> Path:
    if "/" in target:
        return Path(target)
    from pcode.host_protocol import socket_path

    return socket_path(target)


async def bridge(socket: Path, wait: float = 120.0) -> int:
    deadline = time.monotonic() + wait
    while True:
        try:
            reader, writer = await asyncio.open_unix_connection(str(socket))
            break
        except (FileNotFoundError, ConnectionRefusedError) as error:
            # The host is still starting (worktree setup can take a while).
            if time.monotonic() > deadline:
                print(f"No session host at {socket}: {error}", file=sys.stderr)
                return 1
            await asyncio.sleep(0.1)
    loop = asyncio.get_running_loop()
    stdin = asyncio.StreamReader(limit=CHUNK)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin.buffer)
    transport, protocol = await loop.connect_write_pipe(
        asyncio.streams.FlowControlMixin, sys.stdout.buffer
    )
    stdout = asyncio.StreamWriter(transport, protocol, None, loop)

    async def pump(source: asyncio.StreamReader, target: asyncio.StreamWriter) -> None:
        try:
            while chunk := await source.read(CHUNK):
                target.write(chunk)
                await target.drain()
        except ConnectionError, OSError:
            pass

    # Either side ending ends the channel: the terminal detached, or the host went.
    tasks = {asyncio.create_task(pump(stdin, writer)), asyncio.create_task(pump(reader, stdout))}
    await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    for task in tasks:
        task.cancel()
    writer.close()
    return 0


# Logins


def install_auth(payload: dict) -> int:
    home = Path.home().resolve()
    env = payload.get("env") or {}
    files = payload.get("files") or {}
    for relative, encoded in files.items():
        target = (home / relative).resolve()
        if not target.is_relative_to(home) or target == home:
            print(f"Refusing to write {relative}", file=sys.stderr)
            return 1
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        _write_private(target, base64.b64decode(encoded))
    existing = load_auth_env()
    existing.update({str(key): str(value) for key, value in env.items()})
    _write_private(root() / AUTH_FILE, json.dumps(existing).encode())
    return 0


def load_auth_env() -> dict[str, str]:
    try:
        data = json.loads((root() / AUTH_FILE).read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    return {str(k): str(v) for k, v in data.items()} if isinstance(data, dict) else {}


def _write_private(path: Path, data: bytes) -> None:
    partial = path.with_name(f".{path.name}.part")
    fd = os.open(partial, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "wb") as file:
        file.write(data)
    os.replace(partial, path)


# Starting a host


def spawn(args: list[str]) -> int:
    os.environ.update(load_auth_env())
    if not any(arg.startswith("--spawn-only") for arg in args):
        args = ["--spawn-only=skip", *args]
    sys.argv = ["pcode", "--host", *args]
    from pcode.cli import main as pcode_main

    pcode_main()
    return 0


# Stopping an idle machine


def busy_reason(entries, logins: int) -> str:
    """Why the machine is not idle, or "" when it is."""
    for entry in entries:
        if entry.state in ("starting", "working"):
            return f"session host {entry.id} is {entry.state}"
        if entry.waiting_for_user:
            return f"session host {entry.id} is waiting on its user"
        if entry.attached:
            return f"session host {entry.id} has a terminal attached"
        if entry.held:
            return f"session host {entry.id} is held: {entry.held}"
    if logins:
        return f"{logins} interactive login(s)"
    return ""


def _interactive_logins() -> int:
    try:
        output = subprocess.run(["who"], capture_output=True, text=True, timeout=10).stdout
    except OSError, subprocess.SubprocessError:
        return 0
    return len([line for line in output.splitlines() if line.strip()])


def idle_watch(minutes: float, every: float = 30.0) -> int:
    from pcode.host_protocol import list_hosts

    log = root() / "idle-watch.log"
    idle_since = time.monotonic()
    while True:
        try:
            reason = busy_reason(list_hosts(), _interactive_logins())
        except Exception as error:  # noqa: BLE001 - never stop on a misread.
            reason = f"could not read hosts: {error}"
        now = time.monotonic()
        if reason:
            idle_since = now
        elif now - idle_since >= minutes * 60:
            with log.open("a") as file:
                file.write(f"{time.ctime()}: idle for {minutes:g} minutes, powering off\n")
            for command in (["sudo", "-n", "shutdown", "-h", "now"], ["sudo", "-n", "poweroff"]):
                try:
                    if subprocess.run(command, timeout=60).returncode == 0:
                        return 0
                except OSError, subprocess.SubprocessError:
                    continue
            with log.open("a") as file:
                file.write(f"{time.ctime()}: could not power off (needs passwordless sudo)\n")
            return 1
        time.sleep(every)


def ensure_idle_watch(minutes: float) -> int:
    """Start `idle-watch` detached unless one runs already."""
    pidfile = root() / "idle-watch.pid"
    try:
        pid = int(pidfile.read_text())
        os.kill(pid, 0)
        return 0
    except OSError, ValueError:
        pass
    process = subprocess.Popen(
        [
            sys.executable,
            "-c",
            "import sys; from pcode.envs.agent import main; sys.exit(main(sys.argv[1:]))",
            "idle-watch",
            str(minutes),
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    pidfile.write_text(str(process.pid))
    return 0
