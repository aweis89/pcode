"""The `pcode work` CLI and the native Work Types editor's subprocess interface."""

from __future__ import annotations

import argparse
import json
import sys
from collections.abc import Sequence
from pathlib import Path

from pcode.work_edits import POLICIES, WorkEditor
from pcode.work_types import MAX_BYTES, load


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="pcode work", description="Manage Markdown work types.")
    parser.add_argument(
        "--project", type=Path, default=Path.cwd(), help="Checkout to inspect or edit"
    )
    sub = parser.add_subparsers(dest="command", required=True)
    for name, help_text in (
        ("catalog", "List available types, editing policy and proposed changes"),
        ("items", "List reported work in this project"),
        ("history", "Inspect previous edits to a project type"),
    ):
        command = sub.add_parser(name, help=help_text)
        command.add_argument("--json", action="store_true")
        if name == "history":
            command.add_argument("slug")
        if name == "items":
            command.add_argument("--session", help="Only show work from this session ID")
    sub.add_parser("show", help="Print the effective WORK.md").add_argument("slug")
    for name, help_text in (
        ("save", "Create a project WORK.md from stdin, or replace with --version"),
        ("restore", "Undo edits through the selected history entry"),
    ):
        command = sub.add_parser(name, help=help_text)
        command.add_argument("slug")
        if name == "restore":
            command.add_argument("id")
        command.add_argument(
            "--version",
            default="",
            required=name == "restore",
            help="Version shown by catalog for the current definition",
        )
    for name in ("accept", "reject"):
        sub.add_parser(name, help=f"{name.title()} an agent's proposal").add_argument("id")
    sub.add_parser("policy", help="Choose how agents maintain types").add_argument(
        "choice", choices=POLICIES
    )
    sub.add_parser("signal", help="Wake work waiting for a named event").add_argument("event")
    return parser


def _run(args: argparse.Namespace) -> None:
    editor = WorkEditor(args.project)
    if args.command == "catalog":
        catalog = editor.catalog()
        if args.json:
            print(json.dumps(catalog))
            return
        print(f"Agent maintenance: {catalog['policy']}")
        for t in catalog["types"]:
            print(f"{t['slug']} ({t['scope']}) {t['name']}  {t['version']}")
        for p in catalog["proposals"]:
            print(f"\nProposal {p['id']} for {p['slug']}\n{p['diff']}")
    elif args.command == "items":
        from pcode.work_items import WorkStore

        items = WorkStore(editor.workspace).list(args.session)
        if args.json:
            print(json.dumps([i.to_dict() for i in items]))
            return
        for item in items:
            print(f"{item.id}  {item.work_type}  {item.title} [{item.status}: {item.state}]")
            for line in (item.summary, item.next_step, item.question):
                if line:
                    print(f"  {line}")
    elif args.command == "show":
        sys.stdout.write(load(editor.workspace, args.slug).markdown)
    elif args.command == "history":
        revisions = editor.history(args.slug)
        if args.json:
            print(json.dumps(revisions))
            return
        for r in revisions:
            print(f"{r['id']}  {r['created_at']}\n{r['diff']}")
    elif args.command == "save":
        editor.save(args.slug, sys.stdin.read(MAX_BYTES + 1), args.version)
    elif args.command == "restore":
        editor.restore(args.slug, args.id, args.version)
    elif args.command == "policy":
        editor.set_policy(args.choice)
    elif args.command in ("accept", "reject"):
        editor.decide(args.id, accept=args.command == "accept")
    elif args.command == "signal":
        from pcode.work_wake import signal

        print(f"Check-ins brought forward: {signal(editor.workspace, args.event)}")


def main(argv: Sequence[str]) -> int:
    args = _parser().parse_args(argv)
    try:
        _run(args)
    except (OSError, ValueError) as exc:
        print(f"pcode work: {exc}", file=sys.stderr)
        return 1
    return 0
