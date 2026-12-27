"""`pcode import`: list other tools' sessions in a project, and copy one into pcode."""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
from datetime import datetime
from pathlib import Path

from pcode.outside.readers import LABELS
from pcode.outside.store import Listed, find, import_session, recent_for_new_project


def describe(item: Listed) -> dict:
    """A session as `--json` and Pcode.app's list have it."""
    found = item.found
    return {
        "ref": found.ref,
        "tool": found.tool,
        "label": found.label,
        "title": found.title,
        "cwd": found.cwd,
        "branch": found.branch,
        "updated": found.updated,
        "imported": item.imported,
    }


def age(updated: float) -> str:
    return datetime.fromtimestamp(updated).strftime("%Y-%m-%d %H:%M") if updated else ""


def default_model() -> str:
    from pcode.auto_model import AUTO
    from pcode.preferences import load_preferences

    prefs = load_preferences()
    return str(prefs.get("model") or prefs.get("team") or AUTO)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pcode import",
        description="Copy a session from Claude Code, Antigravity, Grok Build or Codex into "
        "pcode. The original is never changed.",
    )
    parser.add_argument(
        "session",
        nargs="?",
        metavar="TOOL:ID",
        help="the session to copy; omit it to list this project's",
    )
    parser.add_argument("--tool", choices=tuple(LABELS), default="", help="list one tool's only")
    parser.add_argument("-C", dest="workspace", type=Path, default=Path.cwd(), metavar="DIR")
    parser.add_argument("-m", "--model", default="", help="model to continue with")
    parser.add_argument("--json", action="store_true", help="one JSON object, for scripts")
    # Pcode.app's offer in a project new to pcode (`recent_for_new_project`).
    parser.add_argument("--offer", action="store_true", help=argparse.SUPPRESS)
    # The tools that answer at once, which Pcode.app shows while it asks the others.
    parser.add_argument("--files-only", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--session-dir", type=Path, help=argparse.SUPPRESS)
    return parser


def main(argv: list[str]) -> int:
    args = _parser().parse_args(argv)
    workspace = args.workspace.expanduser().resolve()
    try:
        if args.session:
            model = args.model or default_model()
            identity = asyncio.run(import_session(args.session, workspace, model, args.session_dir))
            if args.json:
                print(json.dumps({"id": identity}))
            else:
                print(f"Imported. Continue with: pcode --continue {identity}")
            return 0
        if args.offer:
            recent = asyncio.run(recent_for_new_project(workspace, args.session_dir))
            print(json.dumps({"sessions": [describe(item) for item in recent], "unreachable": []}))
            return 0
        listing = asyncio.run(
            find(workspace, args.session_dir, args.tool, files_only=args.files_only)
        )
    except (ValueError, OSError) as error:
        print(json.dumps({"error": str(error)}) if args.json else f"pcode import: {error}")
        return 1
    if args.json:
        sessions = [describe(item) for item in listing.sessions]
        print(json.dumps({"sessions": sessions, "unreachable": listing.unreachable}))
        return 0
    for item in listing.sessions:
        found = item.found
        note = f"  (imported as {item.imported[:8]})" if item.imported else ""
        print(f"{age(found.updated)}  {found.label:<12} {found.title}{note}\n  {found.ref}")
    if not listing.sessions:
        print("No sessions from other tools in this project.")
    for label in listing.unreachable:
        print(f"{label} did not answer; is it signed in?", file=sys.stderr)
    return 0
