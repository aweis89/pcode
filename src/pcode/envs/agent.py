"""`pcode env-agent`: the small helpers pcode runs inside an environment.

- `bridge SOCKET|HOST_ID`: joins this process's stdin and stdout to a session
  host's Unix socket, waiting for the host to listen. Run over the provider's
  transport (ssh), it is the terminal's channel to the host: nothing listens
  on a network port, and the transport's own authentication guards it.
- `install-auth`: writes the model logins read from stdin (`pcode.envs.auth`)
  where pcode and the provider CLIs look for them, readable by this user alone.
- `receive-chatgpt-login`: saves the ChatGPT login read from stdin, made for this
  machine by `pcode env login NAME openai-codex`, under this machine's host ID.
- `login PROVIDER`: runs a model provider's own sign-in on this terminal.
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
    # The install made it first, or an older pcode did, open to the machine's other users.
    path.chmod(0o700)
    return path


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    if command == "bridge" and len(args) == 1:
        return asyncio.run(bridge(_socket(args[0])))
    if command == "install-auth" and not args:
        return install_auth(json.loads(sys.stdin.buffer.read() or b"{}"))
    if command == "receive-chatgpt-login" and not args:
        return receive_chatgpt_login()
    if command == "login" and len(args) == 1:
        return login(args[0])
    if command == "spawn":
        return spawn(args)
    if command == "idle-watch" and len(args) == 1:
        return idle_watch(float(args[0]))
    if command == "ensure-idle-watch" and len(args) == 1:
        return ensure_idle_watch(float(args[0]))
    print(
        "usage: pcode env-agent bridge SOCKET|HOST_ID | install-auth | "
        "receive-chatgpt-login | login PROVIDER | spawn ARGS... | "
        "idle-watch MINUTES | ensure-idle-watch MINUTES",
        file=sys.stderr,
    )
    return 2


def login(provider: str) -> int:
    if provider == "claude":
        from pcode.auth import LoginError
        from pcode.claude_sdk.cli import cli_path
        from pcode.claude_sdk.login import login_in_terminal

        try:
            return login_in_terminal(cli_path())
        except LoginError as error:
            print(error, file=sys.stderr)
            return 1
    from pcode.profiles import run_profile_auth_cli

    return run_profile_auth_cli(["login", provider])


def receive_chatgpt_login() -> int:
    from pcode.codex_login import receive_transfer

    try:
        if not receive_transfer(sys.stdin.buffer.read()):
            print(
                "The account it replaced may still be signed in at OpenAI. Disconnect Pcode in "
                "that account's ChatGPT Settings."
            )
    except Exception as error:  # noqa: BLE001 - the text could hold a token.
        print(f"Could not save the ChatGPT login ({type(error).__name__}).", file=sys.stderr)
        return 1
    return 0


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
    upstream = asyncio.create_task(pump(stdin, writer))
    downstream = asyncio.create_task(pump(reader, stdout))
    await asyncio.wait({upstream, downstream}, return_when=asyncio.FIRST_COMPLETED)
    if upstream.done():
        # The terminal went: let the host's last words through, briefly.
        writer.close()
        try:
            await asyncio.wait_for(downstream, 2)
        except TimeoutError:
            downstream.cancel()
    else:
        upstream.cancel()
        writer.close()
    try:
        await stdout.drain()
    except ConnectionError, OSError:
        pass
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


def busy_reason(entries, logins: int, sessions: int = 0, jobs: int = 0) -> str:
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
    if sessions:
        # Any ssh command: a push, an install, `pcode env ssh`, a bridge.
        return f"{sessions} ssh session(s)"
    if jobs:
        return f"{jobs} shell job(s) still running"
    return ""


def _count(command: list[str]) -> int:
    try:
        output = subprocess.run(command, capture_output=True, text=True, timeout=10).stdout
    except OSError, subprocess.SubprocessError:
        return 0
    return len([line for line in output.splitlines() if line.strip()])


def _interactive_logins() -> int:
    return _count(["who"])


def _ssh_sessions() -> int:
    """sshd's per-connection processes running as this user (OpenSSH privilege separation)."""
    # OpenSSH 9.8 and later name them sshd-session.
    return _count(["pgrep", "-u", str(os.getuid()), "-x", "sshd|sshd-session"])


def _running_jobs() -> int:
    """Shell jobs whose supervisor is alive, whatever host (or none) owns them."""
    from pcode.jobs import jobs_root

    alive = 0
    try:
        homes = list(jobs_root().iterdir())
    except OSError:
        return 0
    for home in homes:
        try:
            record = json.loads((home / "registry.json").read_text(encoding="utf-8"))
        except OSError, ValueError:
            continue
        entries = record.get("jobs") if isinstance(record, dict) else None
        for entry in (entries if isinstance(entries, dict) else {}).values():
            try:
                pid = int(entry["supervisor_pid"])
                os.kill(pid, 0)
            except KeyError, TypeError, ValueError, ProcessLookupError:
                continue
            except PermissionError:
                pass
            alive += 1
    return alive


def can_power_off() -> bool:
    try:
        result = subprocess.run(["sudo", "-n", "true"], capture_output=True, timeout=10)
        return result.returncode == 0
    except OSError, subprocess.SubprocessError:
        return False


def idle_watch(minutes: float, every: float = 30.0) -> int:
    import fcntl

    from pcode.host_protocol import list_hosts

    # One watcher per machine, by lock rather than pid: pids repeat after a reboot.
    lock = open(root() / "idle-watch.lock", "w")  # noqa: SIM115 - held for the process's life.
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    log = root() / "idle-watch.log"
    idle_since = time.monotonic()
    while True:
        try:
            reason = busy_reason(
                list_hosts(), _interactive_logins(), _ssh_sessions(), _running_jobs()
            )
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
    """Start `idle-watch` detached (a second one exits at once); 3 when it cannot power off."""
    subprocess.Popen(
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
    return 0 if can_power_off() else 3
