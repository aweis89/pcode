#!/usr/bin/env python3
"""Set up the demo world for the Pcode.app docs screenshots, and drive the test app.

    shots.py setup            # wipe and rebuild /tmp/pcode-appshots, seed saved sessions
    shots.py launch [--light] [--foreground]  # start the isolated test app
    shots.py capture [--light]                # take the shots (foreground only)
    shots.py g dump           # any scripts/gdbg.py command against that socket
    shots.py quit             # stop the test app and every host it started

See README.md beside this file for the whole procedure.
"""

import argparse
import contextlib
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
sys.path[:0] = [str(HERE), str(HERE.parent)]  # scene.py and run.py live one up

import script  # noqa: E402
import world  # noqa: E402

ROOT = world.ROOT
BUNDLE_ID = "com.pcode.terminal.docshots"
APP = Path(os.environ.get("DOCSHOTS_APP", "/tmp/pcode-docshots/PcodeDocshots.app"))
SOCKET = ROOT / "app-debug.sock"
COMMAND = HERE / "pcode-demo"
GDBG = REPO / "scripts" / "gdbg.py"
MODEL = "claude:claude-opus-5-5"
OUT = REPO / "docs" / "assets" / "screenshots" / "app"
# Window frame in screen points (x y w h) and the screen it was saved on.
FRAME = "36 40 1440 900 0 0 1512 949 "
SITE_PORT = 8765

CODEX = "openai-codex:gpt-6.2-sol"
GEMINI = "antigravity:gemini-4-neon"
# Saved sessions the sidebar lists besides the live ones: project, prompt, model,
# age, then flags ("unread", "starred", "archived", "keep_edits").
SEEDS = [
    ("acme-api", script.TOTALS_PROMPT, MODEL, timedelta(hours=3), ("starred",)),
    ("acme-api", script.FLAKY_PROMPT, MODEL, timedelta(minutes=26), ("unread",)),
    ("acme-api", script.PY314_PROMPT, CODEX, timedelta(days=2), ()),
    ("acme-api", script.RENAME_PROMPT, MODEL, timedelta(days=6), ("archived",)),
    ("acme-api", script.FIX_PROMPT, MODEL, timedelta(minutes=8), ("keep_edits",)),
    ("acme-web", script.BADGE_PROMPT, CODEX, timedelta(hours=1), ("unread",)),
    ("acme-web", script.HISTORY_PROMPT, MODEL, timedelta(days=1), ()),
    ("acme-web", script.DARK_PROMPT, GEMINI, timedelta(days=4), ()),
    ("acme-infra", script.CI_PROMPT, GEMINI, timedelta(hours=5), ()),
    ("acme-infra", script.DEPLOY_PROMPT, MODEL, timedelta(days=3), ()),
]

GHOSTTY_CONFIG = """\
# Written by scripts/screenshots/app/shots.py.
window-theme = {appearance}
theme = "{theme}"
"""


def demo_env() -> dict[str, str]:
    """A bare environment with HOME and every pcode directory under ROOT.

    Built from nothing, not from `os.environ`: an agent shell carries tokens and
    a work identity that the hosts (and the commands they run) must not see.
    CFFIXED_USER_HOME makes AppKit treat ROOT as home too, so the app shows
    `~/acme-api` and keeps its Application Support files there.
    """
    root = str(ROOT)
    return {
        "PATH": f"{REPO}/.venv/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
        "LANG": "en_US.UTF-8",
        "TERM": "xterm-256color",
        "USER": "demo",
        "LOGNAME": "demo",
        "SHELL": "/bin/zsh",
        "HOME": root,
        "CFFIXED_USER_HOME": root,
        "XDG_CONFIG_HOME": f"{root}/.config",
        "XDG_STATE_HOME": f"{root}/.local/state",
        "XDG_DATA_HOME": f"{root}/.local/share",
        "XDG_CACHE_HOME": f"{root}/.cache",
        "PCODE_CONFIG_DIR": f"{root}/.config/pcode",
        "PCODE_HOST_DIR": f"{root}/.local/state/pcode/hosts",
        "PCODE_SESSION_DIR": f"{root}/.local/state/pcode/sessions",
        "PCODE_COMMAND": str(COMMAND),
        "GIT_AUTHOR_NAME": "Demo",
        "GIT_AUTHOR_EMAIL": "demo@example.com",
        "GIT_COMMITTER_NAME": "Demo",
        "GIT_COMMITTER_EMAIL": "demo@example.com",
        "GHOSTTY_DEBUG_SOCKET": str(SOCKET),
    }


