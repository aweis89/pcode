"""Fixed work through one real offline host: CPU per streamed chunk.

    uv run --no-sync python dev/host_work_bench.py reasoning 3000
    uv run --no-sync python dev/host_work_bench.py writing 3000 --prof /tmp/w.prof

Starts one real host in disposable state (native_session_bench's environment)
with a scripted model, warms it up, then times one turn of CHUNKS deltas sent
back to back. Compare CPU per chunk across revisions: paced streams run on
slower cores, so their percent CPU per chunk is several times higher, but it
scales with this work. PACE=<seconds> sleeps between chunks instead; BASE=<src
dir> runs the host on another checkout's `src` (via PYTHONPATH).
"""

import asyncio
import os
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

import native_session_bench as bench
import psutil

phase, chunks = sys.argv[1], int(sys.argv[2])
PACE = os.environ.get("PACE", "0")
BASE = os.environ.get("BASE", "")
prof = sys.argv[sys.argv.index("--prof") + 1] if "--prof" in sys.argv else ""

HOST = f'''
import sys, os, asyncio, cProfile, atexit
from pathlib import Path
from pydantic_ai.models.function import DeltaThinkingPart, FunctionModel
from pcode import agent, host
stage = Path.home() / sys.argv[sys.argv.index("--id") + 1]
prof = {prof!r}
p = cProfile.Profile() if prof else None
if p: atexit.register(lambda: p.dump_stats(prof))
async def respond(messages, info):
    if not stage.exists():
        stage.write_text("ready"); yield "Ready."; return
    stage.write_text("{phase}")
    if p: p.enable()
    for i in range({chunks}):
        await asyncio.sleep(float(os.environ.get("PACE", "0")))
        if "{phase}" == "reasoning":
            yield {{0: DeltaThinkingPart(content="consider ")}}
        else:
            yield "example " if i % 24 != 23 else "paragraph.\\n\\n"
    if p: p.disable()
    stage.write_text("finished")
    yield "Finished."
def scripted(name):
    return FunctionModel(stream_function=respond, model_name="test")
agent.resolve_model = scripted
host.main()
'''

with tempfile.TemporaryDirectory(dir="/tmp") as root:
    root = Path(root)
    env = bench.environment(root)
    os.environ.clear()
    os.environ.update(env)
    from pcode.host_protocol import list_hosts
    from pcode.remote import request_host

    script = root / "pcode"
    script.write_text(HOST)
    ident = uuid.uuid4().hex[:8]
    child = subprocess.Popen(
        [
            sys.executable,
            script,
            "--id",
            ident,
            "--workspace",
            root / "workspace",
            "--model",
            "test",
            "--no-worktree",
        ],
        cwd=root / "workspace",
        env={**env, "PACE": PACE, **({"PYTHONPATH": BASE} if BASE else {})},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        start_new_session=True,
    )
    try:

        def entry():
            return next((e for e in list_hosts(include_conductor=True) if e.id == ident), None)

        def until(pred, limit=120):
            end = time.monotonic() + limit
            while not pred():
                if time.monotonic() > end or child.poll() is not None:
                    raise SystemExit("timeout/exit")
                time.sleep(0.02)

        until(lambda: (e := entry()) is not None and e.socket.exists())
        asyncio.run(request_host(entry(), "submit", "warm", "queue"))
        until(lambda: (e := entry()).turns and e.state == "idle")
        time.sleep(1.5)
        proc = psutil.Process(child.pid)
        t = proc.cpu_times()
        c0 = t.user + t.system
        w0 = time.monotonic()
        asyncio.run(request_host(entry(), "submit", phase, "queue"))
        until(lambda: (e := entry()).turns == 2 and e.state == "idle")
        t = proc.cpu_times()
        c1 = t.user + t.system
        w1 = time.monotonic()
        jsize = sum(f.stat().st_size for f in (root / "sessions").rglob("transcript.jsonl"))
        print(
            f"{phase} {chunks}: {c1 - c0:.3f} CPU-s ({(c1 - c0) / chunks * 1e6:.0f} us/chunk), "
            f"wall {w1 - w0:.2f}s, journal {jsize} bytes",
            flush=True,
        )
        child.terminate()
        child.wait(10)
    finally:
        if child.poll() is None:
            child.kill()
