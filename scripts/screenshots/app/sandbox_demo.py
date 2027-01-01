#!/usr/bin/env python3
"""Set up the GUI Sandbox demo: one Mac app project and one scripted session that fixes it.

    sandbox_demo.py setup    # wipe and rebuild the demo home, and write its `run` script

Then film it with the sandbox itself, from a Pcode session: `gui_launch` the printed `run`
script, open acme-shop, send `script.SANDBOX_PROMPT` and record. See README.md. Needs
DOCSHOTS_ROOT, DOCSHOTS_BUNDLE_ID and DOCSHOTS_APP, so it can't touch another session's home.
"""

import argparse
import os
import shlex
import shutil
import sys
from pathlib import Path

for name in ("DOCSHOTS_ROOT", "DOCSHOTS_BUNDLE_ID", "DOCSHOTS_APP"):
    if not os.environ.get(name):
        raise SystemExit(f"set {name} first (see README.md)")

# script.py needs scene.py, one folder up.
sys.path.insert(1, str(Path(__file__).resolve().parents[1]))

import script  # noqa: E402
import shots  # noqa: E402
import world  # noqa: E402

CHECKOUT = shots.HERE / "checkout"
MAKEFILE = """\
APP = build/Acme Checkout.app/Contents/MacOS

build:
\t@mkdir -p "$(APP)"
\t@xcrun swiftc -parse-as-library Checkout.swift -o "$(APP)/Checkout"
\t@echo "Built Acme Checkout.app"

.PHONY: build
"""


def check_targets() -> None:
    """`setup` deletes the folder, stops the app and clears its settings: only ever a demo's."""
    root, app = shots.ROOT.resolve(), shots.APP.resolve()
    if Path("/private/tmp") not in root.parents:
        raise SystemExit("DOCSHOTS_ROOT must be a folder inside /tmp")
    if Path("/private/tmp") not in app.parents or root in app.parents:
        raise SystemExit("DOCSHOTS_APP must be a copy inside /tmp, and not inside DOCSHOTS_ROOT")
    if shots.BUNDLE_ID == "com.pcode.terminal" or not shots.BUNDLE_ID.startswith("com.pcode."):
        raise SystemExit("DOCSHOTS_BUNDLE_ID must be the demo copy's own, such as com.pcode.demo")


def setup() -> None:
    check_targets()
    root = shots.ROOT
    shots.quit_app(argparse.Namespace())
    shutil.rmtree(root, ignore_errors=True)
    files = {
        "Checkout.swift": (CHECKOUT / "Checkout.swift").read_text(),
        "Makefile": MAKEFILE,
        ".gitignore": "build/\n",
    }
    world.write_project(root / "acme-shop", files)
    media = root / script.SANDBOX_MEDIA.removeprefix("~/")
    shutil.copytree(CHECKOUT / "media", media)
    shots.pcode("config", "set", "model", shots.MODEL, cwd=root / "acme-shop")
    shots.pcode("config", "set", "show_thinking", "scrollback", cwd=root / "acme-shop")
    shots.defaults("delete", shots.BUNDLE_ID)
    shots.defaults("write", shots.BUNDLE_ID, "NSWindow Frame PCodeWorkspace", shots.FRAME)
    shots.defaults("write", shots.BUNDLE_ID, "SUEnableAutomaticChecks", "-bool", "false")
    shots.defaults("write", shots.BUNDLE_ID, "SUHasLaunchedBefore", "-bool", "true")
    shots.write_ghostty_config("dark")
    shots.seed_usage_cache()
    # The sandbox starts a program without a say in its environment, so this sets it.
    env = shots.demo_env() | {"PCODE_BACKGROUND_LAUNCH": "1", "PCODE_DEMO_DELAY": "0.12"}
    settings = " ".join(shlex.quote(f"{key}={value}") for key, value in env.items())
    run = root / "run"
    binary = shots.APP / "Contents/MacOS/ghostty"
    run.write_text(f"#!/bin/sh\ncd {root}\nexec env -i {settings} {shlex.quote(str(binary))}\n")
    run.chmod(0o755)
    print(run)


if __name__ == "__main__":
    if sys.argv[1:] != ["setup"]:
        raise SystemExit(__doc__)
    setup()