def defaults(*args: str) -> None:
    subprocess.run(["defaults", *args], check=False, capture_output=True)


def pcode(*args: str, cwd: Path) -> str:
    done = subprocess.run(
        [str(COMMAND), *args], cwd=cwd, env=demo_env(), capture_output=True, text=True
    )
    if done.returncode:
        raise SystemExit(f"pcode {' '.join(args)} failed:\n{done.stdout}\n{done.stderr}")
    return done.stdout


def title_for(prompt: str) -> str:
    return next(title for key, title in script.TITLES.items() if key in prompt)


def seed_sessions() -> dict[str, list[str]]:
    """Run each seed's turn with `pcode -p`, then age and title its session.

    Returns the session IDs by flag. `-p` never asks for a title, and a
    session's times are when it ran, so both are written into `session.json`.
    """
    sessions = ROOT / ".local/state/pcode/sessions"
    flagged: dict[str, list[str]] = {
        "unread": [],
        "starred": [],
        "archived": [],
        "keep_edits": [],
        "all": [],
    }
    for project, prompt, model, age, flags in SEEDS:
        before = set(sessions.iterdir()) if sessions.exists() else set()
        pcode("--model", model, "--no-worktree", "-p", prompt, cwd=ROOT / project)
        if "keep_edits" not in flags:
            world.reset_project(ROOT / project)
        (directory,) = set(sessions.iterdir()) - before
        path = directory / "session.json"
        info = json.loads(path.read_text())
        when = datetime.now(UTC) - age
        info["title"] = title_for(prompt)
        info["created"] = (when - timedelta(minutes=4)).isoformat()
        info["updated"] = when.isoformat()
        info["context"] = "24k/1M"
        if "archived" in flags:
            info["archived_at"] = when.isoformat()
        path.write_text(json.dumps(info, indent=2))
        os.utime(path, (when.timestamp(), when.timestamp()))
        flagged["all"].append(info["id"])
        for flag in flags:
            flagged[flag].append(info["id"])
        print(f"seeded {project}: {info['title']}")
    return flagged


# The Task Board's Backlog and Done cards for acme-api: title, body, done, from_fix.
# Sessions add their own cards (Running, Inbox) without a task file.
TASKS = [
    (
        "Add pagination to GET /orders",
        "Cursor based, 50 per page. The web app needs it.",
        False,
        False,
    ),
    (
        "Reject discounts outside 0-100",
        "Raise ValueError in Order.__post_init__ when discount is negative or above 100.",
        False,
        True,
    ),
    ("Document the CSV export columns", "One table in docs/export.md.", False, False),
    ("Add a catalog lookup endpoint", "GET /products/<sku>.", True, False),
    ("Return 404 for unknown orders", "", True, False),
]
SEED_TASKS = """
import json, sys
from pcode.tasks import TaskStore
store = TaskStore(sys.argv[1])
fix_id = sys.argv[3]
for title, body, done, from_fix in json.loads(sys.argv[2]):
    task = store.create(title, body=body, discovered_from=fix_id if from_fix else "")
    if done:
        store.update(task.id, done=True)
"""


def seed_tasks(fix_session_id: str = "") -> None:
    subprocess.run(
        [
            sys.executable,
            "-c",
            SEED_TASKS,
            str(ROOT / "acme-api"),
            json.dumps(TASKS),
            fix_session_id,
        ],
        env=demo_env(),
        check=True,
    )


