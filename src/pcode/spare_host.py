"""A pre-warmed fork server for session hosts: imports done once, a host forked per session.

Most of a host's start is importing Pydantic AI and the provider SDK (well over
a second; the rest of boot is under 0.1s). `spawn_host` hands each session to
the waiting spare, which forks (a few ms) and lets the child become that
session's host, then goes back to waiting. So every new session skips the
imports, not only the first one after the spare started, and a burst of them
(Pcode.app reopening its panes) is warm throughout. dev/global-backend-plan.md
has the measurements; forking saves time, not memory, since a child soon owns
its own copy of every page the code it runs touches.

The spare runs as `python -P -m pcode.host --spare` (so Pcode.app's liveness
checks, which look for `-m pcode.host`, see a host either way; the children
keep that command line) with an environment scrubbed of everything but the
basics: it holds no credentials. A claim sends what `spawn_host` would have
given a fresh process: arguments, environment, directory and log, plus the
process state a child inherits (umask, blocked signals, open-file limit). The
forked child takes all of those on and runs `pcode.host.main` as a fresh host
would, in a session of its own.

macOS only promises that a forked child may `exec`, and a child is safe only
when its parent had one thread and never called into a system framework. So
the spare never starts a thread, runs an event loop, or makes a network
client, and checks it has one thread before forking. If an import ever starts
one, the spare serves a single claim without forking and exits, as spares did
before.

It refuses a claim, and exits, once pcode's source or its installed
dependencies changed since it started (it would run old code); it refuses one
from another interpreter. The claimer then spawns as before, and so does a
claimer whose environment sets `PYTHON*` variables, which a running
interpreter cannot take on. Anything else going wrong falls back the same way.
Hosts already forked are separate processes and are left running.

One spare per install (interpreter and pcode source) and launch context per
host directory: a lock held for the spare's whole wait keeps a second one from
starting. The launch context (an app's bundle, or SSH) keeps macOS from
attributing a terminal session's permission prompts to Pcode.app or the other
way round, and an SSH-started spare out of the login keychain's reach.
"""

import contextlib
import fcntl
import hashlib
import json
import os
import resource
import select
import signal
import socket
import subprocess
import sys
import sysconfig
import threading
import time
from pathlib import Path

from pcode.host_protocol import code_fingerprint

SPARE_FLAG = "--spare"
# How every host starts, fresh or spare. `-P` keeps the working directory off
# sys.path: `-m` would put it first, so a workspace's `anthropic.py` could
# shadow a lazily imported SDK in a host started there.
HOST_COMMAND = (sys.executable, "-P", "-m", "pcode.host")
# Set to 0 to never use or start a spare (the test suite does).
ENV_SWITCH = "PCODE_SPARE_HOST"
# Which spare a started one is: chosen by the process starting it, whose
# environment the spare does not keep.
KEY_ENV = "PCODE_SPARE_KEY"
# The modules whose import a spare saves its session. Not FastMCP (~44 MB):
# only an enabled server loads it, and default servers are enabled after boot,
# so a session that has none would carry it for nothing.
PREWARM = (
    "pydantic_ai",
    "pcode.agent",
    "pcode.live",
    "pcode.mcp",
)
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
    "grok": ("pcode.grok",),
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
# Short: some callers spawn from inside an event loop.
CLAIM_TIMEOUT = 1.5
# How long a spare that said yes waits for the go-ahead. Long: a claimer that
# gave up closes the connection, which ends the wait at once anyway.
GO_TIMEOUT = 30.0
# How often a waiting spare checks it is still current.
CHECK_SECONDS = 30.0
# A spare that nobody has claimed for this long exits (a worktree install left behind).
MAX_IDLE_SECONDS = 12 * 3600


def enabled() -> bool:
    if os.environ.get(ENV_SWITCH) == "0":
        return False
    from pcode.preferences import load_preferences

    return load_preferences().get("spare_host", "on") != "off"


def _key() -> str:
    """This process's spare: its install and launch context."""
    package = Path(__file__).resolve().parent
    context = (
        os.environ.get("__CFBundleIdentifier", ""),
        "ssh" if os.environ.get("SSH_CONNECTION") else "",
    )
    text = "\0".join((sys.executable, str(package), *context))
    return hashlib.sha256(text.encode()).hexdigest()[:12]


def _paths(directory: Path, key: str | None = None) -> tuple[Path, Path, Path]:
    """The spare's socket, lock and own log."""
    base = directory / "spare" / (key or _key())
    return base.with_suffix(".sock"), base.with_suffix(".lock"), base.with_suffix(".log")


