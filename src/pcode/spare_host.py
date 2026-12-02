"""A pre-warmed session host: Python started and the heavy imports done, waiting for a session.

Most of a host's start is importing Pydantic AI, the provider SDKs and FastMCP
(well over a second; the rest of boot is under 0.1s). `spawn_host` hands its
next session to a waiting spare instead of starting a process, then starts the
next spare, so each new session skips that wait.

The spare runs as `python -m pcode.host --spare` (so Pcode.app's restart logic
counts it as a host) with an environment scrubbed of everything but the basics:
it holds no credentials while it waits. A claim sends what `spawn_host` would
have passed a fresh process (its arguments, environment, directory and log);
the spare swaps those in and runs `pcode.host.main` exactly as a fresh host
would. It refuses a claim, and exits, once pcode's source has changed since it
started (it would run old code) or when the claim's interpreter or
interpreter-level environment (`PYTHON*`) differs; the claimer then spawns as
before. Anything else going wrong falls back the same way.

One spare per install (interpreter and pcode source) per host directory: a lock
held for the spare's whole wait keeps a second one from starting.
"""

import contextlib
import fcntl
import hashlib
import json
import os
import signal
import socket
import subprocess
import sys
import threading
from pathlib import Path

from pcode.host_protocol import code_fingerprint

SPARE_FLAG = "--spare"
# Set to 0 to never use or start a spare (the test suite does).
ENV_SWITCH = "PCODE_SPARE_HOST"
# The modules whose import a spare saves its session.
PREWARM = (
    "pydantic_ai",
    "pcode.agent",
    "pcode.live",
    "pcode.mcp",
)
# Not FastMCP (~44 MB): only an enabled server loads it, and default servers
# are enabled after boot, so a session that has none would carry it for nothing.
# Plus the SDK of the default model's provider, the biggest single import
# (anthropic's is ~0.8s). Only that one: each is tens of MB a session on
# another provider would carry for nothing.
PROVIDER_PREWARM = {
    "claude": ("pcode.claude_sdk.model",),
    "anthropic": ("pydantic_ai.models.anthropic", "pcode.auth"),
    "openai": ("pydantic_ai.models.openai",),
    "openai-codex": ("pydantic_ai.models.openai",),
    "google": ("pydantic_ai.models.google",),
    "google-cloud": ("pydantic_ai.models.google",),
    "antigravity": ("pcode.antigravity",),
}
# What the spare keeps of the environment it was started with: enough for
# Python, `Path.home()`, temp files, and finding pcode's own settings. The
# session brings the rest.
KEPT_ENV = (
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "PATH",
    "TMPDIR",
    "LANG",
    "PCODE_HOST_DIR",
    "PCODE_CONFIG_DIR",
    "XDG_CONFIG_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
)
# How long a claimer waits for the spare's answer before spawning instead.
CLAIM_TIMEOUT = 3.0
# How often a waiting spare checks it is still current.
CHECK_SECONDS = 30.0


def enabled() -> bool:
    if os.environ.get(ENV_SWITCH) == "0":
        return False
    from pcode.preferences import load_preferences

    return load_preferences().get("spare_host", "on") != "off"


def _install_key() -> str:
    package = Path(__file__).resolve().parent
    return hashlib.sha256(f"{sys.executable}\0{package}".encode()).hexdigest()[:12]


def _paths(directory: Path) -> tuple[Path, Path, Path]:
    """The spare's socket, lock and own log."""
    base = directory / "spare" / _install_key()
    return base.with_suffix(".sock"), base.with_suffix(".lock"), base.with_suffix(".log")


def _python_env(env: dict[str, str]) -> dict[str, str]:
    """What the interpreter reads at startup, which a spare has already done."""
    return {key: value for key, value in env.items() if key.startswith("PYTHON")}


# Spares this process started, reaped as they exit so a claimer's liveness
# check never mistakes one of its own zombies for a running host.
_started: dict[int, subprocess.Popen] = {}