def seed_usage_cache() -> None:
    """Have the title bar show all three providers' meters from the first launch.

    It shows the active session's provider plus any used in the last 14 days,
    which the app remembers in this cache. The numbers themselves come from
    `pcode-demo --usage-json` (launcher.py), never from here.
    """
    # JSONEncoder's default Date: seconds since 2001-01-01.
    now = (datetime.now(UTC) - datetime(2001, 1, 1, tzinfo=UTC)).total_seconds()
    cache = {
        "usageByProvider": {},
        "lastUpdatedByProvider": {},
        "lastUsedByProvider": {
            "claude": now,
            "openai-codex": now - 3600,
            "antigravity": now - 7200,
        },
        "lastModelByProvider": {"claude": MODEL, "openai-codex": CODEX, "antigravity": GEMINI},
    }
    data = json.dumps(cache).encode().hex()
    defaults("write", BUNDLE_ID, "PCodeUsageStoreCache", "-data", data)


def write_ghostty_config(appearance: str) -> None:
    config = ROOT / ".config/ghostty/config"
    config.parent.mkdir(parents=True, exist_ok=True)
    light = os.environ.get("DOCSHOTS_LIGHT_THEME", "GitHub Light Default")
    dark = os.environ.get("DOCSHOTS_DARK_THEME", "GitHub Dark Default")
    theme = light if appearance == "light" else dark
    config.write_text(GHOSTTY_CONFIG.format(appearance=appearance, theme=theme))
    defaults(
        "write",
        BUNDLE_ID,
        "NSRequiresAquaSystemAppearance",
        "-bool",
        "true" if appearance == "light" else "false",
    )


def setup(args: argparse.Namespace) -> None:
    quit_app(args)
    shutil.rmtree(ROOT, ignore_errors=True)
    world.build()
    pcode("config", "set", "model", MODEL, cwd=ROOT)
    flagged = seed_sessions()
    seed_tasks(flagged["keep_edits"][0] if flagged["keep_edits"] else "")
    write_ghostty_config("dark")
    # What the app remembers: its bundle ID's defaults, not a file under ROOT.
    defaults("delete", BUNDLE_ID)
    defaults("write", BUNDLE_ID, "NSWindow Frame PCodeWorkspace", FRAME)
    defaults("write", BUNDLE_ID, "SUEnableAutomaticChecks", "-bool", "false")
    defaults("write", BUNDLE_ID, "SUHasLaunchedBefore", "-bool", "true")
    seen = []
    for identity in flagged["all"]:
        seen += [identity, "-int", "0" if identity in flagged["unread"] else "1"]
    defaults("write", BUNDLE_ID, "PCodeWorkspaceLastSeenTurns", "-dict", *seen)
    defaults("write", BUNDLE_ID, "PCodeWorkspaceLastSeenTurnsSeeded", "-bool", "true")
    defaults("write", BUNDLE_ID, "PCodeWorkspaceStarredSessions", "-array", *flagged["starred"])
    defaults("write", BUNDLE_ID, "PCodeWorkspaceInactiveFoldersExpanded", "-bool", "true")
    defaults("write", BUNDLE_ID, "PCodeConductorScope", "currentProject")
    seed_usage_cache()
    (ROOT / "sessions.json").write_text(json.dumps(flagged, indent=2))


