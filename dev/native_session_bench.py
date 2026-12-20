"""Sample one offline workload in an isolated macOS test app with five real hosts.

    uv run --no-sync python dev/native_session_bench.py --app /tmp/.../Bench.app \
        --phase writing --view activity --seconds 30

Build with --out and a unique com.pcode.terminal.test... ID (see ui-loop).
The app itself can persist preferences for that ID. Use a fresh ID, or explicitly
reuse only a dedicated test domain. Each run starts with empty files and hosts.
Background submissions normally leave an idle selection on Results. Run one
phase per launch so a turn ending can't switch the next sample away from Activity.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

import psutil
from session_bench import sample

PHASES = ("idle", "waiting", "one-writing", "reasoning", "writing")


def executable(bundle: Path, reuse: bool) -> Path:
    bundle = bundle.resolve(strict=True)
    contents = bundle / "Contents"
    binary = contents / "MacOS/ghostty"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    if not (
        bundle.suffix == ".app"
        and re.fullmatch(r"com\.pcode\.terminal\.test[A-Za-z0-9.-]+", identifier)
        and binary.resolve() == binary
        and binary.is_file()
        and os.access(binary, os.X_OK)
    ):
        raise SystemExit("Expected an isolated --out com.pcode.terminal.test... app")
    if info.get("SUEnableAutomaticChecks") is not False:
        raise SystemExit("Use an --out test build with automatic updates disabled")
    if subprocess.check_output(["/usr/bin/lsappinfo", "find", f"bundleID={identifier}"]).strip():
        raise SystemExit(f"{identifier} is already running")
    if not reuse:
        prefs = subprocess.run(["/usr/bin/defaults", "read", identifier], capture_output=True)
        if prefs.returncode == 0:
            raise SystemExit(f"{identifier} already has preferences; use a fresh test bundle ID")
    return binary


def environment(root: Path) -> dict[str, str]:
    # No inherited credentials, hooks, provider settings or sockets.
    config = root / "config/pcode"
    for directory in (config, root / "workspace", root / "hosts", root / "sessions"):
        directory.mkdir(mode=0o700, parents=True)
    prefs = dict(
        default_model="test",
        session_naming="off",
        desktop_notifications="off",
        session_host_idle_minutes="off",
    )
    (config / "preferences.json").write_text(json.dumps(prefs))
    return dict(
        HOME=str(root),
        CFFIXED_USER_HOME=str(root),
        TMPDIR=str(root),
        PATH="/usr/bin:/bin:/usr/sbin:/sbin",
        LANG="en_US.UTF-8",
        SHELL="/bin/sh",
        XDG_CONFIG_HOME=str(root / "config"),
        XDG_STATE_HOME=str(root / "state"),
        XDG_DATA_HOME=str(root / "data"),
        XDG_CACHE_HOME=str(root / "cache"),
        PCODE_CONFIG_DIR=str(config),
        PCODE_HOST_DIR=str(root / "hosts"),
        PCODE_SESSION_DIR=str(root / "sessions"),
        PCODE_WORKSPACE="1",
        PCODE_COMMAND=str(Path(sys.executable).with_name("pcode")),
        PCODE_SPARE_HOST="0",
        PCODE_HUSH_LOGIN="1",
        PCODE_NO_UPDATE_CHECK="1",
        PCODE_NATIVE_COMPOSER="1",
        PCODE_BACKGROUND_LAUNCH="1",
    )


def run_host() -> None:
    """Entry point of the private pcode script. Only replace model resolution."""
    from pydantic_ai.models.function import DeltaThinkingPart, FunctionModel

    from pcode import agent, host

    stage = Path.home() / sys.argv[sys.argv.index("--id") + 1]

    async def respond(messages, info):
        if not stage.exists():
            stage.write_text("ready")
            yield "Ready for the offline performance check."
            return
        phase = os.environ["BENCH_PHASE"]
        duration = int(os.environ["BENCH_SECONDS"]) + 5
        start = time.monotonic()
        stage.write_text(phase)
        if phase == "waiting":
            await asyncio.sleep(duration)
        else:
            for i in range(duration * 30):
                await asyncio.sleep(max(0, start + (i + 1) / 30 - time.monotonic()))
                if phase == "reasoning":
                    yield {0: DeltaThinkingPart(content="consider ")}
                else:
                    yield "example " if i % 24 != 23 else "paragraph.\n\n"
        stage.write_text("finished")
        yield "Finished."

    def scripted(name):
        if name != "test":
            raise ValueError("Only the offline test model is available")
        return FunctionModel(stream_function=respond, model_name="test")

    agent.resolve_model = scripted
    host.main()


def stop(child: subprocess.Popen) -> None:
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def selected_view(tree: dict) -> str:
    # Results leaves the transcript mounted under an opacity-zero ancestor.
    def visible(node):
        if not node.get("hidden") and node.get("alpha", 1) > 0:
            yield node["class"]
            for child in node.get("children", []):
                yield from visible(child)

    classes = set(visible(tree))
    if "PCodeComposerTextView" not in classes:
        raise SystemExit("No native composer in the test window")
    if "PCodeTranscriptScrollView" in classes:
        return "activity"
    if "PCodeSelectableProseView" in classes:
        return "results"
    raise SystemExit("Cannot identify the selected session view")


def window(socket: Path, hosts: dict, *, select_activity: bool = False) -> tuple[str, bool, str]:
    import gdbg

    windows = gdbg.call(str(socket), {"cmd": "dump"}, timeout=5)["windows"]
    if len(windows) != 1:
        titles = [w["title"] for w in windows]
        raise SystemExit(f"Expected just the benchmark workspace; found windows: {titles}")
    workspace = windows[0]
    if workspace["key"]:
        raise SystemExit("Expected an inactive background workspace")
    selected = [identity for identity in hosts if identity in workspace["title"]]
    if len(selected) != 1:
        raise SystemExit("Cannot identify the selected benchmark host in the workspace title")
    tree = gdbg.call(str(socket), {"cmd": "views", "depth": 80}, timeout=5)["tree"]
    view = selected_view(tree)
    if select_activity and view == "results":
        # The switcher is centered directly above the mounted transcript. Send
        # one in-app click (not an OS event), then verify the view before sampling.
        def transcripts(node):
            if node["class"] == "PCodeTranscriptScrollView":
                yield node["frame"]
            for child in node.get("children", []):
                yield from transcripts(child)

        frames = list(transcripts(tree))
        if len(frames) != 1:
            raise SystemExit("Cannot locate a unique session view switcher")
        x, y, width, _ = frames[0]
        gdbg.call(str(socket), {"cmd": "click", "at": [x + width / 2 - 54, y - 16]}, timeout=5)
        time.sleep(0.5)
        return window(socket, hosts)
    return view, workspace["on_screen"], selected[0]


def hosts_ready(root: Path, hosts: dict, entries: dict, active: list[str], phase: str) -> bool:
    return (
        len(entries) == 5
        and entries.keys() == hosts.keys()
        and all(
            e.pid == hosts[i].pid
            and e.attached == 1
            and e.model == "test"
            and e.session_id
            and e.state == ("working" if i in active else "idle")
            and (root / i).read_text() == (phase if i in active else "ready")
            for i, e in entries.items()
        )
    )


def run(root: Path, stack: ExitStack, app: Path, phase: str, view: str, seconds: int) -> None:
    env = environment(root)
    # HostEntry.socket resolves PCODE_HOST_DIR in the calling process too.
    stack.enter_context(patch.dict(os.environ, env, clear=True))
    from pcode.host_protocol import list_hosts
    from pcode.remote import request_host

    workspace = root / "workspace"
    socket = root / "app.sock"
    children = []

    def spawn(*command, **extra):
        child = subprocess.Popen(
            command,
            cwd=workspace,
            env={**env, **extra},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            start_new_session=True,
        )
        stack.callback(stop, child)
        children.append(child)
        return psutil.Process(child.pid)

    # The app checks host argv; use an actual pcode entry script, not python -c.
    script = root / "pcode"
    script.write_text(
        f"import sys\nsys.path.insert(0, {str(Path(__file__).resolve().parent)!r})\n"
        "from native_session_bench import run_host\nrun_host()\n"
    )
    hosts = {}
    for _ in range(5):
        identity = uuid.uuid4().hex[:8]
        hosts[identity] = spawn(
            sys.executable,
            script,
            "--id",
            identity,
            "--workspace",
            workspace,
            "--model",
            "test",
            "--no-worktree",
            BENCH_PHASE=phase,
            BENCH_SECONDS=str(seconds),
        )

    def entries():
        return {e.id: e for e in list_hosts(include_conductor=True)}

    def until(ready):
        deadline = time.monotonic() + 45
        while not ready(entries()):
            if time.monotonic() >= deadline or any(c.poll() is not None for c in children):
                raise SystemExit("Test process exited or timed out waiting for benchmark readiness")
            time.sleep(0.1)

    def submit(ids, prompt):
        records = entries()
        for identity in ids:
            asyncio.run(request_host(records[identity], "submit", f"{prompt} {identity}", "queue"))

    until(lambda es: es.keys() == hosts.keys() and all(e.socket.exists() for e in es.values()))
    submit(hosts, "Offline performance check")
    until(lambda es: len(es) == 5 and all(e.turns and e.state == "idle" for e in es.values()))
    if any(e.outcome != "done" or not e.session_id for e in entries().values()):
        raise SystemExit("Offline warmup failed")
    # Ghostty parses even UserDefaults arguments as config errors and opens a panel.
    process = spawn(app, GHOSTTY_DEBUG_SOCKET=str(socket))
    until(lambda es: socket.exists() and len(es) == 5 and all(e.attached == 1 for e in es.values()))
    time.sleep(3)
    opened, _, selected_host = window(socket, hosts, select_activity=view == "activity")
    if opened != view:
        raise SystemExit(f"Requested {view} but the benchmark workspace shows {opened}")
    active = {"idle": [], "one-writing": [selected_host]}.get(phase, list(hosts))
    submit(active, phase)

    def ready(es):
        return all(c.poll() is None for c in children) and hosts_ready(
            root, hosts, es, active, phase
        )

    until(ready)
    time.sleep(1)
    status = window(socket, hosts)
    print(
        f"{phase}: view={status[0]}, on_screen={status[1]}, app={process.pid}, "
        f"selected={hosts[selected_host].pid}, hosts={[p.pid for p in hosts.values()]}",
        flush=True,
    )
    if status[0] != view or status[2] != selected_host or not ready(entries()):
        raise SystemExit("Unexpected view or host state; not sampling")
    sample({"host": list(hosts.values()), "app": [process]}, lambda: time.sleep(seconds))
    if not ready(entries()) or window(socket, hosts) != status:
        raise SystemExit("Discard sample: view, occlusion or host state changed")
    until(
        lambda es: (
            len(es) == 5
            and all(e.state == "idle" and e.turns == 1 + (i in active) for i, e in es.items())
        )
    )
    if any(e.outcome != "done" for e in entries().values()):
        raise SystemExit("Discard sample: failed offline turn")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--reuse-test-defaults", action="store_true")
    parser.add_argument("--phase", choices=PHASES, default="writing")
    parser.add_argument("--view", choices=("results", "activity"), default="results")
    parser.add_argument("--seconds", type=int, default=30)
    args = parser.parse_args()
    if sys.platform != "darwin" or args.seconds < 1:
        parser.error("Requires macOS and a positive sample duration")
    app = executable(args.app, args.reuse_test_defaults)
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
    with tempfile.TemporaryDirectory(dir="/tmp") as root, ExitStack() as stack:
        run(Path(root), stack, app, args.phase, args.view, args.seconds)


if __name__ == "__main__":
    main()
