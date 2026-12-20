"""Measure session costs without sending anything to a provider.

    uv run --no-sync python dev/session_bench.py idle --sessions 5 --seconds 30
    uv run --no-sync python dev/session_bench.py stream --sessions 5 --deltas 2000
    uv run --no-sync python dev/session_bench.py live --seconds 30

Idle starts real editor-only clients and offline hosts in startup_bench's disposable
workspace. Stream interleaves a fixed amount of thinking and text through real host
journals and RPC encoders in one process, excluding startup, transport and drawing.
Live samples existing app/host processes only; use the same window layout, active
session count and workload for comparisons. Child commands are not charged to hosts.
"""

from __future__ import annotations

import argparse
import asyncio
import ctypes
import sys
import tempfile
import time
from collections import defaultdict
from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace

import psutil
from startup_bench import Bench, cpu_seconds, prepare_hosts


def counters(process: psutil.Process) -> tuple[float, int | None, int | None, int | None]:
    if sys.platform == "darwin":
        # macOS sys/resource.h, rusage_info_v6 (fixed ABI): the 16-byte UUID
        # occupies the first two words. No privileged helper or sampling loop.
        usage = (ctypes.c_uint64 * 64)()
        lib = ctypes.CDLL(None)
        if lib.proc_pid_rusage(process.pid, 6, ctypes.byref(usage)) == 0:
            timebase = (ctypes.c_uint32 * 2)()
            lib.mach_timebase_info(ctypes.byref(timebase))
            cpu = (usage[2] + usage[3]) * timebase[0] / timebase[1] / 1e9
            return cpu, usage[9], usage[4], usage[42]
    try:
        times = process.cpu_times()
        return times.user + times.system, process.memory_info().rss, None, None
    except psutil.AccessDenied:
        # System services generally don't expose their energy counters.
        cpu = cpu_seconds(process.pid)
        if cpu is None:
            raise SystemExit(f"Cannot sample PID {process.pid}") from None
        return cpu, None, None, None


def sample(groups: dict[str, list[psutil.Process]], wait) -> None:
    def snapshot():
        data = {}
        for name, processes in groups.items():
            for process in processes:
                try:
                    if not process.is_running():
                        raise psutil.NoSuchProcess(process.pid)
                    data[process] = counters(process)
                except psutil.NoSuchProcess:
                    raise SystemExit(
                        f"{name} PID {process.pid} exited; repeat with a stable workload"
                    ) from None
        return data

    before = snapshot()
    start = time.monotonic()
    wait()
    elapsed = time.monotonic() - start
    after = snapshot()
    print(f"{elapsed:.1f}s, CPU as % of one core; process energy estimate, not battery draw")
    for name, processes in groups.items():
        used = memory = wakes = energy = 0
        native = has_memory = True
        for p in processes:
            cpu, size, wake, nj = after[p]
            cpu0, _, wake0, nj0 = before[p]
            used += cpu - cpu0
            if size is None:
                has_memory = False
            else:
                memory += size
            if None not in (wake, wake0, nj, nj0):
                wakes += wake - wake0
                energy += nj - nj0
            else:
                native = False
        # Darwin's physical footprint isn't RSS. If only some processes expose
        # native counters, use RSS for the whole group rather than mixing units.
        if has_memory and not native and any(after[p][2] is not None for p in processes):
            try:
                memory = sum(p.memory_info().rss for p in processes)
            except psutil.Error:
                has_memory = False
        print(f"{name} x{len(processes)}: {100 * used / elapsed:.2f}% CPU", end="")
        if not has_memory:
            print(" (memory and energy unavailable)")
            continue
        print(f", {memory / 2**20:.0f} MiB", end=" ")
        if native:
            print(
                f"footprint, {wakes / elapsed:.1f} package wakes/s, {energy / elapsed / 1e6:.1f} mW"
            )
        else:
            print("RSS (energy unavailable)")