def start(directory: Path) -> None:
    """Start a spare in the background unless one is waiting or starting already."""
    if not enabled():
        return
    sock, lock, log = _paths(directory)
    if _locked(lock):
        return
    lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    env = {key: os.environ[key] for key in KEPT_ENV if key in os.environ}
    env.update(_python_env(os.environ))
    env["PCODE_HOST_DIR"] = str(directory)
    env["PYDANTIC_AI_NO_BANNER"] = "1"
    try:
        fd = os.open(log, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "ab") as output:
            process = subprocess.Popen(
                [sys.executable, "-m", "pcode.host", SPARE_FLAG],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=output,
                # Nowhere a worktree removal could pull out from under it.
                cwd="/",
                env=env,
                start_new_session=True,
            )
    except OSError:
        return
    _started[process.pid] = process
    threading.Thread(target=process.wait, name="spare-host-reap", daemon=True).start()


def _locked(lock: Path) -> bool:
    """Whether a spare holds `lock` now."""
    try:
        fd = os.open(lock, os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    except OSError:
        return False
    finally:
        os.close(fd)
    return False


def claim(
    argv: list[str], env: dict[str, str], cwd: Path, log: Path, directory: Path
) -> "subprocess.Popen | AdoptedProcess | None":  # noqa: UP037 - defined below
    """Hand a session to the waiting spare; its process, or None to spawn instead.

    `argv` is what follows `python -m pcode.host`.
    """
    if not enabled():
        return None
    sock, _, _ = _paths(directory)
    if not sock.exists():
        return None
    job = {
        "argv": argv,
        "env": env,
        "cwd": str(cwd),
        "log": str(log),
        "python": sys.executable,
        "code": code_fingerprint(),
    }
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(CLAIM_TIMEOUT)
            client.connect(str(sock))
            client.sendall(_line(job))
            answer = json.loads(client.makefile("rb").readline() or b"null")
            pid = answer.get("pid") if isinstance(answer, dict) and answer.get("ok") else None
            if not isinstance(pid, int) or pid <= 0:
                return None
            # Only now does the spare go ahead: a claimer that gave up before
            # this never sends it, so the session never gets two hosts.
            client.sendall(_line({"go": True}))
    except OSError, ValueError:
        return None
    return _started.get(pid) or AdoptedProcess(pid)


class AdoptedProcess:
    """A claimed spare, which some other pcode started, behind `Popen`'s polling API.

    Its exit status is not ours to collect: once it has gone, `returncode` is -1.
    """

    def __init__(self, pid: int) -> None:
        self.pid = pid
        self.returncode: int | None = None

    def poll(self) -> int | None:
        if self.returncode is None:
            try:
                os.kill(self.pid, 0)
            except ProcessLookupError:
                self.returncode = -1
            except PermissionError:
                pass
        return self.returncode

    def wait(self, timeout: float | None = None) -> int:
        import time

        deadline = None if timeout is None else time.monotonic() + timeout
        while self.poll() is None:
            if deadline is not None and time.monotonic() > deadline:
                raise subprocess.TimeoutExpired(f"pid {self.pid}", timeout or 0)
            time.sleep(0.1)
        return self.returncode  # type: ignore[return-value]


# --- The spare's side ---


def serve() -> None:
    """Run as a spare: warm up, wait for one claim, then become that session's host."""
    from pcode.host_protocol import host_dir

    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    started_code = code_fingerprint()  # Before the imports: those are what it describes.
    directory = host_dir()
    sock, lock, _ = _paths(directory)
    lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock_fd)
        return  # Another spare is waiting or starting.
    released = False

    def release() -> None:
        """Off the socket and the lock, so the claimer can start the next spare."""
        nonlocal released
        if not released:
            released = True
            with contextlib.suppress(OSError):
                sock.unlink()
            os.close(lock_fd)

    try:
        _prewarm()
        job = _wait_for_claim(sock, started_code, release)
    finally:
        release()
    if job is not None:
        _become_host(job)


