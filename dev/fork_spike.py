"""Check that hosts forked from the spare work, and what they cost (dev/global-backend-plan.md).

    direnv exec . uv run --no-sync python dev/fork_spike.py
    direnv exec . uv run --no-sync python dev/fork_spike.py --models claude:claude-haiku-5-5 test

Runs the same scenarios against hosts started the normal way (`exec`) and hosts
forked from the spare host (`fork`, `pcode.spare_host`), and prints what each
took and owns. Rerun it for a provider before relying on forked hosts there.

It uses your real configuration and credentials (the turns are real, and
short), but its own host directory, a throwaway workspace and unsaved
sessions, and it stops every process it starts.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import os
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path

PROMPTS = {
    "reply": "Reply with exactly the word: pong",
    "shell": "Run the shell command `expr 6 \\* 7` and reply with only the number it prints.",
    "agent": (
        "Use delegate_task once to have a worker reply with exactly the word 'delegated', "
        "then reply with only what it said."
    ),
}
EXPECT = {"reply": "pong", "shell": "42", "agent": "delegated"}


def native_threads(pid: int) -> int:
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout
    return max(0, len(out.strip().splitlines()) - 1)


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


def start_server(host_dir: Path) -> int:
    """Start the real spare (`pcode.spare_host`) in `host_dir`; its pid once it waits."""
    from pcode import spare_host

    spare_host.start(host_dir)
    (process,) = spare_host._started.values()
    sock, _, log = spare_host._paths(host_dir)
    deadline = time.monotonic() + 60
    while not sock.exists():
        if process.poll() is not None or time.monotonic() > deadline:
            raise SystemExit(f"the spare did not start: {log.read_text() if log.exists() else ''}")
        time.sleep(0.02)
    threads = native_threads(process.pid)
    print(f"spare {process.pid} waiting; native threads={threads}", flush=True)
    return process.pid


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
    from pcode.remote import HostError, spawn_host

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
            # The socket file appears at bind(), a moment before listen().
            with contextlib.suppress(OSError, LookupError, HostError):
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
                    if mode == "fork" and row.get("parent") != server:
                        row["error"] = "not forked: the spare did not take the claim"
                    rows.append(row)
                    print(json.dumps(row), flush=True)
    finally:
        if server is not None:
            os.kill(server, signal.SIGTERM)
        subprocess.run(["rm", "-rf", str(root)], check=False)
    failed = [row for row in rows if "error" in row or any("FAIL" in str(v) for v in row.values())]
    print(f"\n{len(rows)} scenarios, {len(failed)} with a failure")


def main() -> None:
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
