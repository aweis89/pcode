"""Spike for dev/global-backend-plan.md: do session hosts work when forked from a warm parent?

    direnv exec . uv run --no-sync python dev/fork_spike.py
    direnv exec . uv run --no-sync python dev/fork_spike.py --models claude:claude-haiku-5-5 test

Runs the same scenarios against hosts started the normal way (`exec`) and hosts
forked from a pre-warmed server (`fork`), and prints what each took and owns.
The server speaks the spare host's claim protocol on the spare's socket and
holds its lock, so `pcode.remote.spawn_host` uses it unchanged.

It uses your real configuration and credentials (the turns are real, and
short), but its own host directory, a throwaway workspace and unsaved
sessions, and it stops every process it starts.

Not production code: the server here has no staleness check or idle exit, and
a forked host leaves through `os._exit` after running its exit handlers.
"""

from __future__ import annotations

import argparse
import asyncio
import atexit
import contextlib
import fcntl
import gc
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path

SERVER_FLAG = "--fork-server"
PROMPTS = {
    "reply": "Reply with exactly the word: pong",
    "shell": "Run the shell command `expr 6 \\* 7` and reply with only the number it prints.",
    "agent": (
        "Use delegate_task once to have a worker reply with exactly the word 'delegated', "
        "then reply with only what it said."
    ),
}
EXPECT = {"reply": "pong", "shell": "42", "agent": "delegated"}


# --- The fork server ---


def native_threads(pid: int) -> int:
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout
    return max(0, len(out.strip().splitlines()) - 1)


def serve() -> None:
    from pcode import spare_host
    from pcode.host_protocol import host_dir

    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    started = spare_host._fingerprint()
    sock, lock, _ = spare_host._paths(host_dir(), os.environ.pop(spare_host.KEY_ENV, None))
    lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    begun = time.perf_counter()
    spare_host._prewarm()
    warm = (time.perf_counter() - begun) * 1000
    # The rule a fork server has to keep: one thread, or its children inherit
    # locks nobody will release.
    threads = threading.active_count(), native_threads(os.getpid())
    print(f"server: imports {warm:.0f} ms; threads python={threads[0]} native={threads[1]}")
    frameworks = sorted(m for m in sys.modules if m in ("_scproxy", "_ctypes", "grpc"))
    print(f"server: fork-sensitive modules loaded: {frameworks or 'none'}", flush=True)
    if threads != (1, 1):
        raise SystemExit("server: more than one thread after the imports; not forking")
    gc.collect()
    gc.freeze()
    with contextlib.suppress(OSError):
        sock.unlink()
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o077)
    try:
        server.bind(str(sock))
    finally:
        os.umask(old)
    server.listen(16)
    server.settimeout(0.5)
    print(f"server: waiting on {sock}", flush=True)
    while True:
        with contextlib.suppress(ChildProcessError):
            while os.waitpid(-1, os.WNOHANG)[0]:
                pass
        try:
            connection, _ = server.accept()
        except TimeoutError:
            continue
        connection.settimeout(spare_host.CLAIM_TIMEOUT)
        reader = connection.makefile("rb")
        try:
            job = json.loads(reader.readline() or b"null")
        except OSError, ValueError:
            connection.close()
            continue
        if reason := spare_host._refusal(job, started):
            with contextlib.suppress(OSError):
                connection.sendall(spare_host._line({"ok": False, "reason": reason}))
            connection.close()
            continue
        if os.fork():
            reader.close()
            connection.close()
            continue
        # The child: this session's host from here on.
        status = 1
        try:
            server.close()
            os.close(lock_fd)
            os.setsid()
            connection.sendall(spare_host._line({"ok": True, "pid": os.getpid()}))
            connection.settimeout(spare_host.GO_TIMEOUT)
            go = json.loads(reader.readline() or b"null")
            reader.close()
            connection.close()
            if isinstance(go, dict) and go.get("go"):
                spare_host._become_host(job)
                status = 0
        except SystemExit as error:
            status = error.code if isinstance(error.code, int) else 1
        except BaseException:  # noqa: BLE001 - the log is the only reader.
            traceback.print_exc()
        finally:
            with contextlib.suppress(Exception):
                atexit._run_exitfuncs()
                sys.stdout.flush()
                sys.stderr.flush()
            os._exit(status)