def _prewarm_modules() -> tuple[str, ...]:
    try:
        from pcode.preferences import load_preferences

        model = load_preferences().get("model") or ""
    except Exception:  # noqa: BLE001 - only a guess at what to warm.
        model = ""
    provider = model.partition(":")[0].partition("@")[0] if ":" in model else ""
    return PREWARM + PROVIDER_PREWARM.get(provider, ())


def _prewarm() -> None:
    import importlib

    for name in _prewarm_modules():
        try:
            importlib.import_module(name)
        except Exception as error:  # noqa: BLE001 - the session imports it again and says why.
            print(f"spare: could not import {name}: {error}", file=sys.stderr, flush=True)


def _stale(started_code: str) -> bool:
    return code_fingerprint() != started_code or not os.path.exists(sys.executable)


def _wait_for_claim(sock: Path, started_code: str, release) -> dict | None:
    """The first acceptable claim, or None once this spare is out of date.

    Calls `release` before answering a claim it takes or ends on, so the
    claimer finds the lock free when it starts the next spare.
    """
    with contextlib.suppress(OSError):
        sock.unlink()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        old_umask = os.umask(0o077)
        try:
            server.bind(str(sock))
        finally:
            os.umask(old_umask)
        server.listen(4)
        server.settimeout(CHECK_SECONDS)
        print(f"spare waiting on {sock}", file=sys.stderr, flush=True)
        while True:
            try:
                connection, _ = server.accept()
            except TimeoutError:
                if _stale(started_code):
                    print("spare: pcode changed; exiting", file=sys.stderr, flush=True)
                    return None
                continue
            with connection:
                connection.settimeout(CLAIM_TIMEOUT)
                reader = connection.makefile("rb")
                try:
                    job = json.loads(reader.readline() or b"null")
                except OSError, ValueError:
                    continue
                reason = _refusal(job, started_code)
                if reason:
                    print(f"spare: refused a claim: {reason}", file=sys.stderr, flush=True)
                    if reason == "stale":
                        release()
                    with contextlib.suppress(OSError):
                        connection.sendall(_line({"ok": False, "reason": reason}))
                    if reason == "stale":
                        return None
                    continue
                # Gone from the socket before saying yes, so no second claimer gets one.
                release()
                try:
                    connection.sendall(_line({"ok": True, "pid": os.getpid()}))
                    go = json.loads(reader.readline() or b"null")
                except OSError, ValueError:
                    go = None
                if not (isinstance(go, dict) and go.get("go")):
                    # The claimer gave up and spawns its own; this spare is done.
                    print("spare: claim abandoned; exiting", file=sys.stderr, flush=True)
                    return None
                return job


def _line(message: dict) -> bytes:
    return (json.dumps(message) + "\n").encode()


def _refusal(job, started_code: str) -> str:
    if not isinstance(job, dict):
        return "malformed"
    argv, env = job.get("argv"), job.get("env")
    if not (isinstance(argv, list) and all(isinstance(a, str) for a in argv)):
        return "malformed"
    if not (isinstance(env, dict) and all(isinstance(v, str) for v in env.values())):
        return "malformed"
    if not isinstance(job.get("cwd"), str) or not isinstance(job.get("log"), str):
        return "malformed"
    if job.get("code") != started_code or _stale(started_code):
        return "stale"
    if job.get("python") != sys.executable:
        return "another interpreter"
    if _python_env(env) != _python_env(os.environ):
        return "another interpreter environment"
    return ""


def _become_host(job: dict) -> None:
    """Take on the claim's environment, directory and log, then run as its host."""
    fd = os.open(job["log"], os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    sys.stdout.flush()
    sys.stderr.flush()
    os.dup2(fd, 1)
    os.dup2(fd, 2)
    os.close(fd)
    os.environ.clear()
    os.environ.update(job["env"])
    with contextlib.suppress(OSError):
        os.chdir(job["cwd"])
    sys.argv = [sys.argv[0], *job["argv"]]
    from pcode import host

    host.main(job["argv"])