def g(*args: str, check: bool = True, timeout: float = 90) -> str:
    """Run a gdbg.py command against the test app's socket."""
    done = subprocess.run(
        [sys.executable, "-I", str(GDBG), "--socket", str(SOCKET), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check and done.returncode:
        raise SystemExit(f"gdbg {' '.join(args)}: {done.stdout}{done.stderr}")
    return done.stdout


def raw(request: dict, **kwargs) -> dict:
    return json.loads(g("raw", json.dumps(request), check=False, **kwargs) or "{}")


def menu(title: str) -> None:
    """Choose a main-menu item by title, as clicking it would."""
    reply = raw({"cmd": "menu", "title": title})
    if not reply.get("ok"):
        raise SystemExit(f"menu {title!r}: {reply.get('error')}")
    time.sleep(0.6)


def keys(*names: str) -> None:
    g("key", *names)


def say(text: str, *, send: bool = True) -> None:
    """Type into the focused composer. `type` is one key at a time and times out
    on long text, so it goes in chunks.
    """
    words = text.split(" ")
    for start in range(0, len(words), 6):
        chunk = " ".join(words[start : start + 6])
        g("type", chunk + (" " if start + 6 < len(words) else ""))
    if send:
        keys("enter")


def new_session(project: str, prompt: str, *, wait: float) -> None:
    """Open the project picker, pick `project` and send `prompt` as the first turn."""
    menu("New Session")
    time.sleep(1)
    g("type", project)
    time.sleep(0.5)
    keys("enter")
    time.sleep(4)  # The host starts; the composer has focus once the pane is up.
    say(prompt)
    time.sleep(wait)


STAGE = Path("/tmp/pcode-docshots")


def snap(
    name: str,
    *,
    rect: tuple | None = None,
    window: int | None = None,
    backdrop: tuple[int, int, int] | None = None,
) -> Path:
    """Save `OUT/name.png` at full backing resolution.

    `gdbg snap` only writes under `/tmp`, `$TMPDIR`, or `~/.local/state/pcode/snapshots`,
    so stage in `STAGE` and move into `OUT`. Pass `backdrop` for vibrancy popovers
    (`_NSPopoverWindow`) whose blur renders transparent in offscreen snapshots.
    """
    STAGE.mkdir(parents=True, exist_ok=True)
    OUT.mkdir(parents=True, exist_ok=True)
    staged = STAGE / f"{name}.png"
    path = OUT / f"{name}.png"
    args = ["snap", "--retina"]
    if rect:
        args += ["--rect", *map(str, rect)]
    if window is not None:
        args += ["-w", str(window)]
    g(*args, str(staged))
    from PIL import Image

    im = Image.open(staged)
    if backdrop is not None:
        fg = im.convert("RGBA")
        bg = Image.new("RGBA", fg.size, (*backdrop, 255))
        bg.alpha_composite(fg)
        im = bg.convert("RGB")
    elif im.mode == "RGBA" and im.getextrema()[3] == (255, 255):
        im = im.convert("RGB")
    im.save(path, format="PNG", optimize=True, compress_level=9)
    print(path.relative_to(REPO))
    return path


def serve_site() -> None:
    """Serve ROOT/site on localhost for the Browser tab shots."""
    site_dir = str(ROOT / "site")
    if not pids(site_dir):
        subprocess.Popen(
            [
                sys.executable,
                "-m",
                "http.server",
                str(SITE_PORT),
                "--bind",
                "127.0.0.1",
                "--directory",
                site_dir,
            ],
            cwd=ROOT / "site",
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )


# Window points (from the top-left of the 1440x900 window) read off snapshots.
# Only the ones marked "seen" were confirmed; the rest are where the control
# should be and need a look on the first foreground run (`shots.py g hit X Y`).
SIDEBAR_W = 250  # seen
TITLE_H = 32  # seen
USAGE_PILL = (1170, 16)  # seen: "Claude 34% ... AGY 12%"
CONDUCTOR_TOGGLE = (1392, 16)  # seen
INSPECTOR_TOGGLE = (1418, 16)  # seen
COMPOSER = (470, 770, 750, 130)  # seen without the inspector: strip + input + pills
ARCHIVED_FOOTER = (58, 887)  # seen


def click(x: float, y: float, *, count: int = 1) -> None:
    """A click only reaches SwiftUI controls while the app is active and key."""
    g("click", str(x), str(y), "--count", str(count))
    time.sleep(0.8)


def slash(command: str, wait: float = 1.5) -> None:
    """Run a slash command in the focused composer."""
    g("type", command)
    time.sleep(0.4)
    keys("enter")
    time.sleep(wait)


def capture(args: argparse.Namespace) -> None:
    """Take every shot for one appearance (`--light` or dark).

    Runs its own fresh `setup` and foreground launches so dark and light runs
    produce matching 1:1 pairs. Must run foreground (takes focus until done).
    """
    light = bool(args.light)
    suffix = "-light" if light else "-dark"
    popover_bg = (246, 248, 250) if light else (28, 33, 40)
    launch_args = argparse.Namespace(light=light, foreground=True)

    setup(args)
    serve_site()
    launch(launch_args)
    time.sleep(2.0)

    # 1. Project picker, draft session, composer menus and multi-provider model picker.
    snap(f"open-a-project{suffix}")
    keys("enter")
    time.sleep(4.0)
    snap(f"new-session-draft{suffix}")

    g("type", "/")
    time.sleep(1.0)
    snap(f"slash-menu{suffix}", rect=(450, 470, 800, 430))
    keys("escape", "backspace")
    time.sleep(0.4)

    g("type", "@")
    time.sleep(1.0)
    snap(f"at-menu{suffix}", rect=(450, 470, 800, 430))
    keys("escape", "backspace")
    time.sleep(0.4)

    keys("cmd+l")
    time.sleep(1.0)
    snap(f"model-picker{suffix}", window=1, backdrop=popover_bg)
    keys("escape")
    time.sleep(0.4)

    # 2. Live running session (`Add CSV export`) with parallel cross-provider
    # sub-agents (`gemini-4-neon`, `gpt-6.2-sol`) and a background job.
    say(script.CSV_PROMPT)
    time.sleep(14.0)
    # Capture the default split while still connected to the original live workers.
    snap(f"subagent-overview{suffix}")

    # Relaunch app only (hosts stay alive) so live transcript and Activity load
    # cleanly from the host and disk journal.
    launch(launch_args)
    time.sleep(2.0)
    raw({"cmd": "activate"})
    time.sleep(0.3)

    # 3. Activity tab, sub-agent detail, live background job output, status strip.
    click(100, 131)  # Add CSV export (running row under acme-api)
    time.sleep(2.5)
    click(*INSPECTOR_TOGGLE)
    time.sleep(0.8)
    click(1030, 50)  # Activity tab
    time.sleep(1.5)
    snap(f"activity-overview{suffix}")
    snap(f"composer-status-strip{suffix}", rect=(260, 774, 670, 52))

    click(1150, 325)  # Expand gpt-6.2-sol sub-agent detail
    time.sleep(0.8)
    snap(f"subagent-detail{suffix}")
    click(1150, 325)
    time.sleep(0.4)

    click(1095, 86)  # Tools sub-tab
    time.sleep(0.8)
    click(1150, 315)  # Expand watching export tests (BG)
    time.sleep(0.8)
    snap(f"command-live-output{suffix}")

    # 4. Flagship Hero (`Fix percentage discounts`), sidebar, Files Diff & Source.
    menu("Find Session…")
    time.sleep(0.5)
    g("type", "Fix percentage")
    time.sleep(0.8)
    keys("enter")
    time.sleep(1.5)
    click(445, 90)  # Done (close sidebar search)
    time.sleep(0.5)

    click(975, 50)  # Files tab
    time.sleep(1.2)
    snap(f"hero{suffix}")
    snap(f"sidebar-overview{suffix}", rect=(0, 0, 252, 900))
    snap(f"sidebar-inbox{suffix}", rect=(0, 0, 252, 900))
    snap(f"inspector-files-diff{suffix}")
    snap(f"usage{suffix}", rect=(720, 0, 720, 46))

    click(1345, 86)  # Source mode
    time.sleep(0.8)
    click(990, 146)  # acme/orders.py
    time.sleep(0.8)
    snap(f"inspector-files-editor{suffix}")
    click(1290, 86)  # Back to Diff
    time.sleep(0.4)

    # 5. Inspector Browser on the local Acme Supply demo page.
    url = f"http://127.0.0.1:{SITE_PORT}/"
    raw({"cmd": "browser", "action": "navigate", "params": {"url": url}})
    time.sleep(2.5)
    click(600, 100)  # Neutral click to clear web-view focus ring
    time.sleep(0.5)
    snap(f"inspector-browser{suffix}")
    click(1420, 50)  # Close inspector
    time.sleep(0.6)

    # 6. Wide transcript, composer, usage panel, plan gutter card, expanded tools,
    # side thread (/side) and Peek card.
    snap(f"transcript{suffix}", rect=(SIDEBAR_W, TITLE_H, 1440 - SIDEBAR_W, 900 - TITLE_H))
    snap(f"composer{suffix}", rect=(450, 750, 800, 150))

    click(*USAGE_PILL)
    time.sleep(0.8)
    snap(f"usage-popover{suffix}", rect=(948, 0, 492, 760))
    click(*USAGE_PILL)
    time.sleep(0.4)

    click(1025, 795)  # Plan 4/4 pill -> docked Plan gutter card
    time.sleep(0.8)
    snap(f"plan-gutter-card{suffix}")
    click(1025, 795)
    time.sleep(0.4)

    click(620, 270)  # Expand "> 7 tools" group
    time.sleep(0.8)
    snap(
        f"transcript-tools-expanded{suffix}",
        rect=(SIDEBAR_W, TITLE_H, 1440 - SIDEBAR_W, 900 - TITLE_H),
    )
    click(620, 270)
    time.sleep(0.4)

    click(1085, 795)  # Side thread button
    time.sleep(1.2)
    say(script.BTW_PROMPT)
    time.sleep(4.0)
    snap(f"side-thread{suffix}")
    click(1412, 56)  # Close side thread (>>)
    time.sleep(0.6)

    raw({"cmd": "peek"})
    time.sleep(2.0)
    snap(f"peek-card{suffix}")
    raw({"cmd": "peek", "dismiss": True})
    time.sleep(0.5)

    # 7. Global Browser, Task Board and Task Sheet.
    menu("Global Browser")
    time.sleep(1.0)
    click(650, 54)
    time.sleep(0.4)
    g("type", url)
    time.sleep(0.3)
    keys("enter")
    time.sleep(2.5)
    snap(f"global-browser{suffix}")
    menu("Global Browser")
    time.sleep(0.6)

    menu("Task Board")
    time.sleep(1.5)
    snap(f"board-overview{suffix}")
    click(360, 190)  # First Backlog card -> Task Sheet
    time.sleep(1.0)
    snap(f"board-task-sheet{suffix}", window=0)
    keys("escape")
    time.sleep(0.5)
    menu("Task Board")
    time.sleep(0.6)

    # 8. Conductor docked (scoped to acme-api) and Summarize Inbox result.
    menu("Conductor")
    time.sleep(2.0)
    snap(f"conductor-docked{suffix}")
    say(
        "Summarize my Inbox for acme-api and tell me which sessions are "
        "actually done vs still need me."
    )
    time.sleep(8.0)
    menu("Conductor")
    time.sleep(0.6)

    # Relaunch app only so Conductor's report reloads cleanly from disk.
    launch(launch_args)
    time.sleep(2.0)
    menu("Find Session…")
    time.sleep(0.5)
    g("type", "Fix percentage")
    time.sleep(0.8)
    keys("enter")
    time.sleep(1.5)
    click(445, 90)
    time.sleep(0.5)

    menu("Conductor")
    time.sleep(1.5)
    snap(f"conductor-summarize-inbox{suffix}")
    menu("Conductor")
    time.sleep(0.6)

    # 9. Full-text sidebar search and Find Session.
    click(19, 54)  # Search icon
    time.sleep(0.8)
    click(140, 120)  # All Projects
    time.sleep(0.4)
    g("type", "discount")
    time.sleep(2.0)
    snap(f"session-search{suffix}", rect=(0, 0, 480, 900))
    click(445, 90)  # Done
    time.sleep(0.5)

    menu("Find Session…")
    time.sleep(0.5)
    g("type", "order")
    time.sleep(1.0)
    snap(f"find-session{suffix}")
    click(445, 90)
    time.sleep(0.5)

    # 10. All four Settings tabs.
    tabs = {
        "general": "general",
        "profiles": "profiles",
        "browser": "browser",
        "languageServers": "language-servers",
    }
    for tab, name in tabs.items():
        raw({"cmd": "settings", "action": "hide"})
        time.sleep(0.3)
        defaults("write", BUNDLE_ID, "PCodeSettingsTab", tab)
        raw({"cmd": "settings"})
        time.sleep(1.8)
        snap(f"settings-{name}{suffix}", window=0)
    raw({"cmd": "settings", "action": "hide"})


def launch(args: argparse.Namespace) -> None:
    quit_app(args, hosts=False)
    write_ghostty_config("light" if args.light else "dark")
    env = demo_env()
    if not args.foreground:
        # Behind the user's windows, never taking focus. The app then pauses
        # live transcripts and animations (see README: "Visibility").
        env["PCODE_BACKGROUND_LAUNCH"] = "1"
    for name in ("PCODE_DEBUG_PLAN_FILE", "PCODE_DEBUG_ACTIVITY_FILE"):
        if os.environ.get(name):
            env[name] = os.environ[name]
    binary = APP / "Contents/MacOS/ghostty"
    # cwd: the Debug build drops a `default.profraw` wherever it starts.
    with open(ROOT / "app.log", "a") as log:
        subprocess.Popen(
            [str(binary)], cwd=ROOT, env=env, stdout=log, stderr=log, start_new_session=True
        )
    # Verify the test bundle owns the socket before driving it.
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        reply = raw({"cmd": "ping"}, timeout=5)
        if reply.get("ok"):
            if reply.get("bundle") != BUNDLE_ID:
                raise SystemExit(f"{SOCKET} answers for {reply.get('bundle')}, not the test app")
            time.sleep(2)
            print(g("dump"))
            return
        time.sleep(0.3)
    raise SystemExit(f"the app never opened {SOCKET}; see {ROOT / 'app.log'}")


def pids(pattern: str) -> list[int]:
    found = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True)
    return [int(pid) for pid in found.stdout.split()]


def quit_app(args: argparse.Namespace, hosts: bool = True) -> None:
    """Stop the test app, by its bundle path, and with `hosts` what it started:
    its session hosts, then anything else whose command line names ROOT (job
    supervisors, the site's server). Never a broad pattern: the user's own
    Pcode.app and hosts are running on this machine too.
    """
    signal_all([f"{APP}/Contents/MacOS/"], signal.SIGTERM)
    deadline = time.monotonic() + 5
    while pids(f"{APP}/Contents/MacOS/") and time.monotonic() < deadline:
        time.sleep(0.1)
    SOCKET.unlink(missing_ok=True)
    if not hosts:
        return
    if ROOT.exists():
        # The demo environment's host directory holds only the test app's hosts.
        subprocess.run(
            [str(COMMAND), "--kill-hosts", "all"], cwd=ROOT, env=demo_env(), capture_output=True
        )
    leftovers = [f"{ROOT.resolve()}/", f"{ROOT}/"]
    signal_all(leftovers, signal.SIGTERM)
    time.sleep(1)
    signal_all(leftovers, signal.SIGKILL)


def signal_all(patterns: list[str], sig: int) -> None:
    for pattern in patterns:
        for pid in pids(pattern):
            if pid != os.getpid():
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    os.kill(pid, sig)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("setup", help="rebuild the demo world and seed saved sessions")
    p = sub.add_parser("launch", help="start the test app")
    p.add_argument("--light", action="store_true", help="light appearance")
    p.add_argument(
        "--foreground",
        action="store_true",
        help="bring the window to the front and take focus (needed for real shots)",
    )
    p = sub.add_parser("capture", help="setup, launch in foreground, and capture all shots")
    p.add_argument("--light", action="store_true", help="the -light variants only")
    sub.add_parser("quit", help="stop the test app and its hosts")
    p = sub.add_parser("g", help="run a gdbg.py command on the test app's socket")
    p.add_argument("rest", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.cmd == "g":
        print(g(*args.rest), end="")
    else:
        {"setup": setup, "launch": launch, "capture": capture, "quit": quit_app}[args.cmd](args)


if __name__ == "__main__":
    main()