# --- The harness ---


def footprint(pid: int) -> str:
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "Footprint:" in line:
            return line.split("Footprint:")[1].split("(")[0].strip()
    return "?"


def parent_of(pid: int) -> int:
    out = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True)
    return int(out.stdout.strip() or 0)


def children_of(pid: int) -> list[str]:
    out = subprocess.run(["ps", "-axo", "ppid=,comm="], capture_output=True, text=True).stdout
    rows = (line.split(None, 1) for line in out.splitlines())
    return sorted(Path(row[1]).name for row in rows if len(row) == 2 and row[0] == str(pid))


def start_server(host_dir: Path) -> subprocess.Popen:
    from pcode import spare_host

    env = {name: os.environ[name] for name in spare_host.KEPT_ENV if name in os.environ}
    env.update(
        {
            "PCODE_HOST_DIR": str(host_dir),
            spare_host.KEY_ENV: spare_host._key(),
            "PYDANTIC_AI_NO_BANNER": "1",
        }
    )
    process = subprocess.Popen(
        [sys.executable, "-P", __file__, SERVER_FLAG],
        stdin=subprocess.DEVNULL,
        cwd="/",
        env=env,
        start_new_session=True,
    )
    sock, _, _ = spare_host._paths(host_dir)
    deadline = time.monotonic() + 60
    while not sock.exists():
        if process.poll() is not None or time.monotonic() > deadline:
            raise SystemExit("the fork server did not start")
        time.sleep(0.02)
    return process


async def scenario(mode: str, model: str, host_dir: Path, workspace: Path, args) -> dict:
    from pcode import gateway

    class EverythingView(gateway.CollectView):
        """Keeps notes as well as warnings, to see what a command said."""

        def scrollback(self, name: str, args: tuple, kwargs: dict) -> None:
            self.notes.append(f"{name}: {str(args[0])[:300] if args else ''}")

    from pcode.host_protocol import find_host, socket_path
    from pcode.remote import spawn_host

    row: dict = {"mode": mode, "model": model}
    begun = time.perf_counter()

    def elapsed() -> float:
        return round((time.perf_counter() - begun) * 1000)

    identity, process, _log = spawn_host(
        model=model, workspace=workspace, no_worktree=True, no_save=True, directory=host_dir
    )
    row["spawned_ms"] = elapsed()
    try:
        path = socket_path(identity, host_dir)
        while True:
            if process.poll() is not None:
                row["error"] = "the host exited during startup"
                return row
            with contextlib.suppress(OSError), socket.socket(socket.AF_UNIX) as probe:
                if path.exists():
                    probe.connect(str(path))
                    break
            await asyncio.sleep(0.005)
        row["socket_ms"] = elapsed()
        entry = find_host(identity, host_dir)
        async with gateway.attached(entry, gateway.CollectView()):
            row["attached_ms"] = elapsed()
        while gateway.status(entry, host_dir).state == "starting":
            await asyncio.sleep(0.01)
        row["booted_ms"] = elapsed()
        row["parent"] = parent_of(process.pid)
        row["idle_mb"] = footprint(process.pid)
        for name in args.prompts:
            sent = time.perf_counter()
            try:
                result = await asyncio.wait_for(gateway.send(entry, PROMPTS[name]), args.timeout)
            except TimeoutError:
                row[name] = "TIMED OUT"
                continue
            took = time.perf_counter() - sent
            # The offline `test` model answers whatever it likes.
            said = model == "test" or EXPECT[name] in result.reply.lower()
            ok = result.outcome == gateway.COMPLETED and said
            row[name] = f"{'ok' if ok else 'FAILED'} {took:.1f}s"
            if not ok:
                row[f"{name}_detail"] = (result.reply[:200], result.outcome, result.notes[:3])
        if args.mcp:
            view = EverythingView()
            try:
                async with gateway.attached(entry, view) as controller:
                    view.command = True
                    for command in (f"/mcp enable {args.mcp}", "/mcp"):
                        await asyncio.wait_for(
                            gateway.host_call(controller, "run", command, view), args.timeout
                        )
                row["mcp"] = "FAILED" if view.failed else "ok"
                row["children"] = children_of(process.pid)
                row["mcp_notes"] = view.notes[:8]
            except TimeoutError:
                row["mcp"] = "TIMED OUT"
        row["worked_mb"] = footprint(process.pid)
        row["threads"] = native_threads(process.pid)
    finally:
        process.terminate()
        with contextlib.suppress(subprocess.TimeoutExpired):
            await asyncio.to_thread(process.wait, 15)
        if process.poll() is None:
            process.kill()
    return row


