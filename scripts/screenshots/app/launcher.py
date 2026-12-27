"""`pcode`, on a scripted model, for the Pcode.app docs screenshots.

Pcode.app starts each session's host by running `$PCODE_COMMAND --host
--spawn-only ...`, and that command starts the host as a separate process
(`python -P -m pcode.host`). A patch made in the spawning process never reaches
the host, so this file is both:

- the command (`pcode-demo` runs it): it points `spare_host.HOST_COMMAND` back
  at this file and then runs pcode's normal entry point, and
- the host (`--demo-host`): it installs the scripted model and runs
  `pcode.host.main`.

Everything else is real pcode: tools run in the demo repos, sessions are saved,
plans, sub-agents and jobs behave as they do on a real model.
"""

import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOST_FLAG = "--demo-host"
HOST_COMMAND = (sys.executable, "-P", str(Path(__file__).resolve()), HOST_FLAG)


def install_model() -> None:
    """Make every model name resolve to the scripted model."""
    # `-P` keeps the script's directory off sys.path; scene.py lives one up.
    for path in (HERE, HERE.parent):
        if str(path) not in sys.path:
            sys.path.insert(0, str(path))
    from pydantic_ai.profiles.anthropic import anthropic_model_profile
    from script import TITLES, TURNS, demo_model

    import pcode.agent
    import pcode.antigravity

    os.environ.setdefault("PCODE_CONTEXT_WINDOW", "1000000")
    models: dict[str, object] = {}

    def resolve(name: str):
        if name not in models:
            profile = anthropic_model_profile(name.split(":", 1)[-1])
            models[name] = demo_model(TURNS, TITLES, profile=profile)
        return models[name]

    pcode.agent.resolve_model = resolve
    pcode.antigravity.antigravity_model = lambda name, **_: resolve(name)
    install_catalog()
    install_gui_sandbox()


def install_gui_sandbox() -> None:
    """Answer the scripted session's `gui_*` calls from footage taken beforehand.

    The app being filmed may not use the sandbox itself: that would need its own macOS
    permissions, and a display inside the one it is on. `checkout/media` was recorded with the
    real tools, doing what these calls say (see README.md).
    """
    import asyncio
    import base64

    from script import SANDBOX_MEDIA

    from pcode.host import HostView

    media = Path(SANDBOX_MEDIA).expanduser()
    launches = 0

    async def gui_action(self, action: str, params: dict | None = None) -> dict:
        nonlocal launches
        params = params or {}
        await asyncio.sleep({"launch": 1.2, "status": 0}.get(action, 0.5))
        if action == "launch":
            launches += 1
            return {"ok": True, "pid": 4312, "name": "Acme Checkout", "windows": 1}
        if action == "screenshot":
            shot = media / ("before.png" if launches == 1 else "after.png")
            png = base64.b64encode(shot.read_bytes()).decode()
            return {"ok": True, "png_base64": png, "width": 800, "height": 918}
        if action == "record" and not params.get("on"):
            path = str(media / "checkout.mp4")
            return {"ok": True, "path": path, "message": f"Saved a 0:08 recording to {path}."}
        done = {
            "record": "Recording.",
            "type": f"Typed {len(params.get('text', ''))} character(s).",
            "click": f"Clicked ({params.get('x')}, {params.get('y')}).",
            "close": "Closed 1 app(s).",
        }
        return {"ok": True, "message": done.get(action, "Done."), "closed": [4312]}

    HostView.gui_action = gui_action