def _python_env(env) -> dict[str, str]:
    """What the interpreter reads at startup, which a spare has already done."""
    return {key: value for key, value in env.items() if key.startswith("PYTHON")}


def _fingerprint() -> str:
    """Changes with pcode's source and with any install into the interpreter's packages."""
    try:
        packages = os.stat(sysconfig.get_paths()["purelib"]).st_mtime_ns
    except OSError, KeyError:
        packages = 0
    return f"{code_fingerprint()}:{packages}"


def _process_state() -> dict:
    """What a child inherits from the process that starts it, beyond the environment."""
    mask = os.umask(0)
    os.umask(mask)
    return {
        "umask": mask,
        "blocked": sorted(int(s) for s in signal.pthread_sigmask(signal.SIG_BLOCK, [])),
        "nofile": resource.getrlimit(resource.RLIMIT_NOFILE)[0],
    }


# Spares this process started, until they exit. Each is reaped as it does, so
# a claimer's liveness check never mistakes one of its own zombies for a host.
_started: dict[int, subprocess.Popen] = {}


def start(directory: Path) -> None:
    """Start a spare in the background unless one is waiting or starting already.

    Best effort: nothing here may fail the spawn that called it.
    """
    with contextlib.suppress(Exception):
        _start(directory)


def _start(directory: Path) -> None:
    if not enabled() or _python_env(os.environ):
        return
    key = _key()
    _, lock, log = _paths(directory, key)
    if _locked(lock):
        return
    lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    env = {name: os.environ[name] for name in KEPT_ENV if name in os.environ}
    env.update({"PCODE_HOST_DIR": str(directory), KEY_ENV: key, "PYDANTIC_AI_NO_BANNER": "1"})
    # Appended, not truncated: a start that loses the race must not clobber
    # the log of the spare that won it.
    fd = os.open(log, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "ab") as output:
        process = subprocess.Popen(
            [*HOST_COMMAND, SPARE_FLAG],
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=output,
            # Nowhere a worktree removal could pull out from under it.
            cwd="/",
            env=env,
            start_new_session=True,
        )
    _started[process.pid] = process

    def reap() -> None:
        process.wait()
        _started.pop(process.pid, None)

    threading.Thread(target=reap, name="spare-host-reap", daemon=True).start()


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

    `argv` is what follows `HOST_COMMAND`.
    """
    try:
        if not enabled() or _python_env(env):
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
            "code": _fingerprint(),
            **_process_state(),
        }
    except Exception:  # noqa: BLE001 - a spare is an optimization; spawn instead.
        return None
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        client.settimeout(CLAIM_TIMEOUT)
        client.connect(str(sock))
        client.sendall(_line(job))
        # Unbuffered, so nothing after the answer (an early exit status) is read past.
        with client.makefile("rb", buffering=0) as reader:
            answer = json.loads(reader.readline() or b"null")
        pid = answer.get("pid") if isinstance(answer, dict) and answer.get("ok") else None
        if not isinstance(pid, int) or pid <= 0:
            client.close()
            return None
        # Only now does the spare go ahead: a claimer that gave up before
        # this never sends it, so the session never gets two hosts.
        client.sendall(_line({"go": True}))
    except OSError, ValueError:
        client.close()
        return None
    if pid in _started:  # A spare this process started, running the session itself.
        client.close()
        return _started[pid]
    return AdoptedProcess(pid, client)


class AdoptedProcess:
    """A host some spare started for us, behind `Popen`'s API.

    Not our child, so its exit status is not ours to collect: the spare that
    forked it reaps it and sends the status on `channel`, the claim's
    connection. Without that (the spare exited first, or ran the session
    itself) nobody can tell: once it has gone, `returncode` is -1 and
    `status_known` False.
    """

    def __init__(self, pid: int, channel: socket.socket | None = None) -> None:
        self.pid = pid
        self.returncode: int | None = None
        self.status_known = False
        self._channel = channel
        self._received = b""

    def poll(self) -> int | None:
        if self.returncode is None and self._channel is not None:
            self._read(0)
        if self.returncode is None and self._channel is None and not _exists(self.pid):
            self.returncode = -1
        return self.returncode

    def wait(self, timeout: float | None = None) -> int:
        deadline = None if timeout is None else time.monotonic() + timeout
        while self.poll() is None:
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                raise subprocess.TimeoutExpired(f"pid {self.pid}", timeout or 0)
            if self._channel is not None:
                self._read(remaining)
            else:
                _wait_for_exit(self.pid, remaining)
        return self.returncode  # type: ignore[return-value]

    def _read(self, timeout: float | None) -> None:
        """Take in what the spare sent within `timeout` (None: until it sends or goes)."""
        channel = self._channel
        assert channel is not None
        try:
            channel.settimeout(timeout)
            data = channel.recv(256)
        except BlockingIOError, TimeoutError:
            return
        except OSError:
            data = b""
        self._received += data
        if data and b"\n" not in self._received:
            return
        channel.close()
        self._channel = None
        try:
            code = json.loads(self._received.partition(b"\n")[0]).get("exit")
        except ValueError, AttributeError:
            code = None
        if type(code) is int:
            self.returncode = code
            self.status_known = True

    def send_signal(self, signum: int) -> None:
        # Not once it has gone: its pid may belong to someone else by now.
        if self.poll() is None:
            with contextlib.suppress(ProcessLookupError):
                os.kill(self.pid, signum)

    def terminate(self) -> None:
        self.send_signal(signal.SIGTERM)

    def kill(self) -> None:
        self.send_signal(signal.SIGKILL)


def _exists(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def _wait_for_exit(pid: int, timeout: float | None) -> None:
    """Return once `pid` has probably exited, or `timeout` (None: no limit) has passed.

    With kqueue (macOS) the kernel says when, at no cost while waiting;
    elsewhere this sleeps briefly and leaves the caller to check.
    """
    step = 0.5 if timeout is None else max(0.0, min(timeout, 0.5))
    if not hasattr(select, "kqueue"):
        time.sleep(step)
        return
    started = time.monotonic()
    with contextlib.closing(select.kqueue()) as queue:
        event = select.kevent(
            pid,
            filter=select.KQ_FILTER_PROC,
            flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
            fflags=select.KQ_NOTE_EXIT,
        )
        with contextlib.suppress(OSError):  # ESRCH: gone already.
            queue.control([event], 1, timeout)
    if time.monotonic() - started < 0.01:
        # Gone, or a zombie not yet reaped: don't spin while its parent gets to it.
        time.sleep(min(step, 0.05))


# --- The spare's side ---


def serve() -> None:
    """Run as a spare: warm up, then fork a host for each claim until no longer wanted.

    Returns in the spare once it stops waiting, and in a forked child (or a
    spare that could not fork) once it has run the session it was handed.
    """
    from pcode.host_protocol import host_dir

    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    started = _fingerprint()  # Before the imports: those are what it describes.
    sock, lock, _ = _paths(host_dir(), os.environ.pop(KEY_ENV, None))
    lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock_fd)
        return  # Another spare is waiting or starting.
    spare_pid = os.getpid()
    released = False

    def release() -> None:
        """Off the socket and the lock, so a new spare can start.

        In a forked child, only its copy of the lock goes: the socket is still
        the spare's, and the lock must not outlive the spare in a host.
        """
        nonlocal released
        if not released:
            released = True
            if os.getpid() == spare_pid:
                with contextlib.suppress(OSError):
                    sock.unlink()
            os.close(lock_fd)

    try:
        _prewarm()
        forks = _single_threaded()
        if not forks:
            print("spare: a thread is running; serving one claim", file=sys.stderr, flush=True)
        job = _wait_for_claim(sock, started, release, fork=forks)
    finally:
        release()
    if job is not None:
        _become_host(job)


def _single_threaded() -> bool:
    """Whether forking is safe: nothing else running that a child would inherit mid-step.

    Native threads count too (an SDK's gRPC or tokenizer pool), which
    `threading` does not see.
    """
    if threading.active_count() != 1:
        return False
    try:
        import psutil

        return psutil.Process().num_threads() == 1
    except Exception:  # noqa: BLE001 - unsure means unsafe.
        return False


class _Children:
    """The hosts this spare forked, reaped as they exit, each status sent to its claimer.

    Reaped promptly, so none lingers as a zombie that liveness checks
    (`kill(pid, 0)`) would take for a host. SIGCHLD only writes to a pipe the
    spare's `select` watches: no work happens inside a signal handler, and no
    thread is needed.
    """

    def __init__(self) -> None:
        self.wake, self._wake_w = os.pipe()
        for fd in (self.wake, self._wake_w):
            os.set_blocking(fd, False)
        signal.set_wakeup_fd(self._wake_w)
        # A Python handler, so the interpreter's C handler writes the wakeup fd.
        signal.signal(signal.SIGCHLD, lambda *_: None)
        # Each forked host's claim connection, kept to report its exit status on.
        self._claimers: dict[int, socket.socket] = {}

    def add(self, pid: int, connection: socket.socket) -> None:
        self._claimers[pid] = connection

    def reap(self) -> None:
        with contextlib.suppress(OSError):
            while os.read(self.wake, 512):
                pass
        while True:
            try:
                pid, status = os.waitpid(-1, os.WNOHANG)
            except ChildProcessError:
                return
            if not pid:
                return
            connection = self._claimers.pop(pid, None)
            if connection is not None:
                # A claimer that has gone (or never cared) is no reason to stop.
                with contextlib.suppress(OSError):
                    connection.settimeout(1)
                    connection.sendall(_line({"exit": os.waitstatus_to_exitcode(status)}))
                connection.close()

    def leave(self) -> None:
        """In a forked child: none of this is the host's."""
        signal.set_wakeup_fd(-1)
        # The spare's handler is gone with its pipe; a host must see its own children.
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        for fd in (self.wake, self._wake_w):
            with contextlib.suppress(OSError):
                os.close(fd)
        for connection in self._claimers.values():
            connection.close()
        self._claimers.clear()


def _forked_child(job: dict, children: _Children) -> None:
    """Make the child a process of its own, as `spawn_host`'s `start_new_session` would."""
    children.leave()
    os.setsid()
    _retitle(job)


def _retitle(job: dict) -> None:
    """Show the host as `python -m pcode.host ID` in `ps`, not as another `--spare`.

    Otherwise the spare and every session it started look the same, and
    killing "the spare" by its command line would end them all. Still
    `-m pcode.host`, which Pcode.app's liveness check looks for. Best effort.
    """
    argv = job.get("argv") or []
    identity = argv[argv.index("--id") + 1] if "--id" in argv[:-1] else ""
    if identity and sys.orig_argv[1:] == [*HOST_COMMAND[1:], SPARE_FLAG]:
        from pcode import proctitle

        with contextlib.suppress(Exception):
            proctitle._overwrite([sys.orig_argv[0], "-m", "pcode.host", identity])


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


def _stale(started: str) -> bool:
    return _fingerprint() != started or not os.path.exists(sys.executable)


def _gone(sock: Path, inode: int) -> bool:
    """Whether its socket was removed or replaced, as with its host directory."""
    try:
        return sock.stat().st_ino != inode
    except OSError:
        return True


def _wait_for_claim(sock: Path, started: str, release, *, fork: bool = True) -> dict | None:
    """In a forked child, the claim it is to run; in the spare, None once it should stop.

    With `fork` off, the first acceptable claim is run by the spare itself.
    `release` is called before answering a claim the spare takes or ends on,
    so the claimer finds the lock free when it starts the next spare.
    """
    children = _Children() if fork else None
    with contextlib.suppress(OSError):
        sock.unlink()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        old_umask = os.umask(0o077)
        try:
            server.bind(str(sock))
        finally:
            os.umask(old_umask)
        inode = sock.stat().st_ino
        # Room for Pcode.app reopening every pane at once: a claimer refused for
        # a full backlog would start cold.
        server.listen(64)
        server.settimeout(CHECK_SECONDS)
        print(f"spare waiting on {sock}", file=sys.stderr, flush=True)
        idle_until = time.monotonic() + MAX_IDLE_SECONDS
        watched = [server] if children is None else [server, children.wake]
        # A deadline, so hosts exiting more often than this cannot put the check off.
        check_at = time.monotonic() + CHECK_SECONDS
        while True:
            try:
                wait = max(0.0, check_at - time.monotonic())
                readable, _, _ = select.select(watched, [], [], wait)
                if children is not None and children.wake in readable:
                    children.reap()
                if server not in readable:
                    if readable and time.monotonic() < check_at:
                        continue  # Only a host exiting: not yet time to check.
                    raise TimeoutError
                connection, _ = server.accept()
            except TimeoutError:
                check_at = time.monotonic() + CHECK_SECONDS
                if _stale(started):
                    print("spare: pcode changed; exiting", file=sys.stderr, flush=True)
                    return None
                if _gone(sock, inode) or time.monotonic() > idle_until:
                    print("spare: no longer wanted; exiting", file=sys.stderr, flush=True)
                    return None
                continue
            with connection:
                connection.settimeout(CLAIM_TIMEOUT)
                reader = connection.makefile("rb")
                try:
                    job = json.loads(reader.readline() or b"null")
                except OSError, ValueError:
                    continue
                reason = _refusal(job, started)
                if reason:
                    print(f"spare: refused a claim: {reason}", file=sys.stderr, flush=True)
                    if reason == "stale":
                        release()
                    with contextlib.suppress(OSError):
                        connection.sendall(_line({"ok": False, "reason": reason}))
                    if reason == "stale":
                        return None
                    continue
                if children is not None:
                    try:
                        child = os.fork()
                    except OSError as error:
                        print(f"spare: could not fork: {error}", file=sys.stderr, flush=True)
                        with contextlib.suppress(OSError):
                            connection.sendall(_line({"ok": False, "reason": "fork failed"}))
                        continue
                    if child:
                        # The child answers; the spare keeps a copy of the connection
                        # to send its exit status on once it has reaped it. A child
                        # that dies before answering leaves its claimer that status
                        # instead of a yes, so it spawns as before.
                        children.add(child, connection.dup())
                        reader.close()
                        idle_until = time.monotonic() + MAX_IDLE_SECONDS
                        continue
                    _forked_child(job, children)
                # Gone from the socket before saying yes, so no second claimer gets
                # one. A forked child only lets go of its copy of the lock.
                release()
                try:
                    connection.sendall(_line({"ok": True, "pid": os.getpid()}))
                    connection.settimeout(GO_TIMEOUT)
                    go = json.loads(reader.readline() or b"null")
                except OSError, ValueError:
                    go = None
                if not (isinstance(go, dict) and go.get("go")):
                    # The claimer gave up and spawns its own; this process is done.
                    print("spare: claim abandoned; exiting", file=sys.stderr, flush=True)
                    if children is not None:
                        # A forked child: none of the spare's exit handlers are its own.
                        os._exit(0)
                    return None
                return job


def _line(message: dict) -> bytes:
    return (json.dumps(message) + "\n").encode()


def _refusal(job, started: str) -> str:
    """Why this spare cannot run `job` as a fresh host would, or ""."""
    if not isinstance(job, dict):
        return "malformed"
    argv, env = job.get("argv"), job.get("env")
    if not (isinstance(argv, list) and all(isinstance(a, str) for a in argv)):
        return "malformed"
    if not (isinstance(env, dict) and all(isinstance(v, str) for v in env.values())):
        return "malformed"
    if not isinstance(job.get("cwd"), str) or not isinstance(job.get("log"), str):
        return "malformed"
    blocked = job.get("blocked", [])
    if not isinstance(blocked, list) or not all(isinstance(s, int) for s in blocked):
        return "malformed"
    if not all(isinstance(job.get(name, 0), int) for name in ("umask", "nofile")):
        return "malformed"
    # The claimer just read the same install's fingerprint: reading it again is ~0.1s.
    if job.get("code") != started:
        return "stale"
    if job.get("python") != sys.executable:
        return "another interpreter"
    if _python_env(env) != _python_env(os.environ):
        return "another interpreter environment"
    # What a fresh spawn would fail on, it must fail on before the claim is
    # settled: afterwards the claimer has nothing to fall back to.
    if not os.path.isdir(job["cwd"]):
        return "no such directory"
    try:
        os.close(os.open(job["log"], os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600))
    except OSError:
        return "cannot write the log"
    return ""


def _become_host(job: dict) -> None:
    """Take on the claim's environment, process state, directory and log, then run its host."""
    import locale

    fd = os.open(job["log"], os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
    sys.stdout.flush()
    sys.stderr.flush()
    os.dup2(fd, 1)
    os.dup2(fd, 2)
    os.close(fd)
    os.environ.clear()
    os.environ.update(job["env"])
    # What the C library read from the environment at startup.
    time.tzset()
    with contextlib.suppress(locale.Error):
        locale.setlocale(locale.LC_CTYPE, "")
    if "umask" in job:
        os.umask(job["umask"])
    if "blocked" in job:
        with contextlib.suppress(ValueError, OSError):
            signal.pthread_sigmask(signal.SIG_SETMASK, job["blocked"])
    if "nofile" in job:
        with contextlib.suppress(ValueError, OSError):
            _, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
            resource.setrlimit(resource.RLIMIT_NOFILE, (job["nofile"], hard))
    with contextlib.suppress(OSError):
        os.chdir(job["cwd"])
    sys.argv = [sys.argv[0], *job["argv"]]
    from pcode import host

    host.main(job["argv"])