def idle(count: int, seconds: float) -> None:
    with ExitStack() as stack:
        bench = Bench(str(Path(sys.executable).with_name("pcode")), direnv=False)
        stack.callback(bench.cleanup)
        sessions = prepare_hosts(bench, count)
        clients = []
        for session in sessions:
            client = bench.spawn("-c", session, expect=session)
            stack.callback(client.close)
            clients.append(client)
        bench.run(clients, timeout=60)
        bench.drain(clients, 3)
        hosts = {e.get("session_id"): e["pid"] for e in bench.hosts().values()}
        sample(
            {
                "host": [psutil.Process(hosts[s]) for s in sessions],
                "client": [psutil.Process(c.pid) for c in clients],
            },
            lambda: bench.drain(clients, seconds),
        )


def live(seconds: float) -> None:
    groups = defaultdict(list)
    for p in psutil.process_iter(["name"]):
        name = p.info["name"] or ""
        try:
            if name.startswith("python"):
                command = p.cmdline()
                if "pcode.host" in command and "--spare" not in command:
                    groups["host"].append(p)
            elif name == "ghostty" and "/pcode" in p.exe().lower():
                groups["app"].append(p)
            elif name.startswith("colorsync.displa") or name == "colorsyncd":
                label = "colorsyncd" if name == "colorsyncd" else "colorsync.displayservices"
                groups[label].append(p)
        except psutil.Error:
            continue
    if not groups:
        raise SystemExit("No Pcode hosts, app or display service found")
    sample(groups, lambda: time.sleep(seconds))


def stream(count: int, deltas: int) -> None:
    from pcode.host import HostEntry, SessionHost, _Client
    from pcode.rpc import Peer
    from pcode.sessions import SavedSession
    from pcode.stream_events import (
        EventTranslator,
        PartDeltaEvent,
        PartStartEvent,
        TextPartDelta,
        ThinkingPart,
        ThinkingPartDelta,
    )

    class Sink(Peer):
        """Exercise Peer.notify and broadcast, but discard encoded frames instead of queuing."""

        def __init__(self):
            self.closed = asyncio.Event()
            self._outgoing = self

        def put_nowait(self, data: bytes) -> None:
            pass

    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        streams = []
        for i in range(count):
            entry = HostEntry(id=f"bench{i}", pid=1, model="test", workspace=str(root))
            host = SessionHost(entry, root)
            session = SavedSession.create("test", root, root / "sessions")
            stack.callback(session.close)
            for index in range(2):
                client = _Client(host, index)
                client.peer = Sink()
                host.clients[index] = client
            host.transcript_observers.add(Sink())
            translator = EventTranslator(
                None, SimpleNamespace(run_id="r"), [], plan_preview=None, edit_preview=None
            )
            streams.append((host, session, translator))
        thinking = PartStartEvent(index=0, part=ThinkingPart(content=""))
        parts = [
            PartDeltaEvent(index=0, delta=ThinkingPartDelta(content_delta="thinking")),
            PartDeltaEvent(index=1, delta=TextPartDelta(content_delta="response")),
        ]
        start = time.process_time()
        for host, session, translator in streams:
            for event in translator.on_part_start(thinking):
                session.event(event, run_id="r")
                host.emit("turn_event", (event,), {})
        for part in parts:
            for _ in range(deltas):
                for host, session, translator in streams:
                    for event in translator.on_part_delta(part):
                        session.event(event, run_id="r")
                        host.emit("turn_event", (event,), {})
        calls = sum(len(host.buffer) for host, _, _ in streams)
        cpu = time.process_time() - start
        size = sum(s.journal_size() for _, s, _ in streams)
        print(
            f"{count} hosts x {2 * deltas} deltas: {cpu:.3f}s CPU, "
            f"{calls} catch-up calls, {size} journal bytes"
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("scenario", choices=("idle", "stream", "live"))
    parser.add_argument("--sessions", type=int, default=5, help="offline host count")
    parser.add_argument("--seconds", type=int, default=30, help="idle/live interval")
    parser.add_argument(
        "--deltas", type=int, default=2000, help="each of thinking and text per host"
    )
    args = parser.parse_args()
    if min(args.sessions, args.seconds, args.deltas) < 1:
        parser.error("session count, sample duration and delta count must be positive")
    if args.scenario == "idle":
        idle(args.sessions, args.seconds)
    elif args.scenario == "live":
        live(args.seconds)
    else:
        stream(args.sessions, args.deltas)


if __name__ == "__main__":
    main()