async def burst(mode: str, model: str, host_dir: Path, workspace: Path, count: int) -> dict:
    """Start `count` hosts at once, as reopening the app does; when the last one attaches."""
    from pcode import gateway
    from pcode.host_protocol import find_host, socket_path
    from pcode.remote import spawn_host

    begun = time.perf_counter()
    hosts = [
        spawn_host(
            model=model, workspace=workspace, no_worktree=True, no_save=True, directory=host_dir
        )
        for _ in range(count)
    ]
    spawned = round((time.perf_counter() - begun) * 1000)

    async def attach(identity: str) -> float:
        path = socket_path(identity, host_dir)
        while True:
            with contextlib.suppress(OSError, LookupError):
                if path.exists():
                    entry = find_host(identity, host_dir)
                    async with gateway.attached(entry, gateway.CollectView()):
                        return (time.perf_counter() - begun) * 1000
            await asyncio.sleep(0.005)

    try:
        times = await asyncio.wait_for(asyncio.gather(*(attach(h[0]) for h in hosts)), 120)
    finally:
        for _, process, _ in hosts:
            process.terminate()
        await asyncio.sleep(1.5)
    return {
        "mode": mode,
        "model": model,
        "burst": count,
        "spawned_ms": spawned,
        "first_attached_ms": round(min(times)),
        "all_attached_ms": round(max(times)),
    }


async def run(args) -> None:
    from pcode import spare_host

    # A nested pcode's own markers are not this harness's to pass on.
    for name in [n for n in os.environ if n.startswith(("PCODE_", "PYTHON"))]:
        if name not in ("PCODE_CONFIG_DIR",):
            del os.environ[name]
    root = Path(tempfile.mkdtemp(prefix="pcf-", dir="/tmp"))
    host_dir, workspace = root / "h", root / "ws"
    host_dir.mkdir(mode=0o700)
    workspace.mkdir()
    os.environ["PCODE_HOST_DIR"] = str(host_dir)  # Where `HostEntry.socket` looks.
    rows = []
    server = None
    try:
        for mode in args.modes:
            if mode == "fork":
                os.environ.pop(spare_host.ENV_SWITCH, None)
                server = start_server(host_dir)
            else:
                os.environ[spare_host.ENV_SWITCH] = "0"
            for model in args.models:
                if args.burst:
                    row = await burst(mode, model, host_dir, workspace, args.burst)
                    rows.append(row)
                    print(json.dumps(row), flush=True)
                    continue
                for _ in range(args.repeat):
                    row = await scenario(mode, model, host_dir, workspace, args)
                    if mode == "fork" and row.get("parent") != server.pid:
                        row["error"] = "not forked: the server did not take the claim"
                    rows.append(row)
                    print(json.dumps(row), flush=True)
    finally:
        if server is not None:
            server.terminate()
        subprocess.run(["rm", "-rf", str(root)], check=False)
    failed = [row for row in rows if "error" in row or any("FAIL" in str(v) for v in row.values())]
    print(f"\n{len(rows)} scenarios, {len(failed)} with a failure")


def main() -> None:
    if sys.argv[1:] == [SERVER_FLAG]:
        serve()
        return
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--models", nargs="+", default=["test"])
    parser.add_argument("--modes", nargs="+", default=["exec", "fork"], choices=["exec", "fork"])
    parser.add_argument("--prompts", nargs="*", default=["reply"], choices=sorted(PROMPTS))
    parser.add_argument("--mcp", default="", help="An MCP server to enable in each host")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--burst", type=int, default=0, help="Start this many hosts at once")
    parser.add_argument("--timeout", type=float, default=180.0)
    asyncio.run(run(parser.parse_args()))


if __name__ == "__main__":
    main()