def install_catalog() -> None:
    """List the three subscription providers in the model picker.

    The real list is the providers with a login on this machine; the demo home
    has none, and Antigravity's own list comes from its CLI. Keep the list
    compact so all three providers fit in one picker screenshot at once.
    """
    import pcode.models

    providers = {"claude", "antigravity", "openai-codex"}
    curated = [
        "antigravity:gemini-4-neon",
        "antigravity:gemini-4-carbon",
        "claude:claude-opus-5-6",
        "claude:claude-sonnet-5-5",
        "claude:claude-haiku-5-5",
        "openai-codex:gpt-6.2-sol",
        "openai-codex:gpt-5.6-luna",
    ]

    def demo_catalog(active, current=None):
        names = list(curated)
        if current and current not in names:
            names.append(current)
        return sorted(names, key=lambda name: (name.split(":")[0], name))

    pcode.models.active_providers = lambda current: set(providers)
    pcode.models.model_catalog = demo_catalog


def usage_json(argv: list[str]) -> int:
    """`--usage-json PROVIDER`: the Plan Usage meters, from `script.USAGE`.

    The app runs this instead of asking a provider, so no account is read.
    """
    import json
    import time

    sys.path[:0] = [str(HERE), str(HERE.parent)]
    from script import USAGE

    target = next((arg for arg in argv if arg in USAGE), None)
    if target is None:
        print(f"no demo usage for {argv}", file=sys.stderr)
        return 2

    def stamp(value):
        """`reset_in` seconds become the absolute times the app reads."""
        if isinstance(value, list):
            return [stamp(item) for item in value]
        if not isinstance(value, dict):
            return value
        out = {key: stamp(item) for key, item in value.items()}
        if "reset_in" in out:
            out["reset_at"] = time.time() + out.pop("reset_in")
        return out

    print(json.dumps(stamp(USAGE[target]), separators=(",", ":")))
    return 0


def profile_auth(argv: list[str]) -> int:
    """`--profile-auth ...`: demo login status for Settings > Profiles."""
    import json

    if argv[:1] == ["status"] or (
        len(argv) >= 3 and argv[0] == "--profile" and argv[2] == "status"
    ):
        payload = {
            "profile_id": "default",
            "profile_name": "Default",
            "providers": {
                "claude": {
                    "signed_in": True,
                    "detail": "max plan · dev@acme.example",
                    "can_sign_out": True,
                },
                "openai-codex": {
                    "signed_in": True,
                    "detail": "Signed in · dev@acme.example",
                    "can_sign_out": True,
                },
                "antigravity": {
                    "signed_in": True,
                    "detail": "Signed in · dev@acme.example",
                    "can_sign_out": True,
                },
            },
        }
        print(json.dumps(payload, separators=(",", ":")))
        return 0
    from pcode.profiles import run_profile_auth_cli

    return run_profile_auth_cli(argv)


def name_as_host() -> None:
    """Show this process as `python -P -m pcode.host ARGS`, the host it stands in for.

    Pcode.app only connects a transcript to a process it recognizes as a host
    (`HostProcess.isPCodeOrHost`). Refused, it draws the half-written journal
    from disk once and never updates it.
    """
    from pcode import proctitle

    if sys.platform == "darwin":
        proctitle._overwrite([sys.orig_argv[0], "-P", "-m", "pcode.host", *sys.argv[2:]])


def main() -> None:
    if sys.argv[1:2] == ["--usage-json"]:
        raise SystemExit(usage_json(sys.argv[2:]))
    if sys.argv[1:2] == ["--profile-auth"]:
        raise SystemExit(profile_auth(sys.argv[2:]))
    if sys.argv[1:2] == ["--history-search-serve"]:
        from pcode.history_serve import serve

        raise SystemExit(serve())
    # A spare host is forked from a process that never ran `install_model`.
    os.environ["PCODE_SPARE_HOST"] = "0"
    from pcode import spare_host

    # A host restarting itself (`/restart`) starts its successor the same way.
    spare_host.HOST_COMMAND = HOST_COMMAND
    install_model()  # `pcode -p` runs its turn in this process.
    if sys.argv[1:2] == [HOST_FLAG]:
        from pcode.host import main as host_main

        name_as_host()
        host_main(sys.argv[2:])
        return
    from pcode.app import main as pcode_main

    sys.argv[0] = "pcode"
    pcode_main()


if __name__ == "__main__":
    main()
